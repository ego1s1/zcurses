//! Form and field lifecycle: FIELD and FORM storage, buffers and posting.
//! Mirrors ncurses/form fld_def.c, fld_dup.c, fld_move.c, frm_def.c, frm_post.c,
//! frm_win.c and fld_current.c.
//!
//! A FIELD owns its buffer: `nbuf + 1` NUL-terminated byte strings of
//! `drows * dcols` cells, the same view C's field_buffer() hands to callers.
//! Wide cells stay in WINDOW rows; field buffers are bytes so the scalar
//! validators in form/fields.zig can read them directly. A FORM owns the
//! `[]*Field` array it was built from but not the FIELD objects: freeForm
//! detaches them and the caller frees them with freeField, matching the C
//! ownership contract of free_form.
//!
//! The form window slots are caller-owned WINDOWs. There is no stdscr to fall
//! back to without a SCREEN, so posting requires a window; the C default
//! arrives with the C shim integration.
//!
//! Pages, the per-field window, hooks, field types and the key driver are
//! later PRs. postForm here paints each field's buffer into the form window
//! through the merged base operations.

const std = @import("std");
const addch = @import("base/addch.zig");
const ops = @import("base/ops.zig");
const window = @import("core/window.zig");

pub const FieldOptions = u32;

// Field option bits from form.h.
pub const O_VISIBLE: FieldOptions = 0x0001;
pub const O_ACTIVE: FieldOptions = 0x0002;
pub const O_PUBLIC: FieldOptions = 0x0004;
pub const O_EDIT: FieldOptions = 0x0008;
pub const O_WRAP: FieldOptions = 0x0010;
pub const O_BLANK: FieldOptions = 0x0020;
pub const O_AUTOSKIP: FieldOptions = 0x0040;
pub const O_NULLOK: FieldOptions = 0x0080;
pub const O_PASSOK: FieldOptions = 0x0100;
pub const O_STATIC: FieldOptions = 0x0200;

/// STD_FIELD_OPTS: the options a fresh field starts with.
pub const STD_FIELD_OPTS: FieldOptions = O_VISIBLE | O_ACTIVE | O_PUBLIC |
    O_EDIT | O_WRAP | O_BLANK | O_AUTOSKIP | O_NULLOK | O_PASSOK | O_STATIC;

/// Form status bit for a posted form (mf_common.h _POSTED).
pub const POSTED: u16 = 0x01;

/// Failures shared by the lifecycle entry points. They stand in for the C
/// E_* return codes; allocation failures stay in each function's error set.
pub const Error = error{
    BadArgument,
    Connected,
    NotConnected,
    Posted,
    NotPosted,
    NoRoom,
    RequestDenied,
};

/// A form field (C FIELD). The geometry mirrors the C members: `top`/`left`
/// are frow/fcol in the form window, `rows`/`cols` the visible size and
/// `drows`/`dcols` the buffer size.
pub const Field = struct {
    /// Position in the owning form's field array (C index).
    index: usize = 0,
    rows: usize,
    cols: usize,
    top: i32,
    left: i32,
    /// Buffer rows: rows + nrow.
    drows: usize,
    dcols: usize,
    nrow: usize,
    nbuf: usize,
    opts: FieldOptions = STD_FIELD_OPTS,
    /// Containing form, or null while disconnected (C field->form).
    form: ?*Form = null,
    /// C buf: nbuf + 1 buffers of bufferLength() cells plus a NUL each.
    buf: []u8,
    /// Driver cursor: byte offset into buffer 0. C keeps currow/curcol on the
    /// FORM and resets them on every field change; the merged driver
    /// remembers the position per field instead.
    cursor: usize = 0,

    /// Cells per buffer (C Buffer_Length).
    pub fn bufferLength(self: *const Field) usize {
        return self.drows * self.dcols;
    }

    /// C Field_Is_Selectable: both O_ACTIVE and O_VISIBLE.
    pub fn isSelectable(self: *const Field) bool {
        return self.opts & (O_ACTIVE | O_VISIBLE) == (O_ACTIVE | O_VISIBLE);
    }
};

/// A form (C FORM). The fields array is owned by the form; the Window slots
/// are borrowed from the caller.
pub const Form = struct {
    status: u16 = 0,
    rows: usize = 0,
    cols: usize = 0,
    /// Cursor position in the form window (C currow/curcol).
    currow: i32 = 0,
    curcol: i32 = 0,
    win: ?*window.Window = null,
    sub: ?*window.Window = null,
    fields: []*Field,
    current: ?*Field = null,

    pub fn isPosted(self: *const Form) bool {
        return self.status & POSTED != 0;
    }

    /// Number of connected fields (C field_count).
    pub fn fieldCount(self: *const Form) usize {
        return self.fields.len;
    }

    /// Index of a field in this form's array, or null when it is not one.
    pub fn fieldIndex(self: *const Form, field: *const Field) ?usize {
        for (self.fields, 0..) |candidate, index| {
            if (candidate == field) return index;
        }
        return null;
    }

    pub fn currentIndex(self: *const Form) ?usize {
        const current = self.current orelse return null;
        return self.fieldIndex(current);
    }

    /// Effective window (C Get_Form_Window): the subwindow when set, else the
    /// form window.
    pub fn targetWindow(self: *const Form) ?*window.Window {
        return self.sub orelse self.win;
    }

    /// Move to the next selectable field in array order, wrapping.
    pub fn nextField(self: *Form) Error!*Field {
        return self.stepField(.next);
    }

    /// Move to the previous selectable field in array order, wrapping.
    pub fn prevField(self: *Form) Error!*Field {
        return self.stepField(.prev);
    }

    const Direction = enum { next, prev };

    fn stepField(self: *Form, direction: Direction) Error!*Field {
        const len = self.fields.len;
        if (len == 0) return error.RequestDenied;

        // Starting outside the array (current is null or was set directly)
        // makes a next step start before index 0 and a prev step after the end.
        var index: usize = undefined;
        if (self.current) |current| {
            index = self.fieldIndex(current) orelse
                (if (direction == .next) len - 1 else 0);
        } else {
            index = if (direction == .next) len - 1 else 0;
        }

        var remaining = len;
        while (remaining > 0) : (remaining -= 1) {
            index = switch (direction) {
                .next => (index + 1) % len,
                .prev => (index + len - 1) % len,
            };
            const candidate = self.fields[index];
            if (candidate.isSelectable()) {
                self.current = candidate;
                return candidate;
            }
        }
        return error.RequestDenied;
    }

    /// C set_current_field outside the driver: the field must belong to this
    /// form and be selectable. A posted form also moves its cursor.
    pub fn setCurrentField(self: *Form, field: *Field) Error!void {
        if (field.form != self) return error.RequestDenied;
        if (!field.isSelectable()) return error.RequestDenied;

        // Resolve the window before changing state so a failure leaves the
        // current field alone.
        const win: ?*window.Window = if (self.isPosted())
            (self.targetWindow() orelse return error.BadArgument)
        else
            null;

        self.current = field;
        if (win) |target| {
            ops.wmove(target, field.top, field.left) catch return error.NoRoom;
            self.currow = field.top;
            self.curcol = field.left;
        }
    }
};

// ---------------------------------------------------------------------------
// FIELD lifecycle
// ---------------------------------------------------------------------------

/// C new_field: allocate a field of `rows` by `cols` at `top`/`left` with
/// `nrow` off-screen rows and `nbuf` extra buffers. Every buffer starts blank
/// and NUL-terminated.
pub fn newField(
    allocator: std.mem.Allocator,
    rows: usize,
    cols: usize,
    top: i32,
    left: i32,
    nrow: usize,
    nbuf: usize,
) !*Field {
    if (rows == 0 or cols == 0 or top < 0 or left < 0) return error.BadArgument;

    const drows = std.math.add(usize, rows, nrow) catch return error.BadArgument;
    const cells = std.math.mul(usize, drows, cols) catch return error.BadArgument;
    const per_buffer = std.math.add(usize, cells, 1) catch return error.BadArgument;
    const buffers = std.math.add(usize, nbuf, 1) catch return error.BadArgument;
    const total = std.math.mul(usize, per_buffer, buffers) catch return error.BadArgument;

    const field = try allocator.create(Field);
    errdefer allocator.destroy(field);

    const buf = try allocator.alloc(u8, total);
    errdefer allocator.free(buf);
    for (0..buffers) |b| {
        const base = b * per_buffer;
        @memset(buf[base .. base + cells], ' ');
        buf[base + cells] = 0;
    }

    field.* = .{
        .rows = rows,
        .cols = cols,
        .top = top,
        .left = left,
        .drows = drows,
        .dcols = cols,
        .nrow = nrow,
        .nbuf = nbuf,
        .buf = buf,
    };
    return field;
}

/// C free_field: release a disconnected field and its buffers.
pub fn freeField(field: *Field, allocator: std.mem.Allocator) Error!void {
    if (field.form != null) return error.Connected;
    allocator.free(field.buf);
    allocator.destroy(field);
}

/// C dup_field: copy a field's geometry, options and buffers to a new field at
/// `top`/`left`. The copy is independent and starts disconnected.
pub fn dupField(
    field: *Field,
    allocator: std.mem.Allocator,
    top: i32,
    left: i32,
) !*Field {
    if (top < 0 or left < 0) return error.BadArgument;

    const copy = try newField(allocator, field.rows, field.cols, top, left, field.nrow, field.nbuf);
    copy.opts = field.opts;
    @memcpy(copy.buf, field.buf);
    return copy;
}

/// C move_field: reposition a disconnected field in the form window.
pub fn moveField(field: *Field, top: i32, left: i32) Error!void {
    if (top < 0 or left < 0) return error.BadArgument;
    if (field.form != null) return error.Connected;
    field.top = top;
    field.left = left;
}

// ---------------------------------------------------------------------------
// Field buffers
// ---------------------------------------------------------------------------

/// Byte offset of buffer `buffer` inside the field buffer, or null when the
/// index is beyond `nbuf`.
fn bufferStart(field: *const Field, buffer: usize) ?usize {
    if (buffer > field.nbuf) return null;
    return buffer * (field.bufferLength() + 1);
}

/// C set_field_buffer: copy at most one buffer of `value` into buffer
/// `buffer`, stop at its first NUL and blank the rest. The terminator is
/// always kept at the end.
pub fn setFieldBuffer(field: *Field, buffer: usize, value: []const u8) Error!void {
    const base = bufferStart(field, buffer) orelse return error.BadArgument;
    const cells = field.bufferLength();
    const slot = field.buf[base .. base + cells];

    var i: usize = 0;
    while (i < cells) : (i += 1) {
        if (i >= value.len or value[i] == 0) {
            @memset(slot[i..cells], ' ');
            return;
        }
        slot[i] = value[i];
    }
}

/// C field_buffer: the content of buffer `buffer` as a C string, or null for
/// an invalid index. The returned slice includes the blank padding and ends at
/// the NUL.
pub fn getFieldBuffer(field: *const Field, buffer: usize) ?[]const u8 {
    const base = bufferStart(field, buffer) orelse return null;
    const cells = field.bufferLength();
    const slot = field.buf[base .. base + cells + 1];
    const end = std.mem.indexOfScalar(u8, slot, 0) orelse cells;
    return slot[0..end];
}

// ---------------------------------------------------------------------------
// FORM lifecycle
// ---------------------------------------------------------------------------

/// C new_form: connect `fields` to a new form. Takes ownership of the slice on
/// success (not of the FIELD objects); every field must be disconnected. The
/// form is sized to the furthest field edge and the first selectable field
/// becomes current.
pub fn newForm(allocator: std.mem.Allocator, fields: []*Field) !*Form {
    if (fields.len == 0) return error.BadArgument;
    for (fields) |field| {
        if (field.form != null) return error.Connected;
    }

    var rows: usize = 0;
    var cols: usize = 0;
    for (fields) |field| {
        if (field.top < 0 or field.left < 0) return error.BadArgument;
        const bottom = std.math.add(usize, @intCast(field.top), field.rows) catch
            return error.BadArgument;
        const right = std.math.add(usize, @intCast(field.left), field.cols) catch
            return error.BadArgument;
        rows = @max(rows, bottom);
        cols = @max(cols, right);
    }

    const form = try allocator.create(Form);
    errdefer allocator.destroy(form);
    form.* = .{
        .rows = rows,
        .cols = cols,
        .fields = fields,
    };

    for (fields, 0..) |field, index| {
        field.form = form;
        field.index = index;
    }
    for (fields) |field| {
        if (field.isSelectable()) {
            form.current = field;
            break;
        }
    }
    return form;
}

/// C free_form: disconnect every field, release the field array and the form.
/// The FIELD objects stay alive for the caller.
pub fn freeForm(form: *Form, allocator: std.mem.Allocator) Error!void {
    if (form.isPosted()) return error.Posted;
    for (form.fields) |field| {
        if (field.form == form) field.form = null;
    }
    allocator.free(form.fields);
    allocator.destroy(form);
}

// ---------------------------------------------------------------------------
// Form window slots
// ---------------------------------------------------------------------------

/// C set_form_win: set the form window while the form is not posted. A null
/// window clears the slot instead of falling back to stdscr.
pub fn setFormWin(form: *Form, win: ?*window.Window) Error!void {
    if (form.isPosted()) return error.Posted;
    form.win = win;
}

/// C set_form_sub: set the form subwindow while the form is not posted.
pub fn setFormSub(form: *Form, sub: ?*window.Window) Error!void {
    if (form.isPosted()) return error.Posted;
    form.sub = sub;
}

// ---------------------------------------------------------------------------
// Posting
// ---------------------------------------------------------------------------

/// Paint one field's visible rows into `win` at its top/left offsets.
fn renderField(win: *window.Window, field: *Field) Error!void {
    const top: usize = @intCast(field.top);
    const left: usize = @intCast(field.left);

    var row: usize = 0;
    while (row < field.rows) : (row += 1) {
        const start = row * field.dcols;
        const text = field.buf[start..][0..field.cols];
        const y = top + row;
        ops.wmove(win, @intCast(y), @intCast(left)) catch return error.NoRoom;
        addch.waddnstr(win, text, -1) catch |err| switch (err) {
            // The corner cell is written before the wrap is refused.
            error.CannotScroll => {},
            error.OutOfBounds => return error.NoRoom,
        };
    }
}

/// C post_form: check the form fits its window, mark it posted and display
/// every field. The per-field window and page setup are later PRs.
pub fn postForm(form: *Form) Error!void {
    if (form.isPosted()) return error.Posted;
    if (form.fields.len == 0) return error.NotConnected;

    const win = form.targetWindow() orelse return error.BadArgument;
    if (form.cols > win.width() or form.rows > win.height()) return error.NoRoom;

    form.status |= POSTED;
    errdefer form.status &= ~POSTED;

    for (form.fields) |field| {
        try renderField(win, field);
    }

    if (form.current) |current| {
        ops.wmove(win, current.top, current.left) catch return error.NoRoom;
        form.currow = current.top;
        form.curcol = current.left;
    }
}

/// C unpost_form: erase the form window and clear the posted state. The
/// caller-owned window is not deleted.
pub fn unpostForm(form: *Form) Error!void {
    if (!form.isPosted()) return error.NotPosted;
    if (form.targetWindow()) |win| ops.werase(win);
    form.status &= ~POSTED;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectText(win: *window.Window, y: usize, x: usize, expected: []const u8) !void {
    for (expected, 0..) |ch, i| {
        try std.testing.expectEqual(@as(c_int, ch), (try win.getCell(y, x + i)).chars[0]);
    }
}

fn expectWindowRow(win: *window.Window, y: usize, expected: []const u8) !void {
    try std.testing.expectEqual(win.width(), expected.len);
    try expectText(win, y, 0, expected);
}

fn expectBlankWindow(win: *window.Window) !void {
    for (0..win.height()) |y| {
        for (0..win.width()) |x| {
            try std.testing.expectEqual(@as(c_int, ' '), (try win.getCell(y, x)).chars[0]);
        }
    }
}

test "newField allocates blank terminated buffers" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 2, 3, 1, 2, 1, 2);
    defer freeField(field, allocator) catch unreachable;

    try std.testing.expectEqual(@as(usize, 2), field.rows);
    try std.testing.expectEqual(@as(usize, 3), field.cols);
    try std.testing.expectEqual(@as(i32, 1), field.top);
    try std.testing.expectEqual(@as(i32, 2), field.left);
    try std.testing.expectEqual(@as(usize, 3), field.drows);
    try std.testing.expectEqual(@as(usize, 3), field.dcols);
    try std.testing.expectEqual(@as(usize, 1), field.nrow);
    try std.testing.expectEqual(@as(usize, 2), field.nbuf);
    try std.testing.expectEqual(@as(usize, 9), field.bufferLength());
    try std.testing.expectEqual(@as(usize, 30), field.buf.len);
    try std.testing.expect(field.isSelectable());
    try std.testing.expectEqual(@as(?*Form, null), field.form);

    var b: usize = 0;
    while (b <= 2) : (b += 1) {
        const base = b * 10;
        for (field.buf[base .. base + 9]) |c| {
            try std.testing.expectEqual(@as(u8, ' '), c);
        }
        try std.testing.expectEqual(@as(u8, 0), field.buf[base + 9]);
    }
    try std.testing.expectEqual(@as(usize, 9), getFieldBuffer(field, 0).?.len);
    try std.testing.expectEqual(@as(?[]const u8, null), getFieldBuffer(field, 3));
}

test "newField rejects zero dimensions, negative origins and overflow" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.BadArgument, newField(allocator, 0, 3, 0, 0, 0, 0));
    try std.testing.expectError(error.BadArgument, newField(allocator, 2, 0, 0, 0, 0, 0));
    try std.testing.expectError(error.BadArgument, newField(allocator, 2, 3, -1, 0, 0, 0));
    try std.testing.expectError(error.BadArgument, newField(allocator, 2, 3, 0, -1, 0, 0));
    try std.testing.expectError(
        error.BadArgument,
        newField(allocator, std.math.maxInt(usize), 2, 0, 0, 0, 0),
    );
    try std.testing.expectError(
        error.BadArgument,
        newField(allocator, 1, 1, 0, 0, 0, std.math.maxInt(usize)),
    );
}

test "setFieldBuffer copies, truncates and blanks like C" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 1, 5, 0, 0, 0, 1);
    defer freeField(field, allocator) catch unreachable;

    try setFieldBuffer(field, 0, "abc");
    try std.testing.expectEqualStrings("abc  ", getFieldBuffer(field, 0).?);
    try std.testing.expectEqual(@as(u8, 0), field.buf[5]);

    // Longer values are cut at the buffer length; the terminator stays.
    try setFieldBuffer(field, 0, "toolong");
    try std.testing.expectEqualStrings("toolo", getFieldBuffer(field, 0).?);
    try std.testing.expectEqual(@as(u8, 0), field.buf[5]);

    // An embedded NUL blanks the rest.
    try setFieldBuffer(field, 0, "xy\x00zz");
    try std.testing.expectEqualStrings("xy   ", getFieldBuffer(field, 0).?);

    // Buffers are independent.
    try setFieldBuffer(field, 1, "12345");
    try std.testing.expectEqualStrings("xy   ", getFieldBuffer(field, 0).?);
    try std.testing.expectEqualStrings("12345", getFieldBuffer(field, 1).?);

    try setFieldBuffer(field, 0, "");
    try std.testing.expectEqualStrings("     ", getFieldBuffer(field, 0).?);

    try std.testing.expectError(error.BadArgument, setFieldBuffer(field, 2, "x"));
}

test "setFieldBuffer fills rows across the buffer geometry" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 2, 3, 0, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;

    try setFieldBuffer(field, 0, "abcdef");
    try std.testing.expectEqualStrings("abcdef", getFieldBuffer(field, 0).?);
    try std.testing.expectEqualStrings("abc", getFieldBuffer(field, 0).?[0..3]);
    try std.testing.expectEqualStrings("def", getFieldBuffer(field, 0).?[3..6]);
}

test "dupField copies geometry, options and buffers independently" {
    const allocator = std.testing.allocator;
    const original = try newField(allocator, 1, 4, 0, 0, 1, 1);
    defer freeField(original, allocator) catch unreachable;

    try setFieldBuffer(original, 0, "test");
    try setFieldBuffer(original, 1, "more");
    original.opts &= ~O_WRAP;

    const copy = try dupField(original, allocator, 2, 3);
    defer freeField(copy, allocator) catch unreachable;

    try std.testing.expectEqual(@as(i32, 2), copy.top);
    try std.testing.expectEqual(@as(i32, 3), copy.left);
    try std.testing.expectEqual(original.rows, copy.rows);
    try std.testing.expectEqual(original.cols, copy.cols);
    try std.testing.expectEqual(original.drows, copy.drows);
    try std.testing.expectEqual(original.nbuf, copy.nbuf);
    try std.testing.expectEqual(original.opts, copy.opts);
    try std.testing.expectEqual(@as(?*Form, null), copy.form);
    try std.testing.expectEqualStrings("test", getFieldBuffer(copy, 0).?[0..4]);
    try std.testing.expectEqualStrings("more", getFieldBuffer(copy, 1).?[0..4]);

    // The buffers are separate allocations.
    try setFieldBuffer(copy, 0, "zzzz");
    try std.testing.expectEqualStrings("test", getFieldBuffer(original, 0).?[0..4]);

    try std.testing.expectError(error.BadArgument, dupField(original, allocator, -1, 0));
}

test "moveField repositions only disconnected fields" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 1, 2, 0, 0, 0, 0);

    try moveField(field, 3, 4);
    try std.testing.expectEqual(@as(i32, 3), field.top);
    try std.testing.expectEqual(@as(i32, 4), field.left);

    try std.testing.expectError(error.BadArgument, moveField(field, -1, 0));
    try std.testing.expectError(error.BadArgument, moveField(field, 0, -1));
    try std.testing.expectEqual(@as(i32, 3), field.top);

    const fields = try allocator.alloc(*Field, 1);
    fields[0] = field;
    const form = try newForm(allocator, fields);
    try std.testing.expectError(error.Connected, moveField(field, 1, 1));

    // After the form releases it the field is movable again.
    try freeForm(form, allocator);
    try moveField(field, 1, 1);
    try std.testing.expectEqual(@as(i32, 1), field.top);
    try freeField(field, allocator);
}

test "newForm connects fields, sizes the form and tracks the current field" {
    const allocator = std.testing.allocator;
    const first = try newField(allocator, 1, 5, 0, 0, 0, 0);
    defer freeField(first, allocator) catch unreachable;
    const second = try newField(allocator, 2, 3, 2, 1, 0, 0);
    defer freeField(second, allocator) catch unreachable;
    const third = try newField(allocator, 1, 2, 1, 6, 0, 0);
    defer freeField(third, allocator) catch unreachable;

    const fields = try allocator.alloc(*Field, 3);
    fields[0] = first;
    fields[1] = second;
    fields[2] = third;

    const form = try newForm(allocator, fields);

    try std.testing.expectEqual(@as(usize, 3), form.fieldCount());
    try std.testing.expectEqual(@as(usize, 4), form.rows);
    try std.testing.expectEqual(@as(usize, 8), form.cols);
    for (fields, 0..) |field, index| {
        try std.testing.expectEqual(form, field.form.?);
        try std.testing.expectEqual(index, field.index);
    }
    try std.testing.expectEqual(first, form.current.?);
    try std.testing.expectEqual(@as(?usize, 0), form.currentIndex());

    // Next and prev walk the array and wrap.
    try std.testing.expectEqual(second, try form.nextField());
    try std.testing.expectEqual(third, try form.nextField());
    try std.testing.expectEqual(first, try form.nextField());
    try std.testing.expectEqual(third, try form.prevField());
    try std.testing.expectEqual(second, try form.prevField());

    // A non-selectable field is skipped in both directions.
    third.opts &= ~O_ACTIVE;
    try std.testing.expect(!third.isSelectable());
    try std.testing.expectEqual(first, try form.nextField());
    try std.testing.expectEqual(second, try form.nextField());
    try std.testing.expectEqual(first, try form.prevField());

    try form.setCurrentField(first);
    try std.testing.expectEqual(first, form.current.?);
    try std.testing.expectError(error.RequestDenied, form.setCurrentField(third));

    // With no selectable field left, movement is denied and current stays.
    first.opts &= ~O_VISIBLE;
    second.opts &= ~O_ACTIVE;
    try std.testing.expectError(error.RequestDenied, form.nextField());
    try std.testing.expectError(error.RequestDenied, form.prevField());
    try std.testing.expectEqual(first, form.current.?);

    // Freeing detaches the fields without destroying them.
    try freeForm(form, allocator);
    for ([_]*Field{ first, second, third }) |field| {
        try std.testing.expectEqual(@as(?*Form, null), field.form);
    }
}

test "setCurrentField rejects fields from another form" {
    const allocator = std.testing.allocator;
    const mine = try newField(allocator, 1, 2, 0, 0, 0, 0);
    defer freeField(mine, allocator) catch unreachable;
    const theirs = try newField(allocator, 1, 2, 0, 0, 0, 0);
    defer freeField(theirs, allocator) catch unreachable;

    const a = try allocator.alloc(*Field, 1);
    a[0] = mine;
    const form_a = try newForm(allocator, a);
    defer freeForm(form_a, allocator) catch unreachable;

    const b = try allocator.alloc(*Field, 1);
    b[0] = theirs;
    const form_b = try newForm(allocator, b);
    defer freeForm(form_b, allocator) catch unreachable;

    try std.testing.expectError(error.RequestDenied, form_a.setCurrentField(theirs));
    try form_a.setCurrentField(mine);
}

test "newForm rejects empty arrays and already connected fields" {
    const allocator = std.testing.allocator;

    const empty = try allocator.alloc(*Field, 0);
    defer allocator.free(empty);
    try std.testing.expectError(error.BadArgument, newForm(allocator, empty));

    const connected = try newField(allocator, 1, 1, 0, 0, 0, 0);
    const other = try newField(allocator, 1, 1, 0, 0, 0, 0);
    const one = try allocator.alloc(*Field, 1);
    one[0] = connected;
    const form = try newForm(allocator, one);

    const two = try allocator.alloc(*Field, 2);
    two[0] = connected;
    two[1] = other;
    try std.testing.expectError(error.Connected, newForm(allocator, two));
    allocator.free(two);
    try std.testing.expectEqual(@as(?*Form, null), other.form);
    try std.testing.expectEqual(form, connected.form.?);

    try freeForm(form, allocator);
    try freeField(connected, allocator);
    try freeField(other, allocator);
}

test "postForm paints field buffers and unpostForm erases the window" {
    const allocator = std.testing.allocator;
    const win = try window.create(allocator, 5, 20, 0, 0, 0);
    defer window.destroy(win, allocator);

    const first = try newField(allocator, 1, 5, 0, 0, 0, 0);
    defer freeField(first, allocator) catch unreachable;
    const second = try newField(allocator, 2, 4, 1, 6, 0, 0);
    defer freeField(second, allocator) catch unreachable;

    try setFieldBuffer(first, 0, "hello");
    try setFieldBuffer(second, 0, "1234abcd");

    const fields = try allocator.alloc(*Field, 2);
    fields[0] = first;
    fields[1] = second;
    const form = try newForm(allocator, fields);
    defer freeForm(form, allocator) catch unreachable;

    try std.testing.expectEqual(@as(usize, 3), form.rows);
    try std.testing.expectEqual(@as(usize, 10), form.cols);
    try std.testing.expect(!form.isPosted());

    // Without a window slot there is nothing to post into.
    try std.testing.expectError(error.BadArgument, postForm(form));

    // A window smaller than the form is E_NO_ROOM.
    const small = try window.create(allocator, 2, 4, 0, 0, 0);
    defer window.destroy(small, allocator);
    try setFormWin(form, small);
    try std.testing.expectError(error.NoRoom, postForm(form));
    try std.testing.expect(!form.isPosted());

    try setFormWin(form, win);
    try postForm(form);
    try std.testing.expect(form.isPosted());
    try std.testing.expectError(error.Posted, postForm(form));
    try std.testing.expectError(error.Posted, setFormWin(form, small));

    try expectWindowRow(win, 0, "hello               ");
    try expectWindowRow(win, 1, "      1234          ");
    try expectWindowRow(win, 2, "      abcd          ");
    try expectWindowRow(win, 3, "                    ");
    try expectWindowRow(win, 4, "                    ");

    try unpostForm(form);
    try std.testing.expect(!form.isPosted());
    try expectBlankWindow(win);
    try std.testing.expectError(error.NotPosted, unpostForm(form));

    // Posting again repaints the same content.
    try postForm(form);
    try expectText(win, 0, 0, "hello");
    try expectText(win, 1, 6, "1234");
    try unpostForm(form);

    // A posted form cannot be freed.
    try postForm(form);
    try std.testing.expectError(error.Posted, freeForm(form, allocator));
    try unpostForm(form);
}

test "postForm writes a field that ends in the window corner" {
    const allocator = std.testing.allocator;
    const win = try window.create(allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, allocator);

    const field = try newField(allocator, 1, 4, 1, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;
    try setFieldBuffer(field, 0, "wxyz");

    const fields = try allocator.alloc(*Field, 1);
    fields[0] = field;
    const form = try newForm(allocator, fields);
    defer freeForm(form, allocator) catch unreachable;

    try setFormWin(form, win);
    try postForm(form);
    try expectWindowRow(win, 1, "wxyz");
    try std.testing.expectEqual(@as(i32, 1), form.currow);
    try std.testing.expectEqual(@as(i32, 0), form.curcol);
    try unpostForm(form);
}

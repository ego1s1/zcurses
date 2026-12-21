//! Wide form driver: `form_driver_w` over the merged FORM.
//! Mirrors ncurses/form/frm_driver.c (`form_driver_w`, `Data_Entry_w` and the
//! wide `delete_char` path) against the byte field buffers of ../form.zig.
//!
//! An event carries both halves of C's `(type, c)` pair: `.request` is the
//! `type == KEY_CODE_YES` case with a `REQ_*` code, `.wide` the `type == OK`
//! case with a decoded `wchar_t`. Request codes keep the C form.h names and
//! values (KEY_MAX plus an offset); the narrow form driver is a parallel
//! slice, so the constants live here until it lands and both files can share
//! them.
//!
//! Data entry encodes the wide character with the merged mb.zig UTF-8
//! conversion and writes the bytes into buffer 0 at the cursor. Backspace,
//! delete and character movement work on whole Unicode scalars, never on
//! single bytes. Field validators come from form/fields.zig, and repainting
//! goes through postForm.
//!
//! Scope and divergences from C:
//! - The cursor byte offset, insert/overlay mode and modified flag live in
//!   Driver; the merged FORM has no members for them.
//! - Fields are fixed size and inserts do not wrap onto the next row:
//!   growable fields, cross-row wrapping, pages, hooks, per-field windows,
//!   mouse handling and field type side effects (the integer/numeric buffer
//!   rewrite) are later slices.
//! - postForm paints buffer bytes through the narrow add path of the merged
//!   window code, so a UTF-8 scalar currently shows as the narrow expansion
//!   of its bytes. The driver cursor already uses display columns.
//! - Display widths come from a small stand-in table until a wcwidth port
//!   lands; callers can pass their own WidthFn.

const std = @import("std");
const form = @import("../form.zig");
const fields = @import("fields.zig");
const mb = @import("../core/mb.zig");
const ops = @import("../base/ops.zig");
const window = @import("../core/window.zig");

const Field = form.Field;
const Form = form.Form;

// ---------------------------------------------------------------------------
// Requests (form.h REQ_* constants, KEY_MAX plus an offset)
// ---------------------------------------------------------------------------

/// C KEY_MAX, the last function key code (input/tries.zig).
pub const KEY_MAX: i32 = 0x1ff;

pub const REQ_NEXT_FIELD: i32 = KEY_MAX + 5;
pub const REQ_PREV_FIELD: i32 = KEY_MAX + 6;
pub const REQ_FIRST_FIELD: i32 = KEY_MAX + 7;
pub const REQ_LAST_FIELD: i32 = KEY_MAX + 8;

pub const REQ_NEXT_CHAR: i32 = KEY_MAX + 17;
pub const REQ_PREV_CHAR: i32 = KEY_MAX + 18;
pub const REQ_NEXT_LINE: i32 = KEY_MAX + 19;
pub const REQ_PREV_LINE: i32 = KEY_MAX + 20;

pub const REQ_BEG_FIELD: i32 = KEY_MAX + 23;
pub const REQ_END_FIELD: i32 = KEY_MAX + 24;
pub const REQ_BEG_LINE: i32 = KEY_MAX + 25;
pub const REQ_END_LINE: i32 = KEY_MAX + 26;
pub const REQ_LEFT_CHAR: i32 = KEY_MAX + 27;
pub const REQ_RIGHT_CHAR: i32 = KEY_MAX + 28;
pub const REQ_UP_CHAR: i32 = KEY_MAX + 29;
pub const REQ_DOWN_CHAR: i32 = KEY_MAX + 30;

pub const REQ_NEW_LINE: i32 = KEY_MAX + 31;
pub const REQ_INS_CHAR: i32 = KEY_MAX + 32;
pub const REQ_DEL_CHAR: i32 = KEY_MAX + 34;
pub const REQ_DEL_PREV: i32 = KEY_MAX + 35;

pub const REQ_CLR_EOL: i32 = KEY_MAX + 38;
pub const REQ_CLR_EOF: i32 = KEY_MAX + 39;
pub const REQ_CLR_FIELD: i32 = KEY_MAX + 40;
pub const REQ_OVL_MODE: i32 = KEY_MAX + 41;
pub const REQ_INS_MODE: i32 = KEY_MAX + 42;

pub const REQ_VALIDATION: i32 = KEY_MAX + 55;

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

/// One wide driver event. C passes `type` (KEY_CODE_YES or OK) next to an
/// int/wchar_t; the union variant carries that distinction, so a wide
/// character whose value collides with a REQ_* code is still data.
pub const Event = union(enum) {
    /// A request code, sent with C type KEY_CODE_YES.
    request: i32,
    /// A decoded wide character, sent with C type OK.
    wide: mb.wchar_t,
};

// ---------------------------------------------------------------------------
// Display widths
// ---------------------------------------------------------------------------

/// Display-width policy for one wide character (C `_nc_wacs_width`).
pub const WidthFn = *const fn (wc: mb.wchar_t) c_int;

/// Combining marks in the common combining blocks are zero columns.
fn isZeroWidth(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, // combining diacritical marks
        0x0483...0x0489, // Cyrillic combining marks
        0x0591...0x05BD, // Hebrew points
        0x0610...0x061A, // Arabic marks
        0x064B...0x065F, // Arabic marks
        0x0E31,
        0x0E34...0x0E3A, // Thai marks
        0x1AB0...0x1AFF, // combining diacritical marks extended
        0x1DC0...0x1DFF, // combining diacritical marks supplement
        0x20D0...0x20FF, // combining diacritical marks for symbols
        0xFE20...0xFE2F, // combining half marks
        => true,
        else => false,
    };
}

/// East Asian wide and fullwidth blocks a form is likely to hold.
fn isWide(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x115F) or // Hangul Jamo
        (cp >= 0x2E80 and cp <= 0xA4CF) or // CJK radicals through Yi
        (cp >= 0xAC00 and cp <= 0xD7A3) or // Hangul syllables
        (cp >= 0xF900 and cp <= 0xFAFF) or // CJK compatibility ideographs
        (cp >= 0xFE30 and cp <= 0xFE4F) or // CJK compatibility forms
        (cp >= 0xFF00 and cp <= 0xFF60) or // fullwidth forms
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or // emoji
        (cp >= 0x20000 and cp <= 0x3FFFD); // CJK extension planes
}

/// Stand-in width policy: combining marks are zero columns, East Asian wide
/// characters two and everything else one. A real wcwidth table is a later
/// PR; callers that have one pass their own WidthFn to the driver.
pub fn defaultWidth(wc: mb.wchar_t) c_int {
    const cp = std.math.cast(u21, wc) orelse return 1;
    if (isZeroWidth(cp)) return 0;
    if (isWide(cp)) return 2;
    return 1;
}

// ---------------------------------------------------------------------------
// Errors and validators
// ---------------------------------------------------------------------------

/// Failures of the driver. form.Error covers the E_* codes shared with the
/// form lifecycle; the two extra variants are E_INVALID_FIELD and
/// E_UNKNOWN_COMMAND.
pub const Error = form.Error || error{
    InvalidField,
    UnknownCommand,
};

/// A scalar field type attached to one field. The merged FIELD carries no
/// type, so the caller supplies the pairing.
pub const Validator = struct {
    field: *const Field,
    scalar: fields.Scalar,
};

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

/// Cursor and mode state that C keeps in FORM, its window and driver globals:
/// the byte insertion point in buffer 0, insert/overlay mode and whether an
/// edit already happened.
pub const Driver = struct {
    form: *Form,
    /// Byte offset of the insertion point in buffer 0.
    cursor: usize = 0,
    /// C _OVLMODE: replace the scalar under the cursor instead of inserting.
    overlay: bool = false,
    /// C _WINDOW_MODIFIED: set by the first edit, read by O_BLANK.
    modified: bool = false,
    /// Validators keyed by field; a field without one is never validated.
    validators: []const Validator = &.{},
    /// Display width policy for the cursor column.
    width: WidthFn = defaultWidth,

    pub fn init(target: *Form) Driver {
        return .{ .form = target };
    }

    /// C form_driver_w: apply one event to the posted form and repaint it.
    pub fn handle(self: *Driver, event: Event) Error!void {
        if (self.form.fields.len == 0) return error.NotConnected;
        if (!self.form.isPosted()) return error.NotPosted;
        if (self.form.current == null) return error.RequestDenied;

        switch (event) {
            .request => |code| try self.dispatch(code),
            .wide => |wc| try self.insertWide(wc),
        }
        try self.repaint();
    }

    fn dispatch(self: *Driver, code: i32) Error!void {
        switch (code) {
            REQ_NEXT_FIELD => try self.moveField(.next),
            REQ_PREV_FIELD => try self.moveField(.prev),
            REQ_FIRST_FIELD => try self.moveField(.first),
            REQ_LAST_FIELD => try self.moveField(.last),

            REQ_NEXT_CHAR, REQ_RIGHT_CHAR => try self.moveRight(),
            REQ_PREV_CHAR, REQ_LEFT_CHAR => try self.moveLeft(),
            REQ_NEXT_LINE, REQ_DOWN_CHAR => try self.moveLine(1),
            REQ_PREV_LINE, REQ_UP_CHAR => try self.moveLine(-1),
            REQ_BEG_FIELD => self.cursor = 0,
            REQ_END_FIELD => self.cursor = dataEnd(self.current()),
            REQ_BEG_LINE => self.cursor = lineStart(self.current(), self.cursor),
            REQ_END_LINE => {
                const field = self.current();
                self.cursor = lineDataEnd(field, lineOf(field, self.cursor));
            },

            REQ_NEW_LINE => try self.newLine(),
            REQ_INS_CHAR => try self.insertBlank(),
            REQ_DEL_CHAR => try self.deleteAtCursor(),
            REQ_DEL_PREV => try self.deletePrev(),
            REQ_CLR_EOL => try self.clearToEndOfLine(),
            REQ_CLR_EOF => try self.clearToEndOfField(),
            REQ_CLR_FIELD => try self.clearField(),

            REQ_OVL_MODE => self.overlay = true,
            REQ_INS_MODE => self.overlay = false,
            REQ_VALIDATION => try self.validateCurrent(),
            else => return error.UnknownCommand,
        }
    }

    // -- Field navigation ---------------------------------------------------

    const FieldMove = enum { next, prev, first, last };

    /// Move to another field after validating the current one. The cursor
    /// restarts at the beginning of the new field, as C does after
    /// _nc_Set_Current_Field.
    fn moveField(self: *Driver, move: FieldMove) Error!void {
        try self.validateCurrent();
        switch (move) {
            .next => _ = try self.form.nextField(),
            .prev => _ = try self.form.prevField(),
            .first => try self.form.setCurrentField(self.edgeField(false) orelse
                return error.RequestDenied),
            .last => try self.form.setCurrentField(self.edgeField(true) orelse
                return error.RequestDenied),
        }
        self.cursor = 0;
        self.modified = false;
    }

    /// First or last selectable field in array order.
    fn edgeField(self: *Driver, last: bool) ?*Field {
        var i: usize = 0;
        while (i < self.form.fields.len) : (i += 1) {
            const index = if (last) self.form.fields.len - 1 - i else i;
            const field = self.form.fields[index];
            if (field.isSelectable()) return field;
        }
        return null;
    }

    // -- Character navigation ----------------------------------------------

    fn moveRight(self: *Driver) Error!void {
        const field = self.current();
        const buf = field.buf[0..field.bufferLength()];
        const end = dataEnd(field);
        if (self.cursor >= end) return error.RequestDenied;
        const len = scalarLenAt(buf, self.cursor);
        if (len == 0) return error.RequestDenied;
        self.cursor = @min(self.cursor + len, end);
    }

    fn moveLeft(self: *Driver) Error!void {
        if (self.cursor == 0) return error.RequestDenied;
        const field = self.current();
        self.cursor = scalarStart(field.buf[0..field.bufferLength()], self.cursor);
    }

    /// Move one buffer row up or down, keeping the byte offset in the line
    /// and clamping to the target line's data.
    fn moveLine(self: *Driver, delta: i32) Error!void {
        const field = self.current();
        const row = lineOf(field, self.cursor);
        const target: i32 = @as(i32, @intCast(row)) + delta;
        if (target < 0 or target >= @as(i32, @intCast(field.drows))) {
            return error.RequestDenied;
        }
        const target_row: usize = @intCast(target);
        const base = target_row * field.dcols;
        const offset = self.cursor - row * field.dcols;
        self.cursor = @min(base + offset, lineDataEnd(field, target_row));
    }

    // -- Editing -----------------------------------------------------------

    /// C Data_Entry_w for one wide character: encode it and insert the UTF-8
    /// bytes at the cursor. A zero-width scalar advances the byte cursor but
    /// not its display column.
    fn insertWide(self: *Driver, wc: mb.wchar_t) Error!void {
        const field = self.current();
        if (!editable(field)) return error.RequestDenied;
        if (wc == 0) return error.RequestDenied;

        var encoded: [mb.max_bytes]u8 = undefined;
        const len = mb.wctomb(&encoded, wc) catch return error.RequestDenied;

        if (field.opts & form.O_BLANK != 0 and self.cursor == 0 and !self.modified) {
            blankBuffer(field);
        }
        self.cursor = @min(self.cursor, dataEnd(field));

        if (self.overlay) {
            const buf = field.buf[0..field.bufferLength()];
            const replaced = scalarLenAt(buf, self.cursor);
            if (replaced != 0) removeRange(field, self.cursor, replaced);
        }

        try insertBytes(field, self.cursor, encoded[0..len]);
        self.cursor += len;
        self.modified = true;
    }

    fn insertBlank(self: *Driver) Error!void {
        const field = self.current();
        if (!editable(field)) return error.RequestDenied;
        self.cursor = @min(self.cursor, dataEnd(field));
        try insertBytes(field, self.cursor, " ");
        self.cursor += 1;
        self.modified = true;
    }

    /// C REQ_DEL_PREV: remove one whole scalar before the cursor.
    fn deletePrev(self: *Driver) Error!void {
        const field = self.current();
        if (!editable(field)) return error.RequestDenied;
        if (self.cursor == 0) return error.RequestDenied;

        const buf = field.buf[0..field.bufferLength()];
        const start = scalarStart(buf, self.cursor);
        removeRange(field, start, self.cursor - start);
        self.cursor = start;
        self.modified = true;
    }

    /// C REQ_DEL_CHAR: remove one whole scalar at the cursor.
    fn deleteAtCursor(self: *Driver) Error!void {
        const field = self.current();
        if (!editable(field)) return error.RequestDenied;

        const buf = field.buf[0..field.bufferLength()];
        const len = scalarLenAt(buf, self.cursor);
        if (len == 0) return error.RequestDenied;
        removeRange(field, self.cursor, len);
        self.modified = true;
    }

    fn newLine(self: *Driver) Error!void {
        const field = self.current();
        if (!editable(field)) return error.RequestDenied;
        const row = lineOf(field, self.cursor);
        if (row + 1 >= field.drows) return error.RequestDenied;
        self.cursor = (row + 1) * field.dcols;
    }

    fn clearToEndOfLine(self: *Driver) Error!void {
        const field = self.current();
        if (!editable(field)) return error.RequestDenied;
        const buf = field.buf[0..field.bufferLength()];
        const row = lineOf(field, self.cursor);
        const limit = @min((row + 1) * field.dcols, buf.len);
        @memset(buf[self.cursor..limit], ' ');
        self.modified = true;
    }

    fn clearToEndOfField(self: *Driver) Error!void {
        const field = self.current();
        if (!editable(field)) return error.RequestDenied;
        const buf = field.buf[0..field.bufferLength()];
        @memset(buf[@min(self.cursor, buf.len)..], ' ');
        self.modified = true;
    }

    fn clearField(self: *Driver) Error!void {
        const field = self.current();
        if (!editable(field)) return error.RequestDenied;
        blankBuffer(field);
        self.cursor = 0;
        self.modified = true;
    }

    // -- Validation --------------------------------------------------------

    fn validateCurrent(self: *Driver) Error!void {
        const field = self.current();
        for (self.validators) |validator| {
            if (validator.field != @as(*const Field, field)) continue;
            const buffer = form.getFieldBuffer(field, 0) orelse return error.BadArgument;
            if (validator.scalar.validate(buffer) == .reject) return error.InvalidField;
            return;
        }
    }

    // -- Repaint -----------------------------------------------------------

    /// Repaint through postForm. The merged postForm paints a whole form
    /// window and refuses to run while posted, so the driver unposts first.
    fn repaint(self: *Driver) Error!void {
        if (self.form.isPosted()) try form.unpostForm(self.form);
        try form.postForm(self.form);
        self.positionCursor();
    }

    /// Put the window cursor at the cursor's display column inside the
    /// current field and mirror it in form.currow/curcol.
    fn positionCursor(self: *Driver) void {
        const field = self.current();
        const win = self.form.targetWindow() orelse return;
        const row = lineOf(field, self.cursor);
        const y: i32 = field.top + @as(i32, @intCast(row));
        const x: i32 = field.left + @as(i32, @intCast(self.column(field)));
        ops.wmove(win, y, x) catch return;
        self.form.currow = y;
        self.form.curcol = x;
    }

    /// Display columns from the start of the cursor's row to the cursor.
    fn column(self: *Driver, field: *const Field) usize {
        const buf = field.buf[0..field.bufferLength()];
        const row = lineOf(field, self.cursor);
        const start = row * field.dcols;
        const end = @min(self.cursor, buf.len);

        var pos = start;
        var col: usize = 0;
        while (pos < end) {
            const len = scalarLenAt(buf, pos);
            if (len == 0 or pos + len > end) break;
            const decoded = mb.mbtowc(buf[pos..]) catch null;
            if (decoded) |d| {
                const w = self.width(d.value);
                if (w > 0) col += @intCast(w);
            } else {
                col += 1;
            }
            pos += len;
        }
        return col;
    }

    fn current(self: *Driver) *Field {
        // handle() rejects a null current field, and no request clears it.
        return self.form.current.?;
    }
};

// ---------------------------------------------------------------------------
// Buffer helpers
// ---------------------------------------------------------------------------

/// C Field_Has_Option checks for the edit path: O_EDIT and, with the fixed
/// FIX_FORM_INACTIVE_BUG behaviour, O_ACTIVE.
fn editable(field: *const Field) bool {
    return field.opts & (form.O_EDIT | form.O_ACTIVE) == (form.O_EDIT | form.O_ACTIVE);
}

/// Row holding a byte position, clamped to the last row.
fn lineOf(field: *const Field, pos: usize) usize {
    const clamped = @min(pos, field.bufferLength());
    return @min(clamped / field.dcols, field.drows - 1);
}

fn lineStart(field: *const Field, pos: usize) usize {
    return lineOf(field, pos) * field.dcols;
}

/// C After_End_Of_Data for one row: one past the last non-blank byte.
fn lineDataEnd(field: *const Field, row: usize) usize {
    const base = row * field.dcols;
    const limit = @min(base + field.dcols, field.bufferLength());
    var end = limit;
    while (end > base and (field.buf[end - 1] == ' ' or field.buf[end - 1] == 0)) end -= 1;
    return end;
}

/// One past the last non-blank byte of buffer 0, stopping at an embedded NUL.
fn dataEnd(field: *const Field) usize {
    const buf = field.buf[0..field.bufferLength()];
    const limit = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    var end = limit;
    while (end > 0 and buf[end - 1] == ' ') end -= 1;
    return end;
}

/// Start of the UTF-8 scalar that ends at `pos`: walk back over at most three
/// continuation bytes.
fn scalarStart(buf: []const u8, pos: usize) usize {
    var i = @min(pos, buf.len);
    if (i == 0) return 0;
    i -= 1;
    var steps: usize = 0;
    while (i > 0 and buf[i] & 0xC0 == 0x80 and steps < 3) : (steps += 1) i -= 1;
    return i;
}

/// Byte length of the UTF-8 scalar at `pos`; 0 at a NUL or past the end, and
/// one byte for input the merged decoder rejects.
fn scalarLenAt(buf: []const u8, pos: usize) usize {
    if (pos >= buf.len or buf[pos] == 0) return 0;
    const decoded = mb.mbtowc(buf[pos..]) catch return 1;
    if (decoded) |d| return d.len;
    return 0;
}

/// Insert `bytes` at `at`, shifting the rest of the row right. Denied when the
/// row has no room, matching C's E_REQUEST_DENIED insert path.
fn insertBytes(field: *Field, at: usize, bytes: []const u8) Error!void {
    const buf = field.buf[0..field.bufferLength()];
    const row = lineOf(field, at);
    const base = row * field.dcols;
    const limit = base + field.dcols;
    const end = lineDataEnd(field, row);
    if (at < base or at > end) return error.RequestDenied;
    if (end + bytes.len > limit) return error.RequestDenied;

    var i = end;
    while (i > at) : (i -= 1) buf[i - 1 + bytes.len] = buf[i - 1];
    @memcpy(buf[at..][0..bytes.len], bytes);
}

/// Remove `len` bytes at `at`, shifting the rest of the row left and blanking
/// the tail.
fn removeRange(field: *Field, at: usize, len: usize) void {
    const buf = field.buf[0..field.bufferLength()];
    const row = lineOf(field, at);
    const limit = (row + 1) * field.dcols;
    const from = @min(at + len, limit);

    var src = from;
    var dst = at;
    while (src < limit) : ({
        src += 1;
        dst += 1;
    }) buf[dst] = buf[src];
    while (dst < limit) : (dst += 1) buf[dst] = ' ';
}

/// Blank buffer 0. The NUL terminator after the cells is left alone.
fn blankBuffer(field: *Field) void {
    @memset(field.buf[0..field.bufferLength()], ' ');
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    allocator: std.mem.Allocator,
    win: *window.Window,
    field_list: []*Field,
    form_: *Form,

    /// One 1x10 field per row in a 6x24 window, not yet posted.
    fn init(allocator: std.mem.Allocator, field_count: usize) !Fixture {
        const win = try window.create(allocator, 6, 24, 0, 0, 0);
        errdefer window.destroy(win, allocator);

        const pointers = try allocator.alloc(*Field, field_count);
        errdefer allocator.free(pointers);

        var made: usize = 0;
        errdefer {
            for (pointers[0..made]) |field| form.freeField(field, allocator) catch {};
        }
        for (pointers, 0..) |*slot, i| {
            slot.* = try form.newField(allocator, 1, 10, @intCast(i), 0, 0, 0);
            made += 1;
        }

        // newForm takes ownership of the array it is given, so hand it a copy
        // and keep the original for freeing the fields after freeForm.
        const connected = try allocator.dupe(*Field, pointers);
        errdefer allocator.free(connected);
        const form_ = try form.newForm(allocator, connected);

        return .{
            .allocator = allocator,
            .win = win,
            .field_list = pointers,
            .form_ = form_,
        };
    }

    fn post(self: *Fixture) !void {
        try form.setFormWin(self.form_, self.win);
        try form.postForm(self.form_);
    }

    fn deinit(self: *Fixture) void {
        form.unpostForm(self.form_) catch {};
        form.freeForm(self.form_, self.allocator) catch {};
        for (self.field_list) |field| form.freeField(field, self.allocator) catch {};
        self.allocator.free(self.field_list);
        window.destroy(self.win, self.allocator);
    }
};

fn expectText(win: *window.Window, y: usize, x: usize, expected: []const u8) !void {
    for (expected, 0..) |ch, i| {
        try testing.expectEqual(@as(c_int, ch), (try win.getCell(y, x + i)).chars[0]);
    }
}

test "wide insert stores a CJK scalar as three UTF-8 bytes" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();
    try fixture.post();

    var driver = Driver.init(fixture.form_);
    try driver.handle(.{ .wide = 0x6F22 });

    const field = fixture.field_list[0];
    try testing.expectEqualStrings("\xE6\xBC\xA2", form.getFieldBuffer(field, 0).?[0..3]);
    try testing.expectEqual(@as(usize, 3), driver.cursor);
    // One wide glyph is two display columns, not three.
    try testing.expectEqual(@as(i16, 2), fixture.win.curx);
}

test "combining mark insert appends zero width bytes" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();
    try fixture.post();

    var driver = Driver.init(fixture.form_);
    try driver.handle(.{ .wide = 'e' });
    try driver.handle(.{ .wide = 0x0301 });

    const field = fixture.field_list[0];
    try testing.expectEqualStrings("e\xCC\x81", form.getFieldBuffer(field, 0).?[0..3]);
    // The mark's two bytes advance the cursor but not its column.
    try testing.expectEqual(@as(usize, 3), driver.cursor);
    try testing.expectEqual(@as(i16, 1), fixture.win.curx);
}

test "wide backspace removes the whole scalar not one byte" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();
    try fixture.post();

    const field = fixture.field_list[0];
    var driver = Driver.init(fixture.form_);
    try driver.handle(.{ .wide = 0x6F22 });
    try driver.handle(.{ .request = REQ_DEL_PREV });

    try testing.expectEqual(@as(usize, 0), driver.cursor);
    try testing.expectEqualStrings("          ", form.getFieldBuffer(field, 0).?);

    // A combining mark is removed as its own scalar, leaving the base.
    try driver.handle(.{ .wide = 'e' });
    try driver.handle(.{ .wide = 0x0301 });
    try driver.handle(.{ .request = REQ_DEL_PREV });
    try testing.expectEqualStrings("e", form.getFieldBuffer(field, 0).?[0..1]);
    try testing.expectEqual(@as(usize, 1), driver.cursor);
}

test "wide delete removes the whole scalar at the cursor" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();
    try fixture.post();

    const field = fixture.field_list[0];
    var driver = Driver.init(fixture.form_);
    try driver.handle(.{ .wide = 0x6F22 });
    try driver.handle(.{ .request = REQ_BEG_FIELD });
    try driver.handle(.{ .request = REQ_DEL_CHAR });

    try testing.expectEqual(@as(usize, 0), driver.cursor);
    try testing.expectEqualStrings("          ", form.getFieldBuffer(field, 0).?);
}

test "overlay mode replaces one scalar" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();
    try fixture.post();

    const field = fixture.field_list[0];
    var driver = Driver.init(fixture.form_);
    try driver.handle(.{ .wide = 'a' });
    try driver.handle(.{ .wide = 'b' });
    try driver.handle(.{ .request = REQ_BEG_FIELD });
    try driver.handle(.{ .request = REQ_OVL_MODE });
    try driver.handle(.{ .wide = 'X' });

    try testing.expectEqualStrings("Xb", form.getFieldBuffer(field, 0).?[0..2]);
    try driver.handle(.{ .request = REQ_INS_MODE });
    try driver.handle(.{ .wide = 'Y' });
    try testing.expectEqualStrings("XYb", form.getFieldBuffer(field, 0).?[0..3]);
}

test "field navigation moves between fields and resets the cursor" {
    var fixture = try Fixture.init(testing.allocator, 2);
    defer fixture.deinit();
    try fixture.post();

    var driver = Driver.init(fixture.form_);
    try testing.expectEqual(fixture.field_list[0], fixture.form_.current.?);

    try driver.handle(.{ .request = REQ_NEXT_FIELD });
    try testing.expectEqual(fixture.field_list[1], fixture.form_.current.?);
    try testing.expectEqual(@as(usize, 0), driver.cursor);

    try driver.handle(.{ .request = REQ_PREV_FIELD });
    try testing.expectEqual(fixture.field_list[0], fixture.form_.current.?);

    try driver.handle(.{ .request = REQ_LAST_FIELD });
    try testing.expectEqual(fixture.field_list[1], fixture.form_.current.?);

    try driver.handle(.{ .request = REQ_FIRST_FIELD });
    try testing.expectEqual(fixture.field_list[0], fixture.form_.current.?);
}

test "intra-field navigation walks scalar boundaries" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();
    try fixture.post();

    var driver = Driver.init(fixture.form_);
    try driver.handle(.{ .wide = 'a' });
    try driver.handle(.{ .wide = 0x6F22 });

    try driver.handle(.{ .request = REQ_END_FIELD });
    try testing.expectEqual(@as(usize, 4), driver.cursor);

    try driver.handle(.{ .request = REQ_LEFT_CHAR });
    try testing.expectEqual(@as(usize, 1), driver.cursor);
    try driver.handle(.{ .request = REQ_LEFT_CHAR });
    try testing.expectEqual(@as(usize, 0), driver.cursor);
    try testing.expectError(error.RequestDenied, driver.handle(.{ .request = REQ_LEFT_CHAR }));

    try driver.handle(.{ .request = REQ_RIGHT_CHAR });
    try testing.expectEqual(@as(usize, 1), driver.cursor);

    try driver.handle(.{ .request = REQ_BEG_FIELD });
    try testing.expectEqual(@as(usize, 0), driver.cursor);
}

test "a wide value that collides with a request code is data" {
    var fixture = try Fixture.init(testing.allocator, 2);
    defer fixture.deinit();
    try fixture.post();

    const first = fixture.field_list[0];
    var driver = Driver.init(fixture.form_);
    // U+0204 has the numeric value of REQ_NEXT_FIELD.
    try driver.handle(.{ .wide = 0x0204 });

    try testing.expectEqual(first, fixture.form_.current.?);
    try testing.expectEqualStrings("\xC8\x84", form.getFieldBuffer(first, 0).?[0..2]);
}

test "validation rejects an invalid buffer" {
    var fixture = try Fixture.init(testing.allocator, 2);
    defer fixture.deinit();
    try fixture.post();

    const first = fixture.field_list[0];
    var driver = Driver.init(fixture.form_);
    driver.validators = &.{
        .{ .field = first, .scalar = .{ .integer = .{} } },
    };

    try form.setFieldBuffer(first, 0, "12x");
    try testing.expectError(error.InvalidField, driver.handle(.{ .request = REQ_VALIDATION }));
    // An invalid field cannot be left either.
    try testing.expectError(error.InvalidField, driver.handle(.{ .request = REQ_NEXT_FIELD }));
    try testing.expectEqual(first, fixture.form_.current.?);

    try form.setFieldBuffer(first, 0, "42");
    try driver.handle(.{ .request = REQ_VALIDATION });
}

test "post repaints the entered text" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();
    try fixture.post();

    var driver = Driver.init(fixture.form_);
    try driver.handle(.{ .wide = 'h' });
    try driver.handle(.{ .wide = 'i' });

    try expectText(fixture.win, 0, 0, "hi");
    try testing.expectEqual(@as(i16, 2), fixture.win.curx);
}

test "post shows a CJK scalar across its byte columns" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();
    try fixture.post();

    var driver = Driver.init(fixture.form_);
    try driver.handle(.{ .wide = 0x6F22 });

    // The merged postForm paints buffer bytes through the narrow add path,
    // so each UTF-8 byte appears as its unctrl expansion (E6 -> M-f,
    // BC -> M-<, A2 -> M-"). The wide glyph's columns are still what the
    // driver cursor tracks, two for U+6F22.
    try expectText(fixture.win, 0, 0, "M-fM-<M-\"");
    try testing.expectEqual(@as(i16, 2), fixture.win.curx);
}

test "the driver requires a posted form with a current field" {
    var fixture = try Fixture.init(testing.allocator, 1);
    defer fixture.deinit();

    var driver = Driver.init(fixture.form_);
    try testing.expectError(error.NotPosted, driver.handle(.{ .wide = 'x' }));

    try fixture.post();
    try driver.handle(.{ .wide = 'x' });

    // A request code outside the handled set is E_UNKNOWN_COMMAND.
    try testing.expectError(
        error.UnknownCommand,
        driver.handle(.{ .request = KEY_MAX + 1 }),
    );
}

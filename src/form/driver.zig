//! Narrow form driver: inter-field navigation, in-field byte editing and
//! field validation. Mirrors the request subset of ncurses/form frm_driver.c
//! (form_driver, Inter_Field_Navigation, Field_Editing, Data_Entry,
//! FV_Validation and the Next/Previous_Field_On_Page walkers).
//!
//! The merged FORM has one caller window, no per-field window, page array,
//! hooks or form options, so this slice:
//! - walks fields in array order, skips non-selectable fields and wraps,
//!   like Next/Previous_Field_On_Page; O_BS_OVERLOAD behaves as its C
//!   default (on);
//! - edits buffer 0 of the current field directly. C edits the field window
//!   and copies it back; the merged FIELD keeps the cursor as a byte offset
//!   in buffer 0 instead of FORM.currow/curcol, so each field remembers its
//!   position across visits;
//! - validates through the scalar descriptors in fields.zig. A FIELD has no
//!   type slot in the merged struct, so the caller passes one optional
//!   validator per field, parallel to form.fields. C's _FCHECK_REQUIRED and
//!   O_PASSOK gating is not modeled: a supplied validator always runs.
//!
//! Repainting goes through postForm, the merged painter. postForm refuses an
//! already posted form, so the driver clears the POSTED bit for the repaint
//! and restores it if painting fails.
//!
//! C's E_* return codes are Zig errors here (E_OK is a successful return):
//! E_INVALID_FIELD InvalidField, E_NOT_POSTED NotPosted, E_REQUEST_DENIED
//! RequestDenied, E_NOT_CONNECTED NotConnected, E_UNKNOWN_COMMAND
//! UnknownCommand.

const std = @import("std");
const ops = @import("../base/ops.zig");
const form_mod = @import("../form.zig");
const fields = @import("fields.zig");

pub const Field = form_mod.Field;
pub const Form = form_mod.Form;
pub const POSTED = form_mod.POSTED;

// ---------------------------------------------------------------------------
// Requests (form.h REQ_* constants, KEY_MAX plus an offset)
// ---------------------------------------------------------------------------

pub const KEY_MAX: i32 = 0x1ff;
pub const MIN_FORM_COMMAND: i32 = KEY_MAX + 1;
pub const MAX_FORM_COMMAND: i32 = KEY_MAX + 57;

pub const REQ_NEXT_FIELD: i32 = KEY_MAX + 5;
pub const REQ_PREV_FIELD: i32 = KEY_MAX + 6;
pub const REQ_FIRST_FIELD: i32 = KEY_MAX + 7;
pub const REQ_LAST_FIELD: i32 = KEY_MAX + 8;
pub const REQ_INS_CHAR: i32 = KEY_MAX + 32;
pub const REQ_DEL_CHAR: i32 = KEY_MAX + 34;
pub const REQ_DEL_PREV: i32 = KEY_MAX + 35;
pub const REQ_DEL_LINE: i32 = KEY_MAX + 36;
pub const REQ_CLR_FIELD: i32 = KEY_MAX + 40;
pub const REQ_VALIDATION: i32 = KEY_MAX + 55;

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

/// Failures of the driver, each standing for one of C's negative E_* return
/// codes (see the module documentation for the mapping).
pub const Error = error{
    InvalidField,
    NotConnected,
    NotPosted,
    RequestDenied,
    UnknownCommand,
};

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

/// C form_driver for the narrow request subset. `validators` is parallel to
/// `form.fields`: entry i is the scalar type of field i, a null entry or a
/// missing tail means the field has no type (C field->type == NULL).
pub fn formDriver(form: *Form, request: i32, validators: []const ?fields.Scalar) Error!void {
    if (form.fields.len == 0 or form.current == null) return error.NotConnected;
    if (!form.isPosted()) return error.NotPosted;

    if (request >= MIN_FORM_COMMAND and request <= MAX_FORM_COMMAND) {
        switch (request) {
            REQ_NEXT_FIELD => try navigate(form, validators, .next),
            REQ_PREV_FIELD => try navigate(form, validators, .prev),
            REQ_FIRST_FIELD => try navigate(form, validators, .first),
            REQ_LAST_FIELD => try navigate(form, validators, .last),
            REQ_INS_CHAR => try insertRequest(form),
            REQ_DEL_CHAR => try deleteAt(form),
            REQ_DEL_PREV => try deletePrevious(form, validators),
            REQ_DEL_LINE => try deleteLine(form),
            REQ_CLR_FIELD => try clearField(form),
            REQ_VALIDATION => try validate(form, validators),
            else => return error.UnknownCommand,
        }
    } else if (request >= 0 and request <= 0xff and std.ascii.isPrint(@intCast(request))) {
        try dataEntry(form, @intCast(request));
    } else {
        return error.UnknownCommand;
    }
    repaint(form);
}

fn currentField(form: *Form) Error!*Field {
    return form.current orelse error.NotConnected;
}

/// C Field_Editing's guard for every non-overloaded editing request.
fn requireEditable(field: *const Field) Error!void {
    if (field.opts & form_mod.O_EDIT == 0) return error.RequestDenied;
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

/// C _nc_Internal_Validation without the status-bit gating: run the current
/// field's validator over buffer 0. A rejected buffer is E_INVALID_FIELD.
fn validate(form: *Form, validators: []const ?fields.Scalar) Error!void {
    const field = try currentField(form);
    if (field.index >= validators.len) return;
    const scalar = validators[field.index] orelse return;
    const buffer = field.buf[0..field.bufferLength()];
    if (scalar.validate(buffer) == .reject) return error.InvalidField;
}

// ---------------------------------------------------------------------------
// Inter-field navigation
// ---------------------------------------------------------------------------

const Move = enum { next, prev, first, last };

/// C Inter_Field_Navigation around the page walkers: the current field is
/// validated before it is left, and a failed validation keeps it current.
fn navigate(form: *Form, validators: []const ?fields.Scalar, move: Move) Error!void {
    try validate(form, validators);
    switch (move) {
        .next => _ = form.nextField() catch return error.RequestDenied,
        .prev => _ = form.prevField() catch return error.RequestDenied,
        .first => try firstField(form),
        .last => try lastField(form),
    }
}

/// FN_First_Field: the first selectable field in array order.
fn firstField(form: *Form) Error!void {
    for (form.fields) |field| {
        if (!field.isSelectable()) continue;
        form.setCurrentField(field) catch return error.RequestDenied;
        return;
    }
    return error.RequestDenied;
}

/// FN_Last_Field: the last selectable field in array order.
fn lastField(form: *Form) Error!void {
    var index = form.fields.len;
    while (index > 0) {
        index -= 1;
        const field = form.fields[index];
        if (!field.isSelectable()) continue;
        form.setCurrentField(field) catch return error.RequestDenied;
        return;
    }
    return error.RequestDenied;
}

// ---------------------------------------------------------------------------
// Editing
// ---------------------------------------------------------------------------

/// Enter a printable character at the cursor and advance it (C Data_Entry in
/// insert mode). Overlay mode, O_BLANK, autoskip and growable fields are not
/// part of this slice.
fn dataEntry(form: *Form, ch: u8) Error!void {
    const field = try currentField(form);
    if (field.opts & (form_mod.O_EDIT | form_mod.O_ACTIVE) !=
        (form_mod.O_EDIT | form_mod.O_ACTIVE)) return error.RequestDenied;
    if (!roomInLine(field)) return error.RequestDenied;
    insertAt(field, ch);
    advance(field);
}

/// FE_Insert_Character: insert a blank at the cursor, leaving it in place.
fn insertRequest(form: *Form) Error!void {
    const field = try currentField(form);
    try requireEditable(field);
    if (!roomInLine(field)) return error.RequestDenied;
    insertAt(field, ' ');
}

/// FE_Delete_Character: delete the byte under the cursor.
fn deleteAt(form: *Form) Error!void {
    const field = try currentField(form);
    try requireEditable(field);
    deleteByte(field);
}

/// FE_Delete_Previous: backspace. At the first position O_BS_OVERLOAD (the C
/// default) leaves the field; on a wrapped line the byte joins the row above,
/// as C's line handling does.
fn deletePrevious(form: *Form, validators: []const ?fields.Scalar) Error!void {
    const field = try currentField(form);
    if (field.cursor == 0) {
        try navigate(form, validators, .prev);
        return;
    }
    try requireEditable(field);
    if (field.cursor % field.dcols == 0) {
        try joinPreviousRow(field);
        return;
    }
    field.cursor -= 1;
    deleteByte(field);
}

/// FE_Delete_Line: delete the cursor's row, shift later rows up and blank the
/// last row. The cursor moves to column 0 of the same row.
fn deleteLine(form: *Form) Error!void {
    const field = try currentField(form);
    try requireEditable(field);
    const row = cursorOffset(field) / field.dcols;
    deleteLineAt(field, row);
    field.cursor = row * field.dcols;
}

/// FE_Clear_Field: blank the whole buffer and go to its first position.
fn clearField(form: *Form) Error!void {
    const field = try currentField(form);
    try requireEditable(field);
    @memset(field.buf[0..field.bufferLength()], ' ');
    field.cursor = 0;
}

// ---------------------------------------------------------------------------
// Buffer helpers
// ---------------------------------------------------------------------------

/// The field cursor clamped into buffer 0.
fn cursorOffset(field: *const Field) usize {
    const length = field.bufferLength();
    return if (field.cursor < length) field.cursor else length - 1;
}

fn rowStart(field: *const Field, cursor: usize) usize {
    return (cursor / field.dcols) * field.dcols;
}

/// C Is_There_Room_For_A_Char_In_Line for a fixed-size field: the last cell of
/// the cursor's row must still be blank.
fn roomInLine(field: *const Field) bool {
    const start = rowStart(field, cursorOffset(field));
    return field.buf[start + field.dcols - 1] == ' ';
}

/// C winsch for one byte: insert at the cursor, shifting the row right and
/// dropping its last cell.
fn insertAt(field: *Field, ch: u8) void {
    const cursor = cursorOffset(field);
    const start = rowStart(field, cursor);
    const col = cursor - start;
    const row = field.buf[start .. start + field.dcols];
    var i = field.dcols - 1;
    while (i > col) : (i -= 1) row[i] = row[i - 1];
    row[col] = ch;
}

/// C wdelch for one byte: remove the cursor cell, shift the row left and blank
/// its last cell.
fn deleteByte(field: *Field) void {
    const cursor = cursorOffset(field);
    const start = rowStart(field, cursor);
    const col = cursor - start;
    const row = field.buf[start .. start + field.dcols];
    var i = col;
    while (i + 1 < field.dcols) : (i += 1) row[i] = row[i + 1];
    row[field.dcols - 1] = ' ';
}

/// IFN_Next_Character: one cell forward, staying on the last cell at the end
/// of the field.
fn advance(field: *Field) void {
    if (field.cursor + 1 < field.bufferLength()) field.cursor += 1;
}

/// After_End_Of_Data for one buffer row.
fn dataEnd(row: []const u8) usize {
    var end = row.len;
    while (end > 0 and row[end - 1] == ' ') end -= 1;
    return end;
}

/// Delete `row` and shift the rows below it up, blanking the last row.
fn deleteLineAt(field: *Field, row: usize) void {
    const width = field.dcols;
    const length = field.bufferLength();
    const start = row * width;
    std.mem.copyForwards(u8, field.buf[start .. length - width], field.buf[start + width .. length]);
    @memset(field.buf[length - width .. length], ' ');
}

/// The multi-row half of FE_Delete_Previous: pull the cursor row's data onto
/// the row above, drop the cursor row and put the cursor after the data there.
fn joinPreviousRow(field: *Field) Error!void {
    const row = field.cursor / field.dcols;
    const width = field.dcols;
    const prev_start = (row - 1) * width;
    const this_start = row * width;

    const prev_end = dataEnd(field.buf[prev_start..][0..width]);
    const this_end = dataEnd(field.buf[this_start..][0..width]);
    if (this_end > width - prev_end) return error.RequestDenied;

    std.mem.copyForwards(
        u8,
        field.buf[prev_start + prev_end .. this_start],
        field.buf[this_start .. this_start + this_end],
    );
    deleteLineAt(field, row);
    field.cursor = prev_start + prev_end;
}

// ---------------------------------------------------------------------------
// Repaint
// ---------------------------------------------------------------------------

/// Repaint every field through postForm and put the window cursor back at the
/// current field's cursor.
fn repaint(form: *Form) void {
    if (!form.isPosted()) return;
    form.status &= ~POSTED;
    form_mod.postForm(form) catch {
        form.status |= POSTED;
        return;
    };
    positionCursor(form);
}

fn positionCursor(form: *Form) void {
    const field = form.current orelse return;
    const win = form.targetWindow() orelse return;
    const cursor = cursorOffset(field);
    const row: i32 = @intCast(cursor / field.dcols);
    const col: i32 = @intCast(cursor % field.dcols);
    form.currow = field.top + row;
    form.curcol = field.left + col;
    ops.wmove(win, form.currow, form.curcol) catch {};
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const window = @import("../core/window.zig");

const FieldSpec = struct {
    rows: usize,
    cols: usize,
    top: i32,
    left: i32,
    text: []const u8 = "",
    inactive: bool = false,
};

/// A posted form over a 6x20 window with one field per spec.
const Fixture = struct {
    allocator: std.mem.Allocator,
    win: *window.Window,
    fields: []*Field,
    form: *Form,

    fn init(specs: []const FieldSpec) !Fixture {
        const allocator = std.testing.allocator;
        const win = try window.create(allocator, 6, 20, 0, 0, 0);
        errdefer window.destroy(win, allocator);

        const field_list = try allocator.alloc(*Field, specs.len);
        var made: usize = 0;
        errdefer {
            for (field_list[0..made]) |field| form_mod.freeField(field, allocator) catch {};
            allocator.free(field_list);
        }
        for (specs, 0..) |spec, i| {
            const field = try form_mod.newField(allocator, spec.rows, spec.cols, spec.top, spec.left, 0, 0);
            field_list[i] = field;
            made += 1;
            if (spec.text.len > 0) try form_mod.setFieldBuffer(field, 0, spec.text);
            if (spec.inactive) field.opts &= ~form_mod.O_ACTIVE;
        }

        // The form takes ownership of its field array; keep the fixture's
        // list so the FIELD objects can still be freed after freeForm.
        const form_fields = try allocator.dupe(*Field, field_list);
        const form = form_mod.newForm(allocator, form_fields) catch |err| {
            allocator.free(form_fields);
            return err;
        };
        errdefer form_mod.freeForm(form, allocator) catch {};
        try form_mod.setFormWin(form, win);
        try form_mod.postForm(form);
        return .{ .allocator = allocator, .win = win, .fields = field_list, .form = form };
    }

    fn deinit(self: *Fixture) void {
        form_mod.unpostForm(self.form) catch {};
        form_mod.freeForm(self.form, self.allocator) catch {};
        for (self.fields) |field| form_mod.freeField(field, self.allocator) catch {};
        self.allocator.free(self.fields);
        window.destroy(self.win, self.allocator);
    }
};

fn expectWindowText(win: *window.Window, y: usize, x: usize, expected: []const u8) !void {
    for (expected, 0..) |ch, i| {
        try std.testing.expectEqual(@as(c_int, ch), (try win.getCell(y, x + i)).chars[0]);
    }
}

fn fieldText(field: *const Field) []const u8 {
    return form_mod.getFieldBuffer(field, 0).?;
}

test "navigation walks fields in order, skipping non-selectable ones" {
    var f = try Fixture.init(&.{
        .{ .rows = 1, .cols = 4, .top = 0, .left = 0 },
        .{ .rows = 1, .cols = 4, .top = 1, .left = 0, .inactive = true },
        .{ .rows = 1, .cols = 4, .top = 2, .left = 0 },
    });
    defer f.deinit();

    try std.testing.expectEqual(f.fields[0], f.form.current.?);
    try formDriver(f.form, REQ_NEXT_FIELD, &.{});
    try std.testing.expectEqual(f.fields[2], f.form.current.?);
    try formDriver(f.form, REQ_NEXT_FIELD, &.{});
    try std.testing.expectEqual(f.fields[0], f.form.current.?); // wraps
    try formDriver(f.form, REQ_PREV_FIELD, &.{});
    try std.testing.expectEqual(f.fields[2], f.form.current.?); // wraps backwards
    try formDriver(f.form, REQ_FIRST_FIELD, &.{});
    try std.testing.expectEqual(f.fields[0], f.form.current.?);
    try formDriver(f.form, REQ_LAST_FIELD, &.{});
    try std.testing.expectEqual(f.fields[2], f.form.current.?);
}

test "insert and backspace edit the buffer and the posted window" {
    var f = try Fixture.init(&.{.{ .rows = 1, .cols = 5, .top = 0, .left = 2, .text = "abc  " }});
    defer f.deinit();
    const field = f.fields[0];

    // Printable data is inserted at the cursor and advances it.
    try formDriver(f.form, 'X', &.{});
    try std.testing.expectEqualStrings("Xabc ", fieldText(field));
    try std.testing.expectEqual(@as(usize, 1), field.cursor);
    try expectWindowText(f.win, 0, 2, "Xabc");

    // REQ_INS_CHAR inserts a blank without moving the cursor.
    try formDriver(f.form, REQ_INS_CHAR, &.{});
    try std.testing.expectEqualStrings("X abc", fieldText(field));
    try std.testing.expectEqual(@as(usize, 1), field.cursor);
    try expectWindowText(f.win, 0, 2, "X abc");

    // Delete right removes the byte at the cursor.
    try formDriver(f.form, REQ_DEL_CHAR, &.{});
    try std.testing.expectEqualStrings("Xabc ", fieldText(field));
    try expectWindowText(f.win, 0, 2, "Xabc");

    // Delete left (backspace) removes the byte before the cursor.
    try formDriver(f.form, REQ_DEL_PREV, &.{});
    try std.testing.expectEqualStrings("abc  ", fieldText(field));
    try std.testing.expectEqual(@as(usize, 0), field.cursor);
    try expectWindowText(f.win, 0, 2, "abc");

    // Clear field blanks the buffer and homes the cursor.
    try formDriver(f.form, REQ_CLR_FIELD, &.{});
    try std.testing.expectEqualStrings("     ", fieldText(field));
    try std.testing.expectEqual(@as(usize, 0), field.cursor);
    try expectWindowText(f.win, 0, 2, "     ");
}

test "validation rejects an invalid field on leave and accepts a corrected one" {
    var f = try Fixture.init(&.{
        .{ .rows = 1, .cols = 4, .top = 0, .left = 0, .text = "12x " },
        .{ .rows = 1, .cols = 4, .top = 1, .left = 0, .text = "7   " },
    });
    defer f.deinit();

    const validators = [_]?fields.Scalar{
        .{ .integer = .{} },
        .{ .integer = .{} },
    };

    try std.testing.expectError(error.InvalidField, formDriver(f.form, REQ_NEXT_FIELD, &validators));
    try std.testing.expectEqual(f.fields[0], f.form.current.?);

    try form_mod.setFieldBuffer(f.fields[0], 0, "42");
    try formDriver(f.form, REQ_NEXT_FIELD, &validators);
    try std.testing.expectEqual(f.fields[1], f.form.current.?);

    // REQ_VALIDATION checks the current field and keeps it on failure.
    try form_mod.setFieldBuffer(f.fields[1], 0, "nope");
    try std.testing.expectError(error.InvalidField, formDriver(f.form, REQ_VALIDATION, &validators));
    try std.testing.expectError(error.InvalidField, formDriver(f.form, REQ_PREV_FIELD, &validators));
    try std.testing.expectEqual(f.fields[1], f.form.current.?);

    // A field without a registered type is not checked (C field->type NULL).
    try formDriver(f.form, REQ_VALIDATION, &.{});

    try form_mod.setFieldBuffer(f.fields[1], 0, "9");
    try formDriver(f.form, REQ_VALIDATION, &validators);
    try formDriver(f.form, REQ_PREV_FIELD, &validators);
    try std.testing.expectEqual(f.fields[0], f.form.current.?);
}

test "delete line shifts rows up and blanks the buffer" {
    var f = try Fixture.init(&.{.{ .rows = 2, .cols = 4, .top = 0, .left = 0, .text = "abcdwxyz" }});
    defer f.deinit();
    const field = f.fields[0];
    field.cursor = 1;

    try formDriver(f.form, REQ_DEL_LINE, &.{});
    try std.testing.expectEqualStrings("wxyz    ", fieldText(field));
    try std.testing.expectEqual(@as(usize, 0), field.cursor);
    try expectWindowText(f.win, 0, 0, "wxyz");
    try expectWindowText(f.win, 1, 0, "    ");

    try formDriver(f.form, REQ_DEL_LINE, &.{});
    try std.testing.expectEqualStrings("        ", fieldText(field));
    try expectWindowText(f.win, 0, 0, "    ");
    try expectWindowText(f.win, 1, 0, "    ");
}

test "boundary requests are denied and unknown requests rejected" {
    var f = try Fixture.init(&.{
        .{ .rows = 1, .cols = 4, .top = 0, .left = 0, .text = "ab  " },
        .{ .rows = 1, .cols = 4, .top = 1, .left = 0, .inactive = true },
    });
    defer f.deinit();

    // Backspace at the first position wraps to the previous selectable
    // field; with none left it is denied.
    try formDriver(f.form, REQ_DEL_PREV, &.{});
    try std.testing.expectEqual(f.fields[0], f.form.current.?);
    f.fields[0].opts &= ~form_mod.O_ACTIVE;
    try std.testing.expectError(error.RequestDenied, formDriver(f.form, REQ_DEL_PREV, &.{}));

    // No selectable field is left once the current one is deactivated too.
    try std.testing.expectError(error.RequestDenied, formDriver(f.form, REQ_NEXT_FIELD, &.{}));
    try std.testing.expectError(error.RequestDenied, formDriver(f.form, REQ_FIRST_FIELD, &.{}));
    try std.testing.expectError(error.RequestDenied, formDriver(f.form, REQ_LAST_FIELD, &.{}));

    // Editing requests and data entry need O_EDIT.
    f.fields[0].opts |= form_mod.O_ACTIVE;
    f.fields[0].opts &= ~form_mod.O_EDIT;
    try std.testing.expectError(error.RequestDenied, formDriver(f.form, REQ_INS_CHAR, &.{}));
    try std.testing.expectError(error.RequestDenied, formDriver(f.form, 'x', &.{}));
    try std.testing.expectError(error.RequestDenied, formDriver(f.form, REQ_DEL_CHAR, &.{}));

    // An in-range request this slice does not port (REQ_NEXT_PAGE) and a
    // non-printable byte.
    try std.testing.expectError(error.UnknownCommand, formDriver(f.form, MIN_FORM_COMMAND, &.{}));
    try std.testing.expectError(error.UnknownCommand, formDriver(f.form, 0x07, &.{}));

    // A form that is not posted.
    try form_mod.unpostForm(f.form);
    try std.testing.expectError(error.NotPosted, formDriver(f.form, REQ_NEXT_FIELD, &.{}));

    // A form with no connected fields.
    var empty = Form{ .fields = &.{} };
    try std.testing.expectError(error.NotConnected, formDriver(&empty, REQ_NEXT_FIELD, &.{}));
}

test "backspace at a wrapped row start joins the row above" {
    var f = try Fixture.init(&.{.{ .rows = 2, .cols = 4, .top = 0, .left = 0, .text = "ab  cd  " }});
    defer f.deinit();
    const field = f.fields[0];
    field.cursor = 4; // row 1, column 0

    try formDriver(f.form, REQ_DEL_PREV, &.{});
    try std.testing.expectEqualStrings("abcd    ", fieldText(field));
    try std.testing.expectEqual(@as(usize, 2), field.cursor);
    try expectWindowText(f.win, 0, 0, "abcd");
}

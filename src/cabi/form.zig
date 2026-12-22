//! C ABI shims for the form library (form.h): the FIELD and FORM entry
//! points, delegating to the merged implementation in src/form.zig and the
//! drivers in src/form/driver.zig and src/form/driver_w.zig.
//!
//! Every export carries the full C prototype from form.h. FIELD, FORM,
//! FIELDTYPE, WINDOW and SCREEN are opaque at this boundary: a FIELD handle is
//! the merged `Field` node and a FORM handle the merged `Form`, so pointers
//! are cast at the edge. form.h exposes struct members, but the merged layouts
//! differ; only pointers are exchanged, never member offsets.
//!
//! post_form installs stdscr as the form window when the caller set neither a
//! window nor a subwindow: the merged postForm has no stdscr fallback, so the
//! default is resolved here through the ncursesw library that owns the screen.
//! C points FORM.win and FORM.sub at stdscr when the form is created (and
//! form_win falls back to stdscr); here form_win reports stdscr only after
//! post_form, and new_form needs no initialized screen.
//!
//! Field types: the exported TYPE_* variables point at marker bytes, not at C
//! typenode structs. set_field_type recognizes them, reads the C varargs and
//! records the matching merged Scalar validator per field; field_type hands
//! the marker back. A FIELDTYPE this shim did not export is refused with
//! E_BAD_ARGUMENT. The per-field table is process-wide, as the C library's
//! globals are.
//!
//! form_driver delegates to the narrow merged driver and form_driver_w to the
//! wide one, keeping its cursor, mode and modified flag in a per-FORM Driver
//! across calls (C keeps them in FORM and its driver globals). Request codes
//! are the same form.h values in both, so they pass through unchanged.
//!
//! Not exported, because the merged model has no member or entry point for
//! them: link_field (linked fields), set_max_field (growable fields),
//! set_new_page/new_page, set_form_page/form_page (pages), the
//! justification/attribute/pad/status/userptr field accessors, the form and
//! field hook setters and getters, form options, set_form_fields,
//! form_fields (the merged array is a Zig slice, not a NULL-terminated C
//! array), form_request_by_name/form_request_name (request name table),
//! data_ahead/data_behind, field_arg, new_fieldtype, link_fieldtype,
//! free_fieldtype, set_fieldtype_arg and set_fieldtype_choice (custom C
//! fieldtypes).

const std = @import("std");
const zcurses = @import("zcurses");

const form = zcurses.form;
const fields = zcurses.form_fields;
const narrow = zcurses.form_driver.narrow;
const wide = zcurses.form_driver.wide;
const tries = zcurses.input.tries;
const ops = zcurses.base.ops;
const window = zcurses.core.window;

/// C FIELD, FORM, FIELDTYPE, WINDOW and SCREEN are opaque here; only pointers
/// cross the boundary.
const FIELD = opaque {};
const FORM = opaque {};
const FIELDTYPE = opaque {};
const WINDOW = opaque {};
const SCREEN = opaque {};

/// C E_* return codes from eti.h.
const E_OK: c_int = 0;
const E_SYSTEM_ERROR: c_int = -1;
const E_BAD_ARGUMENT: c_int = -2;
const E_POSTED: c_int = -3;
const E_CONNECTED: c_int = -4;
const E_BAD_STATE: c_int = -5;
const E_NO_ROOM: c_int = -6;
const E_NOT_POSTED: c_int = -7;
const E_UNKNOWN_COMMAND: c_int = -8;
const E_NOT_CONNECTED: c_int = -11;
const E_REQUEST_DENIED: c_int = -12;
const E_INVALID_FIELD: c_int = -13;

const allocator = std.heap.c_allocator;

/// initscr from libncursesw: the only exported way to reach stdscr, since the
/// stdscr data symbol is not part of the shim.
extern fn initscr() ?*WINDOW;

fn windowFrom(handle: ?*WINDOW) ?*window.Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn windowHandle(win: *window.Window) *WINDOW {
    return @ptrCast(win);
}

/// stdscr, the window C uses for a form with no explicit window: reached
/// through the ncursesw library that owns the screen.
fn defaultWindow() ?*window.Window {
    return windowFrom(initscr());
}

fn fieldFrom(handle: ?*FIELD) ?*form.Field {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn fieldConstFrom(handle: ?*const FIELD) ?*const form.Field {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn fieldHandle(merged: *form.Field) *FIELD {
    return @ptrCast(merged);
}

fn formFrom(handle: ?*FORM) ?*form.Form {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn formConstFrom(handle: ?*const FORM) ?*const form.Form {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn formHandle(merged: *form.Form) *FORM {
    return @ptrCast(merged);
}

/// C's negative E_* code for a merged error. Out-of-memory and other
/// unmapped failures are E_SYSTEM_ERROR.
fn codeOf(err: anyerror) c_int {
    return switch (err) {
        error.BadArgument => E_BAD_ARGUMENT,
        error.Connected => E_CONNECTED,
        error.NotConnected => E_NOT_CONNECTED,
        error.Posted => E_POSTED,
        error.NotPosted => E_NOT_POSTED,
        error.NoRoom => E_NO_ROOM,
        error.RequestDenied => E_REQUEST_DENIED,
        error.InvalidField => E_INVALID_FIELD,
        error.UnknownCommand => E_UNKNOWN_COMMAND,
        else => E_SYSTEM_ERROR,
    };
}

/// Narrow an unsigned geometry count to a C int, saturating at its maximum.
fn asInt(value: usize) c_int {
    return std.math.cast(c_int, value) orelse std.math.maxInt(c_int);
}

// ---------------------------------------------------------------------------
// Field type descriptors
// ---------------------------------------------------------------------------

/// Marker objects behind the exported TYPE_* variables. Their addresses only
/// identify a built-in type; they are not C typenode structs.
var type_markers: [7]u8 = @splat(0);

/// Which built-in field type a TYPE_* marker stands for.
const TypeKind = enum { alpha, alnum, integer, numeric, ipv4, enum_type, regexp };

export var TYPE_ALPHA: ?*FIELDTYPE = @ptrCast(&type_markers[0]);
export var TYPE_ALNUM: ?*FIELDTYPE = @ptrCast(&type_markers[1]);
export var TYPE_ENUM: ?*FIELDTYPE = @ptrCast(&type_markers[2]);
export var TYPE_INTEGER: ?*FIELDTYPE = @ptrCast(&type_markers[3]);
export var TYPE_NUMERIC: ?*FIELDTYPE = @ptrCast(&type_markers[4]);
export var TYPE_REGEXP: ?*FIELDTYPE = @ptrCast(&type_markers[5]);
export var TYPE_IPV4: ?*FIELDTYPE = @ptrCast(&type_markers[6]);

fn kindOf(descriptor: *const FIELDTYPE) ?TypeKind {
    const address = @intFromPtr(descriptor);
    const base = @intFromPtr(&type_markers);
    if (address < base or address >= base + type_markers.len) return null;
    return switch (address - base) {
        0 => .alpha,
        1 => .alnum,
        2 => .enum_type,
        3 => .integer,
        4 => .numeric,
        5 => .regexp,
        6 => .ipv4,
        else => unreachable,
    };
}

/// The C field type recorded for one FIELD, with the argument copies it owns.
const FieldEntry = struct {
    descriptor: *FIELDTYPE,
    scalar: fields.Scalar,
    /// C kwds for TYPE_ENUM, copied out of set_field_type's varargs.
    choices: []const []const u8 = &.{},
    /// C pattern for TYPE_REGEXP, copied out of set_field_type's varargs.
    pattern: ?[]u8 = null,
};

var field_types: std.AutoHashMapUnmanaged(*form.Field, FieldEntry) = .{};

fn freeEntryOwned(entry: FieldEntry) void {
    for (entry.choices) |choice| allocator.free(choice);
    if (entry.choices.len > 0) allocator.free(entry.choices);
    if (entry.pattern) |pattern| allocator.free(pattern);
}

/// Copy a NUL-terminated C keyword list into owned slices.
fn copyKeywords(keywords: ?[*]?[*:0]const u8) ![]const []const u8 {
    const list = keywords orelse return &.{};
    var count: usize = 0;
    while (list[count] != null) : (count += 1) {}
    if (count == 0) return &.{};

    const copy = try allocator.alloc([]const u8, count);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |keyword| allocator.free(keyword);
        allocator.free(copy);
    }
    while (made < count) : (made += 1) {
        copy[made] = try allocator.dupe(u8, std.mem.span(list[made].?));
    }
    return copy;
}

// ---------------------------------------------------------------------------
// FIELD lifecycle
// ---------------------------------------------------------------------------

/// C new_field: allocate a field of rows by cols at top/left with nrow
/// off-screen rows and nbuf extra buffers.
export fn new_field(rows: c_int, cols: c_int, top: c_int, left: c_int, nrow: c_int, nbuf: c_int) callconv(.c) ?*FIELD {
    if (rows <= 0 or cols <= 0 or nrow < 0 or nbuf < 0) return null;
    const merged = form.newField(
        allocator,
        @intCast(rows),
        @intCast(cols),
        @intCast(top),
        @intCast(left),
        @intCast(nrow),
        @intCast(nbuf),
    ) catch return null;
    return fieldHandle(merged);
}

/// C dup_field: copy a field's geometry, options and buffers. The merged
/// Field has no type slot here, so the copy starts without a field type.
export fn dup_field(field_handle: ?*FIELD, top: c_int, left: c_int) callconv(.c) ?*FIELD {
    const merged = fieldFrom(field_handle) orelse return null;
    const copy = form.dupField(merged, allocator, @intCast(top), @intCast(left)) catch return null;
    return fieldHandle(copy);
}

/// C free_field: release a disconnected field, its buffers and its type.
export fn free_field(field_handle: ?*FIELD) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.freeField(merged, allocator) catch |err| return codeOf(err);
    if (field_types.fetchRemove(merged)) |entry| freeEntryOwned(entry.value);
    return E_OK;
}

/// C field_info: read the field geometry back; every output pointer is
/// optional, as in C.
export fn field_info(field_handle: ?*const FIELD, rows: ?*c_int, cols: ?*c_int, frow: ?*c_int, fcol: ?*c_int, nrow: ?*c_int, nbuf: ?*c_int) callconv(.c) c_int {
    const merged = fieldConstFrom(field_handle) orelse return E_BAD_ARGUMENT;
    if (rows) |value| value.* = asInt(merged.rows);
    if (cols) |value| value.* = asInt(merged.cols);
    if (frow) |value| value.* = merged.top;
    if (fcol) |value| value.* = merged.left;
    if (nrow) |value| value.* = asInt(merged.nrow);
    if (nbuf) |value| value.* = asInt(merged.nbuf);
    return E_OK;
}

/// C dynamic_field_info: the buffer geometry. maxgrow reports 0 because
/// growable fields are not part of the merged model.
export fn dynamic_field_info(field_handle: ?*const FIELD, drows: ?*c_int, dcols: ?*c_int, maxgrow: ?*c_int) callconv(.c) c_int {
    const merged = fieldConstFrom(field_handle) orelse return E_BAD_ARGUMENT;
    if (drows) |value| value.* = asInt(merged.drows);
    if (dcols) |value| value.* = asInt(merged.dcols);
    if (maxgrow) |value| value.* = 0;
    return E_OK;
}

/// C move_field: reposition a disconnected field.
export fn move_field(field_handle: ?*FIELD, top: c_int, left: c_int) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.moveField(merged, @intCast(top), @intCast(left)) catch |err| return codeOf(err);
    return E_OK;
}

/// C set_field_type: read the C varargs for a built-in type and record the
/// merged validator for the field. Custom fieldtypes are not supported.
export fn set_field_type(field_handle: ?*FIELD, typ: ?*FIELDTYPE, ...) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    const descriptor = typ orelse return E_BAD_ARGUMENT;
    const kind = kindOf(descriptor) orelse return E_BAD_ARGUMENT;

    var ap = @cVaStart();
    defer @cVaEnd(&ap);

    var entry = FieldEntry{ .descriptor = descriptor, .scalar = undefined };
    switch (kind) {
        .alpha => entry.scalar = .{ .alpha = .{ .width = @cVaArg(&ap, c_int) } },
        .alnum => entry.scalar = .{ .alnum = .{ .width = @cVaArg(&ap, c_int) } },
        .integer => entry.scalar = .{ .integer = .{
            .precision = @cVaArg(&ap, c_int),
            .low = @cVaArg(&ap, c_long),
            .high = @cVaArg(&ap, c_long),
        } },
        .numeric => entry.scalar = .{ .numeric = .{
            .precision = @cVaArg(&ap, c_int),
            .low = @cVaArg(&ap, f64),
            .high = @cVaArg(&ap, f64),
        } },
        .ipv4 => entry.scalar = .{ .ipv4 = .{} },
        .enum_type => {
            const keywords = @cVaArg(&ap, ?[*]?[*:0]const u8);
            const case_sensitive = @cVaArg(&ap, c_int);
            _ = @cVaArg(&ap, c_int); // unique only disambiguates partial matches
            const choices = copyKeywords(keywords) catch return E_SYSTEM_ERROR;
            entry.choices = choices;
            entry.scalar = .{ .@"enum" = .{
                .choices = choices,
                .case_sensitive = case_sensitive != 0,
            } };
        },
        .regexp => {
            const pattern = @cVaArg(&ap, ?[*:0]const u8);
            const text = if (pattern) |p| std.mem.span(p) else "";
            _ = zcurses.form_types.regexp.Regexp.init(text) catch return E_BAD_ARGUMENT;
            const copy = allocator.dupe(u8, text) catch return E_SYSTEM_ERROR;
            entry.pattern = copy;
            entry.scalar = .{ .regexp = .{ .pattern = copy } };
        },
    }

    const gop = field_types.getOrPut(allocator, merged) catch {
        freeEntryOwned(entry);
        return E_SYSTEM_ERROR;
    };
    if (gop.found_existing) freeEntryOwned(gop.value_ptr.*);
    gop.value_ptr.* = entry;
    return E_OK;
}

/// C set_field_buffer: copy a C string into one of the field's buffers.
export fn set_field_buffer(field_handle: ?*FIELD, buffer: c_int, value: ?[*:0]const u8) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    if (buffer < 0) return E_BAD_ARGUMENT;
    const text = value orelse return E_BAD_ARGUMENT;
    form.setFieldBuffer(merged, @intCast(buffer), std.mem.span(text)) catch |err| return codeOf(err);
    return E_OK;
}

/// C set_field_opts: replace the field options.
export fn set_field_opts(field_handle: ?*FIELD, opts: c_int) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    merged.opts = @bitCast(opts);
    return E_OK;
}

/// C field_opts_on: turn option bits on.
export fn field_opts_on(field_handle: ?*FIELD, opts: c_int) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    merged.opts |= @as(u32, @bitCast(opts));
    return E_OK;
}

/// C field_opts_off: turn option bits off.
export fn field_opts_off(field_handle: ?*FIELD, opts: c_int) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    merged.opts &= ~@as(u32, @bitCast(opts));
    return E_OK;
}

/// C field_opts: the field options, 0 for a NULL field.
export fn field_opts(field_handle: ?*const FIELD) callconv(.c) c_int {
    const merged = fieldConstFrom(field_handle) orelse return 0;
    return @bitCast(merged.opts);
}

/// C field_buffer: one buffer as a NUL-terminated C string, or NULL.
export fn field_buffer(field_handle: ?*const FIELD, buffer: c_int) callconv(.c) ?[*]u8 {
    const merged = fieldConstFrom(field_handle) orelse return null;
    if (buffer < 0) return null;
    const text = form.getFieldBuffer(merged, @intCast(buffer)) orelse return null;
    return @ptrCast(@constCast(text.ptr));
}

/// C field_type: the field type recorded by set_field_type, or NULL.
export fn field_type(field_handle: ?*const FIELD) callconv(.c) ?*FIELDTYPE {
    const merged = fieldConstFrom(field_handle) orelse return null;
    const entry = field_types.get(@constCast(merged)) orelse return null;
    return entry.descriptor;
}

// ---------------------------------------------------------------------------
// FORM lifecycle
// ---------------------------------------------------------------------------

/// C new_form: connect a NULL-terminated field array to a new form.
export fn new_form(field_handles: ?[*]?*FIELD) callconv(.c) ?*FORM {
    const handles = field_handles orelse return null;
    var count: usize = 0;
    while (handles[count] != null) : (count += 1) {}
    if (count == 0) return null;

    const list = allocator.alloc(*form.Field, count) catch return null;
    for (handles[0..count], 0..) |handle, index| {
        list[index] = fieldFrom(handle) orelse {
            allocator.free(list);
            return null;
        };
    }
    const merged = form.newForm(allocator, list) catch {
        allocator.free(list);
        return null;
    };
    return formHandle(merged);
}

/// C new_form_sp: the form library is process-wide here, so the screen is
/// accepted for the prototype and unused.
export fn new_form_sp(sp: ?*SCREEN, field_handles: ?[*]?*FIELD) callconv(.c) ?*FORM {
    _ = sp;
    return new_form(field_handles);
}

/// C free_form: disconnect the fields and release the form.
export fn free_form(form_handle: ?*FORM) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    const driver = wide_drivers.get(merged);
    form.freeForm(merged, allocator) catch |err| return codeOf(err);
    if (driver) |state| {
        _ = wide_drivers.remove(merged);
        allocator.destroy(state);
    }
    return E_OK;
}

/// C field_count: the number of fields connected to the form, -1 without one.
export fn field_count(form_handle: ?*const FORM) callconv(.c) c_int {
    const merged = formConstFrom(form_handle) orelse return -1;
    return asInt(merged.fieldCount());
}

/// C current_field: the form's current field.
export fn current_field(form_handle: ?*const FORM) callconv(.c) ?*FIELD {
    const merged = formConstFrom(form_handle) orelse return null;
    const current = merged.current orelse return null;
    return fieldHandle(current);
}

/// C set_current_field: make a field of the form current.
export fn set_current_field(form_handle: ?*FORM, field_handle: ?*FIELD) callconv(.c) c_int {
    const merged_form = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    const merged_field = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    merged_form.setCurrentField(merged_field) catch |err| return codeOf(err);
    return E_OK;
}

/// C unfocus_current_field: leave the form with no current field.
export fn unfocus_current_field(form_handle: ?*FORM) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    if (merged.current == null) return E_REQUEST_DENIED;
    merged.current = null;
    return E_OK;
}

/// C field_index: the field's position in its form's array, -1 when the
/// field is unconnected (C's documented invalid value).
export fn field_index(field_handle: ?*const FIELD) callconv(.c) c_int {
    const merged = fieldConstFrom(field_handle) orelse return -1;
    if (merged.form == null) return -1;
    return std.math.cast(c_int, merged.index) orelse -1;
}

/// C form_win: the form window, NULL until set or defaulted by post_form.
export fn form_win(form_handle: ?*const FORM) callconv(.c) ?*WINDOW {
    const merged = formConstFrom(form_handle) orelse return null;
    const win = merged.win orelse return null;
    return windowHandle(win);
}

/// C form_sub: the form subwindow.
export fn form_sub(form_handle: ?*const FORM) callconv(.c) ?*WINDOW {
    const merged = formConstFrom(form_handle) orelse return null;
    const sub = merged.sub orelse return null;
    return windowHandle(sub);
}

/// C set_form_win: set the form window, or clear it with NULL.
export fn set_form_win(form_handle: ?*FORM, win_handle: ?*WINDOW) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    form.setFormWin(merged, windowFrom(win_handle)) catch |err| return codeOf(err);
    return E_OK;
}

/// C set_form_sub: set the form subwindow, or clear it with NULL.
export fn set_form_sub(form_handle: ?*FORM, sub_handle: ?*WINDOW) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    form.setFormSub(merged, windowFrom(sub_handle)) catch |err| return codeOf(err);
    return E_OK;
}

/// C scale_form: the minimum window size for the form.
export fn scale_form(form_handle: ?*const FORM, rows: ?*c_int, cols: ?*c_int) callconv(.c) c_int {
    const merged = formConstFrom(form_handle) orelse return E_BAD_ARGUMENT;
    if (rows == null or cols == null) return E_BAD_ARGUMENT;
    rows.?.* = asInt(merged.rows);
    cols.?.* = asInt(merged.cols);
    return E_OK;
}

/// C post_form: display the form in its window, defaulting to stdscr.
export fn post_form(form_handle: ?*FORM) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    if (merged.isPosted()) return E_POSTED;
    if (merged.win == null and merged.sub == null) {
        merged.win = defaultWindow() orelse return E_BAD_STATE;
    }
    form.postForm(merged) catch |err| return codeOf(err);
    return E_OK;
}

/// C unpost_form: erase the form window and clear the posted state.
export fn unpost_form(form_handle: ?*FORM) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    form.unpostForm(merged) catch |err| return codeOf(err);
    return E_OK;
}

/// C pos_form_cursor: put the window cursor at the form's cursor.
export fn pos_form_cursor(form_handle: ?*FORM) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    if (!merged.isPosted()) return E_NOT_POSTED;
    const win = merged.targetWindow() orelse return E_NOT_POSTED;
    ops.wmove(win, merged.currow, merged.curcol) catch return E_REQUEST_DENIED;
    return E_OK;
}

// ---------------------------------------------------------------------------
// Drivers
// ---------------------------------------------------------------------------

/// Validators parallel to the form's field array for the narrow driver.
fn narrowValidators(target: *form.Form) ![]?fields.Scalar {
    const list = try allocator.alloc(?fields.Scalar, target.fields.len);
    for (list) |*slot| slot.* = null;
    for (target.fields, 0..) |field, index| {
        if (field_types.get(field)) |entry| list[index] = entry.scalar;
    }
    return list;
}

/// Validators keyed by field for the wide driver.
fn wideValidators(target: *form.Form) ![]wide.Validator {
    var count: usize = 0;
    for (target.fields) |field| {
        if (field_types.contains(field)) count += 1;
    }
    const list = try allocator.alloc(wide.Validator, count);
    var index: usize = 0;
    for (target.fields) |field| {
        if (field_types.get(field)) |entry| {
            list[index] = .{ .field = field, .scalar = entry.scalar };
            index += 1;
        }
    }
    return list;
}

/// Persistent wide-driver state per FORM: form_driver_w keeps the cursor,
/// insert/overlay mode and modified flag across calls, while the merged
/// Driver owns them itself.
var wide_drivers: std.AutoHashMapUnmanaged(*form.Form, *wide.Driver) = .{};

fn wideDriverFor(target: *form.Form) !*wide.Driver {
    if (wide_drivers.get(target)) |state| return state;
    const state = try allocator.create(wide.Driver);
    errdefer allocator.destroy(state);
    state.* = wide.Driver.init(target);
    try wide_drivers.put(allocator, target, state);
    return state;
}

/// C form_driver: dispatch one narrow request or data byte.
export fn form_driver(form_handle: ?*FORM, c: c_int) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    const validators = narrowValidators(merged) catch return E_SYSTEM_ERROR;
    defer allocator.free(validators);
    narrow.formDriver(merged, @intCast(c), validators) catch |err| return codeOf(err);
    return E_OK;
}

/// C form_driver_w: dispatch one wide request or character. The merged
/// Driver's cursor is synchronized with the current field's cursor around
/// each call so the narrow and wide entry points share one position.
export fn form_driver_w(form_handle: ?*FORM, c: c_int, wch: c_int) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    const state = wideDriverFor(merged) catch return E_SYSTEM_ERROR;

    if (merged.current) |current| state.cursor = current.cursor;

    const validators = wideValidators(merged) catch return E_SYSTEM_ERROR;
    defer allocator.free(validators);
    state.validators = validators;
    defer state.validators = &.{};

    const event: wide.Event = if (c == @as(c_int, tries.KEY_CODE_YES))
        .{ .request = @intCast(wch) }
    else
        .{ .wide = wch };

    const result = state.handle(event);
    if (merged.current) |current| current.cursor = state.cursor;
    result catch |err| return codeOf(err);
    return E_OK;
}

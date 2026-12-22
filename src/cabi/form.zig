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
//! the marker back. Custom fieldtypes from new_fieldtype and link_fieldtype
//! are shim-owned descriptors validated through the merged generic user type,
//! and field_arg returns the argument their makearg callback made. The
//! per-field table is process-wide, as the C library's globals are.
//!
//! Field attributes, justification, pad, status, user pointer, page breaks and
//! form options, hooks, user pointer and pages are stored in the merged FIELD
//! and FORM. Drawing does not apply attributes yet and the posting path does
//! not invoke hooks.
//!
//! form_fields returns the field array the application passed to new_form or
//! set_form_fields, exactly as C returns its own field pointer; the shim keeps
//! one pointer per form beside the merged slice. A NULL array disconnects every
//! field.
//!
//! form_driver delegates to the narrow merged driver and form_driver_w to the
//! wide one, keeping its cursor, mode and modified flag in a per-FORM Driver
//! across calls (C keeps them in FORM and its driver globals). Request codes
//! are the same form.h values in both, so they pass through unchanged.
//!
//! The internal _nc_* helpers the system libformw exports are not part of its
//! public API and stay unexported; the PR body carries the rationale.

const std = @import("std");
const zcurses = @import("zcurses");

const form = zcurses.form;
const fields = zcurses.form_fields;
const types_enum = zcurses.form_types.enum_type;
const narrow = zcurses.form_driver.narrow;
const wide = zcurses.form_driver.wide;
const tries = zcurses.input.tries;
const attr = zcurses.core.attr;
const ops = zcurses.base.ops;
const window = zcurses.core.window;

/// C FIELD, FORM, FIELDTYPE, WINDOW and SCREEN are opaque here; only pointers
/// cross the boundary.
const FIELD = opaque {};
const FORM = opaque {};
const FIELDTYPE = opaque {};
const WINDOW = opaque {};
const SCREEN = opaque {};

/// C Form_Hook: void (*)(FORM *).
const Form_Hook = ?*const fn (?*FORM) callconv(.c) void;

/// C callbacks of a FIELDTYPE (form.h).
const FieldCheck = *const fn (?*FIELD, ?*const anyopaque) callconv(.c) bool;
const CharCheck = *const fn (c_int, ?*const anyopaque) callconv(.c) bool;
/// C make_arg receives the va_list pointer of the set_field_type call.
const MakeArg = *const fn (*anyopaque) callconv(.c) ?*anyopaque;
const CopyArg = *const fn (?*const anyopaque) callconv(.c) ?*anyopaque;
const FreeArg = *const fn (?*anyopaque) callconv(.c) void;
const ChoiceCheck = *const fn (?*FIELD, ?*const anyopaque) callconv(.c) bool;

/// C hook pointer as the merged hook type; both take the same FORM address.
fn hookFrom(func: Form_Hook) ?form.FormHook {
    const hook = func orelse return null;
    return @ptrCast(hook);
}

/// Merged hook as the C Form_Hook pointer.
fn hookTo(hook: ?form.FormHook) Form_Hook {
    const func = hook orelse return null;
    return @ptrCast(func);
}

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
const E_NO_MATCH: c_int = -9;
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

/// The NULL-terminated field array the application passed to new_form or
/// set_form_fields, which form_fields returns as C does. The merged Form keeps
/// a Zig slice, so the shim remembers the C view per form; the array stays
/// owned by the application.
var field_arrays: std.AutoHashMapUnmanaged(*form.Form, ?[*]?*FIELD) = .{};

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

// ---------------------------------------------------------------------------
// Custom field types
// ---------------------------------------------------------------------------

/// One custom C FIELDTYPE created by new_fieldtype or link_fieldtype. The
/// exported TYPE_* markers are not FieldTypes; kindOf tells them apart.
const FieldType = struct {
    /// C ref: references from fields and from linked types.
    ref: usize = 0,
    /// C left/right when the type is a logical OR of two types.
    linked: ?struct { left: *FIELDTYPE, right: *FIELDTYPE } = null,
    field_check: ?FieldCheck = null,
    char_check: ?CharCheck = null,
    makearg: ?MakeArg = null,
    copyarg: ?CopyArg = null,
    freearg: ?FreeArg = null,
    next_choice: ?ChoiceCheck = null,
    prev_choice: ?ChoiceCheck = null,
};

fn customFrom(descriptor: *FIELDTYPE) *FieldType {
    return @ptrCast(@alignCast(descriptor));
}

/// C TypeArgument for a linked type: the arguments of its two operands.
const ArgNode = struct {
    left: ?*anyopaque,
    right: ?*anyopaque,
};

/// Validator context for a simple custom type: the C callbacks and the
/// argument made for this field.
const CustomContext = struct {
    field: *FIELD,
    arg: ?*anyopaque,
    field_check: ?FieldCheck,
    char_check: ?CharCheck,
};

fn customCheck(context: *CustomContext, buffer: []const u8) bool {
    _ = buffer;
    const check = context.field_check orelse return true;
    return check(context.field, context.arg);
}

fn customCharCheck(context: *CustomContext, ch: u8) bool {
    const check = context.char_check orelse return !std.ascii.isControl(ch);
    return check(ch, context.arg);
}

/// Validator context for a linked type: C validates the field as left OR
/// right, recursively.
const LinkedContext = struct {
    left: fields.Scalar,
    right: fields.Scalar,
};

fn linkedValidate(context: *anyopaque, buffer: []const u8) bool {
    const linked: *LinkedContext = @ptrCast(@alignCast(context));
    return linked.left.validate(buffer) == .accept or linked.right.validate(buffer) == .accept;
}

/// Release a type argument tree: the C freearg of each simple type, and the
/// nodes of linked ones.
fn freeArg(descriptor: *FIELDTYPE, arg: ?*anyopaque) void {
    if (kindOf(descriptor) != null) return;
    const typ = customFrom(descriptor);
    if (typ.linked) |operands| {
        const node: *ArgNode = @ptrCast(@alignCast(arg orelse return));
        freeArg(operands.left, node.left);
        freeArg(operands.right, node.right);
        allocator.destroy(node);
    } else if (typ.freearg) |release| {
        release(arg);
    }
}

/// Add one reference to a custom type; the built-in markers have no count.
fn incrementRef(descriptor: *FIELDTYPE) void {
    if (kindOf(descriptor) != null) return;
    customFrom(descriptor).ref += 1;
}

/// Drop one reference to a custom type.
fn decrementRef(descriptor: *FIELDTYPE) void {
    if (kindOf(descriptor) != null) return;
    const typ = customFrom(descriptor);
    if (typ.ref > 0) typ.ref -= 1;
}

/// One type argument built from the C varargs, with its validator.
const BuiltType = struct {
    scalar: fields.Scalar,
    arg: ?*anyopaque,
};

fn vaList(ap: *anyopaque) *std.builtin.VaList {
    return @ptrCast(@alignCast(ap));
}

/// Read one C vararg of type T from `ap`. On x86_64 System V the va_list
/// register-save layout is only defined for C-ABI frames, and Zig rejects
/// @cVaArg inside functions using the auto calling convention, so the read
/// happens in a nested C-convention function; the value and the caller's
/// va_list position are the same as a direct read.
fn vaArg(comptime T: type, ap: *anyopaque) T {
    return struct {
        fn read(list: *anyopaque) callconv(.c) T {
            return @cVaArg(vaList(list), T);
        }
    }.read(ap);
}

/// Copy a NUL-terminated C keyword list into an arena.
fn arenaKeywords(arena: std.mem.Allocator, keywords: ?[*]?[*:0]const u8) ![]const []const u8 {
    const list = keywords orelse return &.{};
    var count: usize = 0;
    while (list[count] != null) : (count += 1) {}
    if (count == 0) return &.{};

    const copy = try arena.alloc([]const u8, count);
    for (copy, 0..) |*keyword, index| {
        keyword.* = try arena.dupe(u8, std.mem.span(list[index].?));
    }
    return copy;
}

/// Read the C varargs of a built-in type into its merged descriptor. The
/// argument copies go to `arena` so a linked type can hold several.
fn builtinScalar(kind: TypeKind, ap: *anyopaque, arena: std.mem.Allocator) !fields.Scalar {
    return switch (kind) {
        .alpha => .{ .alpha = .{ .width = vaArg(c_int, ap) } },
        .alnum => .{ .alnum = .{ .width = vaArg(c_int, ap) } },
        .integer => .{ .integer = .{
            .precision = vaArg(c_int, ap),
            .low = vaArg(c_long, ap),
            .high = vaArg(c_long, ap),
        } },
        .numeric => .{ .numeric = .{
            .precision = vaArg(c_int, ap),
            .low = vaArg(f64, ap),
            .high = vaArg(f64, ap),
        } },
        .ipv4 => .{ .ipv4 = .{} },
        .enum_type => blk: {
            const keywords = vaArg(?[*]?[*:0]const u8, ap);
            const case_sensitive = vaArg(c_int, ap);
            _ = vaArg(c_int, ap); // unique only disambiguates partial matches
            const choices = try arenaKeywords(arena, keywords);
            break :blk .{ .@"enum" = .{
                .choices = choices,
                .case_sensitive = case_sensitive != 0,
            } };
        },
        .regexp => blk: {
            const pattern = vaArg(?[*:0]const u8, ap);
            const text = if (pattern) |p| std.mem.span(p) else "";
            _ = zcurses.form_types.regexp.Regexp.init(text) catch return error.BadArgument;
            const copy = try arena.dupe(u8, text);
            break :blk .{ .regexp = .{ .pattern = copy } };
        },
    };
}

/// Build the validator and argument for one type tree, reading its varargs in
/// C order (left operand first for a linked type).
fn buildType(field: *FIELD, descriptor: *FIELDTYPE, ap: *anyopaque, arena: std.mem.Allocator) !BuiltType {
    if (kindOf(descriptor)) |kind| {
        return .{ .scalar = try builtinScalar(kind, ap, arena), .arg = null };
    }

    const typ = customFrom(descriptor);
    if (typ.linked) |operands| {
        const left = try buildType(field, operands.left, ap, arena);
        errdefer freeArg(operands.left, left.arg);
        const right = try buildType(field, operands.right, ap, arena);
        errdefer freeArg(operands.right, right.arg);

        const node = try allocator.create(ArgNode);
        errdefer allocator.destroy(node);
        node.* = .{ .left = left.arg, .right = right.arg };

        const context = try arena.create(LinkedContext);
        context.* = .{ .left = left.scalar, .right = right.scalar };
        return .{
            .scalar = .{ .user = .{ .context = context, .validateFn = linkedValidate } },
            .arg = node,
        };
    }

    const arg: ?*anyopaque = if (typ.makearg) |make| (make(ap) orelse return error.OutOfMemory) else null;
    errdefer if (typ.freearg) |release| release(arg);

    const context = try arena.create(CustomContext);
    context.* = .{
        .field = field,
        .arg = arg,
        .field_check = typ.field_check,
        .char_check = typ.char_check,
    };
    const user = try types_enum.user(CustomContext, context, .{
        .validate = customCheck,
        .charCheck = customCharCheck,
    });
    return .{ .scalar = .{ .user = user }, .arg = arg };
}

/// The C field type recorded for one FIELD, with the argument copies it owns.
const FieldEntry = struct {
    descriptor: *FIELDTYPE,
    scalar: fields.Scalar,
    /// C arg: the argument tree made for the type, returned by field_arg.
    arg: ?*anyopaque = null,
    /// C kwds for TYPE_ENUM, copied out of set_field_type's varargs.
    choices: []const []const u8 = &.{},
    /// C pattern for TYPE_REGEXP, copied out of set_field_type's varargs.
    pattern: ?[]const u8 = null,
    /// Arena for the validators of a custom type tree; null for built-ins.
    arena: ?std.heap.ArenaAllocator = null,
};

var field_types: std.AutoHashMapUnmanaged(*form.Field, FieldEntry) = .{};

fn freeEntryOwned(entry: FieldEntry) void {
    if (entry.arena) |arena_value| {
        var arena = arena_value;
        arena.deinit();
    } else {
        for (entry.choices) |choice| allocator.free(choice);
        if (entry.choices.len > 0) allocator.free(entry.choices);
        if (entry.pattern) |pattern| allocator.free(pattern);
    }
    if (kindOf(entry.descriptor) == null) {
        freeArg(entry.descriptor, entry.arg);
        decrementRef(entry.descriptor);
    }
}

/// Build an entry for a custom type, owning the validators in one arena.
fn customEntry(field: *form.Field, descriptor: *FIELDTYPE, ap: *anyopaque) !FieldEntry {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const built = try buildType(fieldHandle(field), descriptor, ap, arena.allocator());
    incrementRef(descriptor);
    return .{
        .descriptor = descriptor,
        .scalar = built.scalar,
        .arg = built.arg,
        .arena = arena,
    };
}

/// C new_fieldtype: a custom type over the application's check callbacks. At
/// least one is required.
export fn new_fieldtype(field_check: ?FieldCheck, char_check: ?CharCheck) callconv(.c) ?*FIELDTYPE {
    if (field_check == null and char_check == null) return null;
    const typ = allocator.create(FieldType) catch return null;
    typ.* = .{ .field_check = field_check, .char_check = char_check };
    return @ptrCast(typ);
}

/// C link_fieldtype: a type that validates as left OR right.
export fn link_fieldtype(left: ?*FIELDTYPE, right: ?*FIELDTYPE) callconv(.c) ?*FIELDTYPE {
    const first = left orelse return null;
    const second = right orelse return null;
    const typ = allocator.create(FieldType) catch return null;
    typ.* = .{ .linked = .{ .left = first, .right = second } };
    incrementRef(first);
    incrementRef(second);
    return @ptrCast(typ);
}

/// C free_fieldtype: release a custom type that nothing references.
export fn free_fieldtype(typ: ?*FIELDTYPE) callconv(.c) c_int {
    const descriptor = typ orelse return E_BAD_ARGUMENT;
    // The TYPE_* markers are resident types, never freed.
    if (kindOf(descriptor) != null) return E_CONNECTED;
    const custom = customFrom(descriptor);
    if (custom.ref != 0) return E_CONNECTED;
    if (custom.linked) |operands| {
        decrementRef(operands.left);
        decrementRef(operands.right);
    }
    allocator.destroy(custom);
    return E_OK;
}

/// C set_fieldtype_arg: attach the argument constructors; make_arg is
/// required, copy_arg and free_arg may be NULL.
export fn set_fieldtype_arg(typ: ?*FIELDTYPE, make_arg: ?MakeArg, copy_arg: ?CopyArg, free_arg: ?FreeArg) callconv(.c) c_int {
    const descriptor = typ orelse return E_BAD_ARGUMENT;
    if (kindOf(descriptor) != null) return E_BAD_ARGUMENT;
    const make = make_arg orelse return E_BAD_ARGUMENT;
    const custom = customFrom(descriptor);
    custom.makearg = make;
    custom.copyarg = copy_arg;
    custom.freearg = free_arg;
    return E_OK;
}

/// C set_fieldtype_choice: attach the next and previous choice callbacks;
/// both are required.
export fn set_fieldtype_choice(typ: ?*FIELDTYPE, next_choice: ?ChoiceCheck, prev_choice: ?ChoiceCheck) callconv(.c) c_int {
    const descriptor = typ orelse return E_BAD_ARGUMENT;
    if (kindOf(descriptor) != null) return E_BAD_ARGUMENT;
    const next = next_choice orelse return E_BAD_ARGUMENT;
    const previous = prev_choice orelse return E_BAD_ARGUMENT;
    const custom = customFrom(descriptor);
    custom.next_choice = next;
    custom.prev_choice = previous;
    return E_OK;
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

/// C dup_field: copy a field's geometry, attributes, options and buffers. The
/// field type table is keyed by field, so the copy starts without a type.
export fn dup_field(field_handle: ?*FIELD, top: c_int, left: c_int) callconv(.c) ?*FIELD {
    const merged = fieldFrom(field_handle) orelse return null;
    const copy = form.dupField(merged, allocator, @intCast(top), @intCast(left)) catch return null;
    return fieldHandle(copy);
}

/// C link_field: a field sharing the original's buffers; the copy starts
/// without a field type in the shim's table.
export fn link_field(field_handle: ?*FIELD, top: c_int, left: c_int) callconv(.c) ?*FIELD {
    const merged = fieldFrom(field_handle) orelse return null;
    const copy = form.linkField(merged, allocator, @intCast(top), @intCast(left)) catch return null;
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

/// C dynamic_field_info: the buffer geometry and growth limit.
export fn dynamic_field_info(field_handle: ?*const FIELD, drows: ?*c_int, dcols: ?*c_int, maxgrow: ?*c_int) callconv(.c) c_int {
    const merged = fieldConstFrom(field_handle) orelse return E_BAD_ARGUMENT;
    if (drows) |value| value.* = asInt(merged.drows);
    if (dcols) |value| value.* = asInt(merged.dcols);
    if (maxgrow) |value| value.* = merged.maxgrow;
    return E_OK;
}

/// C move_field: reposition a disconnected field.
export fn move_field(field_handle: ?*FIELD, top: c_int, left: c_int) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.moveField(merged, @intCast(top), @intCast(left)) catch |err| return codeOf(err);
    return E_OK;
}

/// C set_field_type: read the C varargs for a built-in or custom type and
/// record the merged validator and argument for the field.
export fn set_field_type(field_handle: ?*FIELD, typ: ?*FIELDTYPE, ...) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    const descriptor = typ orelse return E_BAD_ARGUMENT;

    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const ap_ptr: *anyopaque = @ptrCast(&ap);

    var entry: FieldEntry = undefined;
    if (kindOf(descriptor)) |kind| {
        const scalar = builtinScalar(kind, ap_ptr, allocator) catch |err| return codeOf(err);
        entry = .{
            .descriptor = descriptor,
            .scalar = scalar,
            .choices = switch (scalar) {
                .@"enum" => |value| value.choices,
                else => &.{},
            },
            .pattern = switch (scalar) {
                .regexp => |value| value.pattern,
                else => null,
            },
        };
    } else {
        entry = customEntry(merged, descriptor, ap_ptr) catch |err| return codeOf(err);
    }

    const gop = field_types.getOrPut(allocator, merged) catch {
        freeEntryOwned(entry);
        return E_SYSTEM_ERROR;
    };
    if (gop.found_existing) freeEntryOwned(gop.value_ptr.*);
    gop.value_ptr.* = entry;
    merged.arg = entry.arg;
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

/// C field_arg: the argument made for the field type, NULL when none.
export fn field_arg(field_handle: ?*const FIELD) callconv(.c) ?*anyopaque {
    const merged = fieldConstFrom(field_handle) orelse return null;
    return merged.arg;
}

// ---------------------------------------------------------------------------
// Field attributes, status and user data
// ---------------------------------------------------------------------------

/// C field_fore: the foreground attribute, A_NORMAL for a NULL field.
export fn field_fore(field_handle: ?*const FIELD) callconv(.c) attr.chtype {
    const merged = fieldConstFrom(field_handle) orelse return attr.A_NORMAL;
    return form.fieldFore(merged);
}

/// C set_field_fore: only attribute bits are accepted.
export fn set_field_fore(field_handle: ?*FIELD, value: attr.chtype) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.setFieldFore(merged, value) catch |err| return codeOf(err);
    return E_OK;
}

/// C field_back: the background attribute, A_NORMAL for a NULL field.
export fn field_back(field_handle: ?*const FIELD) callconv(.c) attr.chtype {
    const merged = fieldConstFrom(field_handle) orelse return attr.A_NORMAL;
    return form.fieldBack(merged);
}

/// C set_field_back: only attribute bits are accepted.
export fn set_field_back(field_handle: ?*FIELD, value: attr.chtype) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.setFieldBack(merged, value) catch |err| return codeOf(err);
    return E_OK;
}

/// C field_just: the justification, 0 for a NULL field.
export fn field_just(field_handle: ?*const FIELD) callconv(.c) c_int {
    const merged = fieldConstFrom(field_handle) orelse return 0;
    return form.fieldJust(merged);
}

/// C set_field_just: NO_JUSTIFICATION or JUSTIFY_LEFT/CENTER/RIGHT.
export fn set_field_just(field_handle: ?*FIELD, just: c_int) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    const value = std.math.cast(i16, just) orelse return E_BAD_ARGUMENT;
    form.setFieldJust(merged, value) catch |err| return codeOf(err);
    return E_OK;
}

/// C field_pad: the pad character, ' ' for a NULL field.
export fn field_pad(field_handle: ?*const FIELD) callconv(.c) c_int {
    const merged = fieldConstFrom(field_handle) orelse return ' ';
    return form.fieldPad(merged);
}

/// C set_field_pad: the int argument is truncated to a byte, which must be
/// printable.
export fn set_field_pad(field_handle: ?*FIELD, ch: c_int) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    const byte: u8 = @truncate(@as(u32, @bitCast(ch)));
    form.setFieldPad(merged, byte) catch |err| return codeOf(err);
    return E_OK;
}

/// C field_status: whether buffer 0 changed, FALSE for a NULL field.
export fn field_status(field_handle: ?*const FIELD) callconv(.c) bool {
    const merged = fieldConstFrom(field_handle) orelse return false;
    return form.fieldStatus(merged);
}

/// C set_field_status.
export fn set_field_status(field_handle: ?*FIELD, status: bool) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.setFieldStatus(merged, status);
    return E_OK;
}

/// C field_userptr: the application pointer, NULL for a NULL field.
export fn field_userptr(field_handle: ?*const FIELD) callconv(.c) ?*anyopaque {
    const merged = fieldConstFrom(field_handle) orelse return null;
    return form.fieldUserptr(merged);
}

/// C set_field_userptr.
export fn set_field_userptr(field_handle: ?*FIELD, ptr: ?*anyopaque) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.setFieldUserptr(merged, ptr);
    return E_OK;
}

/// C new_page: whether the field starts a new page, FALSE for a NULL field.
export fn new_page(field_handle: ?*const FIELD) callconv(.c) bool {
    const merged = fieldConstFrom(field_handle) orelse return false;
    return form.newPage(merged);
}

/// C set_new_page: rejected while the field is connected.
export fn set_new_page(field_handle: ?*FIELD, flag: bool) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.setNewPage(merged, flag) catch |err| return codeOf(err);
    return E_OK;
}

/// C set_max_field: the maximum growth of a dynamic field.
export fn set_max_field(field_handle: ?*FIELD, maxgrow: c_int) callconv(.c) c_int {
    const merged = fieldFrom(field_handle) orelse return E_BAD_ARGUMENT;
    form.setMaxField(merged, maxgrow) catch |err| return codeOf(err);
    return E_OK;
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
    field_arrays.put(allocator, merged, field_handles) catch {
        form.freeForm(merged, allocator) catch {};
        return null;
    };
    return formHandle(merged);
}

/// C form_fields: the application's field array, NULL for a NULL form or after
/// a NULL set_form_fields.
export fn form_fields(form_handle: ?*const FORM) callconv(.c) ?[*]?*FIELD {
    const merged = formConstFrom(form_handle) orelse return null;
    return field_arrays.get(@constCast(merged)) orelse null;
}

/// C set_form_fields: replace the connected field array; NULL disconnects
/// every field. The array stays owned by the application.
export fn set_form_fields(form_handle: ?*FORM, field_handles: ?[*]?*FIELD) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    if (merged.isPosted()) return E_POSTED;

    var handles: []const ?*FIELD = &.{};
    if (field_handles) |array| {
        var count: usize = 0;
        while (array[count] != null) : (count += 1) {}
        handles = array[0..count];
    }

    const list = allocator.alloc(*form.Field, handles.len) catch return E_SYSTEM_ERROR;
    for (handles, 0..) |handle, index| {
        list[index] = fieldFrom(handle) orelse {
            allocator.free(list);
            return E_BAD_ARGUMENT;
        };
    }

    form.setFields(merged, allocator, list) catch |err| {
        allocator.free(list);
        return codeOf(err);
    };
    if (field_arrays.getPtr(merged)) |slot| {
        slot.* = field_handles;
    } else {
        field_arrays.put(allocator, merged, field_handles) catch {};
    }
    return E_OK;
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
    _ = field_arrays.remove(merged);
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
// Form pages, options, hooks and user data
// ---------------------------------------------------------------------------

/// C form_page: the current page, -1 for a NULL form.
export fn form_page(form_handle: ?*const FORM) callconv(.c) c_int {
    const merged = formConstFrom(form_handle) orelse return -1;
    return merged.formPage();
}

/// C set_form_page: switch the current page.
export fn set_form_page(form_handle: ?*FORM, page: c_int) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.setFormPage(page) catch |err| return codeOf(err);
    return E_OK;
}

/// C form_opts: the form options, the C default for a NULL form.
export fn form_opts(form_handle: ?*const FORM) callconv(.c) c_int {
    const merged = formConstFrom(form_handle) orelse return @intCast(form.ALL_FORM_OPTS);
    return @intCast(merged.formOpts());
}

/// C set_form_opts: replace the options; unknown bits are masked out as C does.
export fn set_form_opts(form_handle: ?*FORM, opts: c_int) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.setFormOpts(@bitCast(opts));
    return E_OK;
}

/// C form_opts_on: turn option bits on.
export fn form_opts_on(form_handle: ?*FORM, opts: c_int) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.formOptsOn(@bitCast(opts));
    return E_OK;
}

/// C form_opts_off: turn option bits off.
export fn form_opts_off(form_handle: ?*FORM, opts: c_int) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.formOptsOff(@bitCast(opts));
    return E_OK;
}

/// C form_init: the posting/page hook.
export fn form_init(form_handle: ?*const FORM) callconv(.c) Form_Hook {
    const merged = formConstFrom(form_handle) orelse return null;
    return hookTo(merged.formInit());
}

/// C set_form_init.
export fn set_form_init(form_handle: ?*FORM, func: Form_Hook) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.setFormInit(hookFrom(func));
    return E_OK;
}

/// C form_term: the unposting/page hook.
export fn form_term(form_handle: ?*const FORM) callconv(.c) Form_Hook {
    const merged = formConstFrom(form_handle) orelse return null;
    return hookTo(merged.formTerm());
}

/// C set_form_term.
export fn set_form_term(form_handle: ?*FORM, func: Form_Hook) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.setFormTerm(hookFrom(func));
    return E_OK;
}

/// C field_init: the posting/field-change hook.
export fn field_init(form_handle: ?*const FORM) callconv(.c) Form_Hook {
    const merged = formConstFrom(form_handle) orelse return null;
    return hookTo(merged.fieldInit());
}

/// C set_field_init.
export fn set_field_init(form_handle: ?*FORM, func: Form_Hook) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.setFieldInit(hookFrom(func));
    return E_OK;
}

/// C field_term: the unposting/field-change hook.
export fn field_term(form_handle: ?*const FORM) callconv(.c) Form_Hook {
    const merged = formConstFrom(form_handle) orelse return null;
    return hookTo(merged.fieldTerm());
}

/// C set_field_term.
export fn set_field_term(form_handle: ?*FORM, func: Form_Hook) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.setFieldTerm(hookFrom(func));
    return E_OK;
}

/// C form_userptr: the application pointer, NULL for a NULL form.
export fn form_userptr(form_handle: ?*const FORM) callconv(.c) ?*anyopaque {
    const merged = formConstFrom(form_handle) orelse return null;
    return merged.formUserptr();
}

/// C set_form_userptr.
export fn set_form_userptr(form_handle: ?*FORM, ptr: ?*anyopaque) callconv(.c) c_int {
    const merged = formFrom(form_handle) orelse return E_BAD_ARGUMENT;
    merged.setFormUserptr(ptr);
    return E_OK;
}

/// C data_ahead: whether the current field has non-padding data off-screen.
export fn data_ahead(form_handle: ?*const FORM) callconv(.c) bool {
    const merged = formConstFrom(form_handle) orelse return false;
    return merged.dataAhead();
}

/// C data_behind: whether the current field is scrolled from its beginning.
export fn data_behind(form_handle: ?*const FORM) callconv(.c) bool {
    const merged = formConstFrom(form_handle) orelse return false;
    return merged.dataBehind();
}

// ---------------------------------------------------------------------------
// Request names
// ---------------------------------------------------------------------------

/// C request_names, indexed from MIN_FORM_COMMAND.
const request_names = [_][:0]const u8{
    "NEXT_PAGE",   "PREV_PAGE",   "FIRST_PAGE",   "LAST_PAGE",
    "NEXT_FIELD",  "PREV_FIELD",  "FIRST_FIELD",  "LAST_FIELD",
    "SNEXT_FIELD", "SPREV_FIELD", "SFIRST_FIELD", "SLAST_FIELD",
    "LEFT_FIELD",  "RIGHT_FIELD", "UP_FIELD",     "DOWN_FIELD",
    "NEXT_CHAR",   "PREV_CHAR",   "NEXT_LINE",    "PREV_LINE",
    "NEXT_WORD",   "PREV_WORD",   "BEG_FIELD",    "END_FIELD",
    "BEG_LINE",    "END_LINE",    "LEFT_CHAR",    "RIGHT_CHAR",
    "UP_CHAR",     "DOWN_CHAR",   "NEW_LINE",     "INS_CHAR",
    "INS_LINE",    "DEL_CHAR",    "DEL_PREV",     "DEL_LINE",
    "DEL_WORD",    "CLR_EOL",     "CLR_EOF",      "CLR_FIELD",
    "OVL_MODE",    "INS_MODE",    "SCR_FLINE",    "SCR_BLINE",
    "SCR_FPAGE",   "SCR_BPAGE",   "SCR_FHPAGE",   "SCR_BHPAGE",
    "SCR_FCHAR",   "SCR_BCHAR",   "SCR_HFLINE",   "SCR_HBLINE",
    "SCR_HFHALF",  "SCR_HBHALF",  "VALIDATION",   "NEXT_CHOICE",
    "PREV_CHOICE",
};

comptime {
    std.debug.assert(request_names.len == narrow.MAX_FORM_COMMAND - narrow.MIN_FORM_COMMAND + 1);
}

/// C form_request_name: the request's name, NULL when out of range.
export fn form_request_name(request: c_int) callconv(.c) ?[*:0]const u8 {
    if (request < narrow.MIN_FORM_COMMAND or request > narrow.MAX_FORM_COMMAND) return null;
    const index: usize = @intCast(request - narrow.MIN_FORM_COMMAND);
    return request_names[index].ptr;
}

/// C form_request_by_name: the request code for a name, matched case
/// insensitively after truncating to 14 bytes as C does; E_NO_MATCH when not
/// found.
export fn form_request_by_name(str: ?[*:0]const u8) callconv(.c) c_int {
    const text = str orelse return E_NO_MATCH;
    const full = std.mem.span(text);
    if (full.len == 0) return E_NO_MATCH;

    var buf: [16]u8 = undefined;
    const len = @min(full.len, buf.len - 2);
    for (buf[0..len], full[0..len]) |*out, ch| out.* = std.ascii.toUpper(ch);

    for (request_names, 0..) |name, index| {
        if (std.mem.eql(u8, name, buf[0..len])) {
            return narrow.MIN_FORM_COMMAND + @as(c_int, @intCast(index));
        }
    }
    return E_NO_MATCH;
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

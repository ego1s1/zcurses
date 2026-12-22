//! C ABI shims for the menu library (menu.h): the ITEM and MENU entry
//! points, delegating to the merged implementation in src/menu.zig.
//!
//! Every export carries the full C prototype from menu.h. ITEM and MENU are
//! opaque at this boundary: a handle is the merged `Item` or `Menu` node, so
//! pointers are cast at the edge. MENU posts into stdscr, the C default
//! window, reached through the ncursesw library that owns the screen.
//!
//! The merged item owns exact-length name and description slices, while C
//! expects NUL-terminated strings. new_item reallocates both with a sentinel,
//! so item_name and item_description hand out C strings and free_item still
//! releases them through the same allocator.
//!
//! C's E_* return codes are Zig errors in the merged API; `codeOf` maps them
//! back. E_OK is a successful return.

const std = @import("std");
const zcurses = @import("zcurses");

const menu = zcurses.menu;
const ops = zcurses.base.ops;
const window = zcurses.core.window;

/// C ITEM, MENU, WINDOW and SCREEN are opaque here; only pointers cross the
/// boundary.
const ITEM = opaque {};
const MENU = opaque {};
const WINDOW = opaque {};
const SCREEN = opaque {};

const ERR: c_int = -1;

/// C E_* return codes from eti.h.
const E_OK: c_int = 0;
const E_BAD_ARGUMENT: c_int = -2;
const E_POSTED: c_int = -3;
const E_CONNECTED: c_int = -4;
const E_BAD_STATE: c_int = -5;
const E_NOT_POSTED: c_int = -7;
const E_UNKNOWN_COMMAND: c_int = -8;
const E_NO_MATCH: c_int = -9;
const E_NOT_SELECTABLE: c_int = -10;
const E_NOT_CONNECTED: c_int = -11;
const E_REQUEST_DENIED: c_int = -12;

const allocator = std.heap.c_allocator;

/// initscr from libncursesw: the only exported way to reach stdscr, since the
/// stdscr data symbol is not part of the shim. A second call returns the
/// already-current screen's stdscr.
extern fn initscr() ?*WINDOW;

fn windowFrom(handle: ?*WINDOW) ?*window.Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

/// stdscr, the window C uses for a menu with no explicit window: reached
/// through the ncursesw library that owns the screen.
fn defaultWindow() ?*window.Window {
    return windowFrom(initscr());
}

fn itemFrom(handle: ?*ITEM) ?*menu.Item {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn itemConstFrom(handle: ?*const ITEM) ?*const menu.Item {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn itemHandle(item: *menu.Item) *ITEM {
    return @ptrCast(item);
}

fn menuFrom(handle: ?*MENU) ?*menu.Menu {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn menuConstFrom(handle: ?*const MENU) ?*const menu.Menu {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn menuHandle(merged: *menu.Menu) *MENU {
    return @ptrCast(merged);
}

/// C's negative E_* code for a merged menu error.
fn codeOf(err: menu.Error) c_int {
    return switch (err) {
        error.BadArgument => E_BAD_ARGUMENT,
        error.Posted => E_POSTED,
        error.Connected => E_CONNECTED,
        error.BadState => E_BAD_STATE,
        error.NotPosted => E_NOT_POSTED,
        error.UnknownCommand => E_UNKNOWN_COMMAND,
        error.NoMatch => E_NO_MATCH,
        error.NotSelectable => E_NOT_SELECTABLE,
        error.NotConnected => E_NOT_CONNECTED,
        error.RequestDenied => E_REQUEST_DENIED,
    };
}

// ---------------------------------------------------------------------------
// Items
// ---------------------------------------------------------------------------

/// C new_item: create an item owning NUL-terminated copies of its strings.
export fn new_item(name: ?[*:0]const u8, description: ?[*:0]const u8) callconv(.c) ?*ITEM {
    const name_text = if (name) |text| std.mem.span(text) else "";
    const desc_text = if (description) |text| std.mem.span(text) else "";
    const merged = menu.newItem(allocator, name_text, desc_text) catch return null;

    const name_z = allocator.dupeSentinel(u8, merged.name, 0) catch {
        menu.freeItem(allocator, merged) catch {};
        return null;
    };
    const desc_z = allocator.dupeSentinel(u8, merged.description, 0) catch {
        allocator.free(name_z);
        menu.freeItem(allocator, merged) catch {};
        return null;
    };
    allocator.free(merged.name);
    allocator.free(merged.description);
    merged.name = name_z;
    merged.description = desc_z;
    return itemHandle(merged);
}

/// C free_item: release an item that is not connected to a menu.
export fn free_item(item_handle: ?*ITEM) callconv(.c) c_int {
    const merged = itemFrom(item_handle) orelse return E_BAD_ARGUMENT;
    menu.freeItem(allocator, merged) catch |err| return codeOf(err);
    return E_OK;
}

/// C item_name: the item's NUL-terminated name.
export fn item_name(item_handle: ?*const ITEM) callconv(.c) ?[*:0]const u8 {
    const merged = itemConstFrom(item_handle) orelse return null;
    if (merged.name.len == 0) return "";
    return @ptrCast(merged.name.ptr);
}

/// C item_description: the item's NUL-terminated description, empty if none.
export fn item_description(item_handle: ?*const ITEM) callconv(.c) ?[*:0]const u8 {
    const merged = itemConstFrom(item_handle) orelse return null;
    if (merged.description.len == 0) return "";
    return @ptrCast(merged.description.ptr);
}

// ---------------------------------------------------------------------------
// Menus
// ---------------------------------------------------------------------------

/// C new_menu: copy a NULL-terminated item array into a connected menu.
export fn new_menu(items: ?[*]?*ITEM) callconv(.c) ?*MENU {
    const handles = items orelse return null;
    var count: usize = 0;
    while (handles[count] != null) : (count += 1) {}

    const merged_items = allocator.alloc(*menu.Item, count) catch return null;
    defer allocator.free(merged_items);
    for (handles[0..count], 0..) |handle, i| {
        merged_items[i] = itemFrom(handle) orelse return null;
    }

    const merged = menu.newMenu(allocator, merged_items) catch return null;
    return menuHandle(merged);
}

/// C new_menu_sp: the menu library is process-wide here, so the screen is
/// accepted for the prototype and unused.
export fn new_menu_sp(sp: ?*SCREEN, items: ?[*]?*ITEM) callconv(.c) ?*MENU {
    _ = sp;
    return new_menu(items);
}

/// C free_menu: disconnect the items and release the menu.
export fn free_menu(menu_handle: ?*MENU) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.freeMenu(allocator, merged) catch |err| return codeOf(err);
    return E_OK;
}

/// C item_count: the number of items connected to the menu.
export fn item_count(menu_handle: ?*const MENU) callconv(.c) c_int {
    const merged = menuConstFrom(menu_handle) orelse return ERR;
    return merged.itemCount();
}

/// C current_item: the menu's current item.
export fn current_item(menu_handle: ?*const MENU) callconv(.c) ?*ITEM {
    const merged = menuConstFrom(menu_handle) orelse return null;
    const item = menu.currentItem(merged) orelse return null;
    return itemHandle(item);
}

/// C set_current_item: make an item of the menu current.
export fn set_current_item(menu_handle: ?*MENU, item_handle: ?*ITEM) callconv(.c) c_int {
    const merged_menu = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const merged_item = itemFrom(item_handle) orelse return E_BAD_ARGUMENT;
    menu.setCurrentItem(merged_menu, merged_item) catch |err| return codeOf(err);
    return E_OK;
}

// ---------------------------------------------------------------------------
// Options
// ---------------------------------------------------------------------------

/// C menu_opts: the menu's current options.
export fn menu_opts(menu_handle: ?*const MENU) callconv(.c) c_int {
    const merged = menuConstFrom(menu_handle) orelse return 0;
    return @intCast(menu.menuOpts(merged));
}

/// C set_menu_opts: replace the menu options.
export fn set_menu_opts(menu_handle: ?*MENU, opts: c_int) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const bits: u32 = @bitCast(opts);
    menu.setMenuOpts(merged, @truncate(bits)) catch |err| return codeOf(err);
    return E_OK;
}

// ---------------------------------------------------------------------------
// Format, spacing and scaling
// ---------------------------------------------------------------------------

/// C set_menu_format: set the maximum rows and columns shown at once.
export fn set_menu_format(menu_handle: ?*MENU, rows: c_int, cols: c_int) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuFormat(merged, rows, cols) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_format: read the requested rows and columns.
export fn menu_format(menu_handle: ?*const MENU, rows: ?*c_int, cols: ?*c_int) callconv(.c) void {
    const merged = menuConstFrom(menu_handle) orelse {
        if (rows) |value| value.* = 0;
        if (cols) |value| value.* = 0;
        return;
    };
    menu.menuFormat(merged, rows, cols);
}

/// C set_menu_spacing: set the description, column and row spacing.
export fn set_menu_spacing(menu_handle: ?*MENU, desc: c_int, rows: c_int, cols: c_int) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuSpacing(merged, desc, rows, cols) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_spacing: read the description, column and row spacing.
export fn menu_spacing(menu_handle: ?*const MENU, desc: ?*c_int, rows: ?*c_int, cols: ?*c_int) callconv(.c) c_int {
    const merged = menuConstFrom(menu_handle) orelse {
        if (desc) |value| value.* = 0;
        if (rows) |value| value.* = 0;
        if (cols) |value| value.* = 0;
        return E_BAD_ARGUMENT;
    };
    menu.menuSpacing(merged, desc, rows, cols);
    return E_OK;
}

/// C scale_menu: the minimum window size for the menu's display.
export fn scale_menu(menu_handle: ?*const MENU, rows: ?*c_int, cols: ?*c_int) callconv(.c) c_int {
    const merged = menuConstFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.scaleMenu(merged, rows, cols) catch |err| return codeOf(err);
    return E_OK;
}

// ---------------------------------------------------------------------------
// Driver and posting
// ---------------------------------------------------------------------------

/// C menu_driver: dispatch a request or a printable pattern character.
export fn menu_driver(menu_handle: ?*MENU, request: c_int) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.menuDriver(merged, request) catch |err| return codeOf(err);
    return E_OK;
}

/// C post_menu: draw the menu into stdscr.
export fn post_menu(menu_handle: ?*MENU) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const win = defaultWindow() orelse return E_BAD_STATE;
    menu.postMenu(merged, win) catch |err| return codeOf(err);
    return E_OK;
}

/// C unpost_menu: clear the menu region and detach it from its window.
export fn unpost_menu(menu_handle: ?*MENU) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.unpostMenu(merged) catch |err| return codeOf(err);
    return E_OK;
}

/// Mirror of menu.zig's private positionCursor, since pos_menu_cursor has no
/// merged entry point: put the window cursor on the current item, offset by
/// the pattern when O_SHOWMATCH is set.
fn positionCursor(merged: *const menu.Menu, win: *window.Window) void {
    const item = merged.curitem orelse return;
    var x: i32 = @as(i32, item.x) * (@as(i32, merged.spc_cols) + @as(i32, merged.itemlen));
    const y: i32 = (@as(i32, item.y) - @as(i32, merged.toprow)) * @as(i32, merged.spc_rows);
    if (merged.opt & menu.O_SHOWMATCH != 0 and merged.pindex > 0) {
        x += @as(i32, merged.pindex) + @as(i32, @intCast(merged.mark.len)) - 1;
    }
    ops.wmove(win, y, x) catch {};
}

/// C pos_menu_cursor: put the cursor on the current item of a posted menu.
export fn pos_menu_cursor(menu_handle: ?*const MENU) callconv(.c) c_int {
    const merged = menuConstFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const win = merged.win orelse defaultWindow() orelse return E_NOT_POSTED;
    positionCursor(merged, win);
    return E_OK;
}

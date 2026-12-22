//! C ABI shims for the menu library (menu.h): the ITEM and MENU entry
//! points, delegating to the merged implementation in src/menu.zig.
//!
//! Every export carries the full C prototype from menu.h. ITEM and MENU are
//! opaque at this boundary: a handle is the merged `Item` or `Menu` node, so
//! pointers are cast at the edge. MENU posts into its subwindow, its window,
//! or stdscr, the C default, reached through the ncursesw library that owns
//! the screen.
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
const attr = zcurses.core.attr;
const ops = zcurses.base.ops;
const window = zcurses.core.window;

/// C ITEM, MENU, WINDOW and SCREEN are opaque here; only pointers cross the
/// boundary.
const ITEM = opaque {};
const MENU = opaque {};
const WINDOW = opaque {};
const SCREEN = opaque {};

const ERR: c_int = -1;
const E_SYSTEM_ERROR: c_int = -1;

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

/// C Menu_Hook: void (*)(MENU *).
const Menu_Hook = ?*const fn (?*MENU) callconv(.c) void;

/// C hook pointer as the merged C-calling-convention hook type.
fn hookFrom(func: Menu_Hook) ?menu.MenuHook {
    const hook = func orelse return null;
    return @ptrCast(hook);
}

/// Merged hook as the C Menu_Hook pointer.
fn hookTo(hook: ?menu.MenuHook) Menu_Hook {
    const func = hook orelse return null;
    return @ptrCast(func);
}

fn windowHandle(win: ?*window.Window) ?*WINDOW {
    const merged = win orelse return null;
    return @ptrCast(merged);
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

/// C item_index: the item's position in its menu, ERR when unconnected.
export fn item_index(item_handle: ?*const ITEM) callconv(.c) c_int {
    const merged = itemConstFrom(item_handle) orelse return ERR;
    return menu.itemIndex(merged) orelse ERR;
}

/// C item_opts: the item's options.
export fn item_opts(item_handle: ?*const ITEM) callconv(.c) c_int {
    const merged = itemConstFrom(item_handle) orelse return 0;
    return @intCast(menu.itemOpts(merged));
}

/// C set_item_opts: replace the item options.
export fn set_item_opts(item_handle: ?*ITEM, opts: c_int) callconv(.c) c_int {
    const merged = itemFrom(item_handle) orelse return E_BAD_ARGUMENT;
    const bits: u32 = @bitCast(opts);
    menu.setItemOpts(merged, @truncate(bits)) catch |err| return codeOf(err);
    return E_OK;
}

/// C item_opts_off: clear item options; unknown bits are E_BAD_ARGUMENT.
export fn item_opts_off(item_handle: ?*ITEM, opts: c_int) callconv(.c) c_int {
    const merged = itemFrom(item_handle) orelse return E_BAD_ARGUMENT;
    const bits: u32 = @bitCast(opts);
    if (bits & ~@as(u32, menu.ALL_ITEM_OPTS) != 0) return E_BAD_ARGUMENT;
    menu.itemOptsOff(merged, @truncate(bits)) catch |err| return codeOf(err);
    return E_OK;
}

/// C item_opts_on: set item options; unknown bits are E_BAD_ARGUMENT.
export fn item_opts_on(item_handle: ?*ITEM, opts: c_int) callconv(.c) c_int {
    const merged = itemFrom(item_handle) orelse return E_BAD_ARGUMENT;
    const bits: u32 = @bitCast(opts);
    if (bits & ~@as(u32, menu.ALL_ITEM_OPTS) != 0) return E_BAD_ARGUMENT;
    menu.itemOptsOn(merged, @truncate(bits)) catch |err| return codeOf(err);
    return E_OK;
}

/// C item_value: whether the item is selected.
export fn item_value(item_handle: ?*const ITEM) callconv(.c) bool {
    const merged = itemConstFrom(item_handle) orelse return false;
    return menu.itemValue(merged);
}

/// C item_visible: whether the item is inside a posted menu's visible rows.
export fn item_visible(item_handle: ?*const ITEM) callconv(.c) bool {
    const merged = itemConstFrom(item_handle) orelse return false;
    return menu.itemVisible(merged);
}

/// C item_userptr: the application pointer stored on the item.
export fn item_userptr(item_handle: ?*const ITEM) callconv(.c) ?*anyopaque {
    const merged = itemConstFrom(item_handle) orelse return null;
    return menu.itemUserptr(merged);
}

/// C set_item_userptr: store an application pointer on the item.
export fn set_item_userptr(item_handle: ?*ITEM, ptr: ?*anyopaque) callconv(.c) c_int {
    const merged = itemFrom(item_handle) orelse return E_BAD_ARGUMENT;
    menu.setItemUserptr(merged, ptr);
    return E_OK;
}

/// C set_item_value: select or deselect an item.
export fn set_item_value(item_handle: ?*ITEM, value: bool) callconv(.c) c_int {
    const merged = itemFrom(item_handle) orelse return E_BAD_ARGUMENT;
    menu.setItemValue(merged, value) catch |err| return codeOf(err);
    return E_OK;
}

/// C item_init: the item-change hook.
export fn item_init(menu_handle: ?*const MENU) callconv(.c) Menu_Hook {
    const merged = menuConstFrom(menu_handle) orelse return null;
    return hookTo(menu.itemInit(merged));
}

/// C set_item_init: install the item-change hook.
export fn set_item_init(menu_handle: ?*MENU, func: Menu_Hook) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setItemInit(merged, hookFrom(func));
    return E_OK;
}

/// C item_term: the item-change finalization hook.
export fn item_term(menu_handle: ?*const MENU) callconv(.c) Menu_Hook {
    const merged = menuConstFrom(menu_handle) orelse return null;
    return hookTo(menu.itemTerm(merged));
}

/// C set_item_term: install the item-change finalization hook.
export fn set_item_term(menu_handle: ?*MENU, func: Menu_Hook) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setItemTerm(merged, hookFrom(func));
    return E_OK;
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

/// C menu_items: the connected item pointer array. The array is exactly
/// item_count entries long; it is not NULL-terminated.
export fn menu_items(menu_handle: ?*const MENU) callconv(.c) ?[*]?*ITEM {
    const merged = menuConstFrom(menu_handle) orelse return null;
    if (merged.items.len == 0) return null;
    return @ptrCast(merged.items.ptr);
}

/// C set_menu_items: replace the connected item array (NULL disconnects).
export fn set_menu_items(menu_handle: ?*MENU, items: ?[*]?*ITEM) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;

    var handles: []const ?*ITEM = &.{};
    if (items) |array| {
        if (array[0] == null) return E_BAD_ARGUMENT;
        var count: usize = 0;
        while (array[count] != null) : (count += 1) {}
        handles = array[0..count];
    }

    const merged_items = allocator.alloc(*menu.Item, handles.len) catch return E_SYSTEM_ERROR;
    defer allocator.free(merged_items);
    for (handles, 0..) |handle, i| {
        merged_items[i] = itemFrom(handle) orelse return E_BAD_ARGUMENT;
    }

    menu.setMenuItems(allocator, merged, merged_items) catch |err| {
        if (err == error.OutOfMemory) return E_SYSTEM_ERROR;
        return codeOf(@errorCast(err));
    };
    return E_OK;
}

/// C menu_mark: the current mark string, NULL when there is no mark.
export fn menu_mark(menu_handle: ?*const MENU) callconv(.c) ?[*:0]const u8 {
    const merged = menuConstFrom(menu_handle) orelse return null;
    if (merged.mark.len == 0) return null;
    return merged.mark.ptr;
}

/// C set_menu_mark: replace the mark (NULL or empty clears it).
export fn set_menu_mark(menu_handle: ?*MENU, mark: ?[*:0]const u8) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const text = if (mark) |ptr| std.mem.span(ptr) else "";
    menu.setMenuMark(allocator, merged, text) catch |err| {
        if (err == error.OutOfMemory) return E_SYSTEM_ERROR;
        return codeOf(@errorCast(err));
    };
    return E_OK;
}

/// C menu_pattern: the NUL-terminated match buffer.
export fn menu_pattern(menu_handle: ?*const MENU) callconv(.c) ?[*:0]const u8 {
    const merged = menuConstFrom(menu_handle) orelse return null;
    return menu.menuPattern(merged).ptr;
}

/// C set_menu_pattern: set the match pattern and move to the first match.
export fn set_menu_pattern(menu_handle: ?*MENU, pattern: ?[*:0]const u8) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const text = if (pattern) |ptr| std.mem.span(ptr) else return E_BAD_ARGUMENT;
    menu.setMenuPattern(merged, text) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_pad: the name/description separator character.
export fn menu_pad(menu_handle: ?*const MENU) callconv(.c) c_int {
    const merged = menuConstFrom(menu_handle) orelse return 0;
    return menu.menuPad(merged);
}

/// C set_menu_pad: set the separator character.
export fn set_menu_pad(menu_handle: ?*MENU, pad: c_int) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuPad(merged, pad) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_fore: the selection attribute.
export fn menu_fore(menu_handle: ?*const MENU) callconv(.c) attr.chtype {
    const merged = menuConstFrom(menu_handle) orelse return 0;
    return menu.menuFore(merged);
}

/// C set_menu_fore: replace the selection attribute.
export fn set_menu_fore(menu_handle: ?*MENU, value: attr.chtype) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuFore(merged, value) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_back: the non-selection attribute.
export fn menu_back(menu_handle: ?*const MENU) callconv(.c) attr.chtype {
    const merged = menuConstFrom(menu_handle) orelse return 0;
    return menu.menuBack(merged);
}

/// C set_menu_back: replace the non-selection attribute.
export fn set_menu_back(menu_handle: ?*MENU, value: attr.chtype) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuBack(merged, value) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_grey: the inactive attribute.
export fn menu_grey(menu_handle: ?*const MENU) callconv(.c) attr.chtype {
    const merged = menuConstFrom(menu_handle) orelse return 0;
    return menu.menuGrey(merged);
}

/// C set_menu_grey: replace the inactive attribute.
export fn set_menu_grey(menu_handle: ?*MENU, value: attr.chtype) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuGrey(merged, value) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_init: the menu-post hook.
export fn menu_init(menu_handle: ?*const MENU) callconv(.c) Menu_Hook {
    const merged = menuConstFrom(menu_handle) orelse return null;
    return hookTo(menu.menuInit(merged));
}

/// C set_menu_init: install the menu-post hook.
export fn set_menu_init(menu_handle: ?*MENU, func: Menu_Hook) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuInit(merged, hookFrom(func));
    return E_OK;
}

/// C menu_term: the menu-unpost hook.
export fn menu_term(menu_handle: ?*const MENU) callconv(.c) Menu_Hook {
    const merged = menuConstFrom(menu_handle) orelse return null;
    return hookTo(menu.menuTerm(merged));
}

/// C set_menu_term: install the menu-unpost hook.
export fn set_menu_term(menu_handle: ?*MENU, func: Menu_Hook) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuTerm(merged, hookFrom(func));
    return E_OK;
}

/// C menu_userptr: the application pointer stored on the menu.
export fn menu_userptr(menu_handle: ?*const MENU) callconv(.c) ?*anyopaque {
    const merged = menuConstFrom(menu_handle) orelse return null;
    return menu.menuUserptr(merged);
}

/// C set_menu_userptr: store an application pointer on the menu.
export fn set_menu_userptr(menu_handle: ?*MENU, ptr: ?*anyopaque) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuUserptr(merged, ptr);
    return E_OK;
}

/// C menu_win: the application window, stdscr when none is set.
export fn menu_win(menu_handle: ?*const MENU) callconv(.c) ?*WINDOW {
    const merged = menuConstFrom(menu_handle) orelse return null;
    return windowHandle(menu.menuWin(merged) orelse defaultWindow());
}

/// C set_menu_win: store the application window.
export fn set_menu_win(menu_handle: ?*MENU, win_handle: ?*WINDOW) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuWin(merged, windowFrom(win_handle)) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_sub: the application subwindow, falling back to the window.
export fn menu_sub(menu_handle: ?*const MENU) callconv(.c) ?*WINDOW {
    const merged = menuConstFrom(menu_handle) orelse return null;
    return windowHandle(menu.menuSub(merged) orelse defaultWindow());
}

/// C set_menu_sub: store the application subwindow.
export fn set_menu_sub(menu_handle: ?*MENU, win_handle: ?*WINDOW) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setMenuSub(merged, windowFrom(win_handle)) catch |err| return codeOf(err);
    return E_OK;
}

/// C top_row: the first visible row, ERR when no items are connected.
export fn top_row(menu_handle: ?*const MENU) callconv(.c) c_int {
    const merged = menuConstFrom(menu_handle) orelse return ERR;
    return menu.topRow(merged) orelse ERR;
}

/// C set_top_row: scroll so the row is the top row.
export fn set_top_row(menu_handle: ?*MENU, row: c_int) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    menu.setTopRow(merged, row) catch |err| return codeOf(err);
    return E_OK;
}

// ---------------------------------------------------------------------------
// Request names
// ---------------------------------------------------------------------------

/// Names of the menu requests, MIN_MENU_COMMAND upward (m_req_name.c).
const request_names = [_][:0]const u8{
    "LEFT_ITEM",   "RIGHT_ITEM",    "UP_ITEM",      "DOWN_ITEM",
    "SCR_ULINE",   "SCR_DLINE",     "SCR_DPAGE",    "SCR_UPAGE",
    "FIRST_ITEM",  "LAST_ITEM",     "NEXT_ITEM",    "PREV_ITEM",
    "TOGGLE_ITEM", "CLEAR_PATTERN", "BACK_PATTERN", "NEXT_MATCH",
    "PREV_MATCH",
};

/// C menu_request_name: the external name of a menu request, NULL if unknown.
export fn menu_request_name(request: c_int) callconv(.c) ?[*:0]const u8 {
    if (request < menu.KEY_MAX + 1 or request > menu.MAX_MENU_COMMAND) return null;
    const index: usize = @intCast(request - (menu.KEY_MAX + 1));
    return request_names[index].ptr;
}

/// C menu_request_by_name: the request code for a name, E_NO_MATCH if none.
/// The lookup ignores case; names are the table entries without the REQ_
/// prefix, as in ncurses.
export fn menu_request_by_name(name: ?[*:0]const u8) callconv(.c) c_int {
    const text = if (name) |ptr| std.mem.span(ptr) else return E_NO_MATCH;
    if (text.len == 0) return E_NO_MATCH;

    var buffer: [14]u8 = undefined;
    const len = @min(text.len, buffer.len);
    for (text[0..len], 0..) |ch, i| buffer[i] = std.ascii.toUpper(ch);

    for (request_names, 0..) |candidate, i| {
        if (std.mem.eql(u8, candidate, buffer[0..len])) {
            return menu.KEY_MAX + 1 + @as(c_int, @intCast(i));
        }
    }
    return E_NO_MATCH;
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

/// C menu_opts_off: clear menu options.
export fn menu_opts_off(menu_handle: ?*MENU, opts: c_int) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const bits: u32 = @bitCast(opts);
    menu.menuOptsOff(merged, @truncate(bits)) catch |err| return codeOf(err);
    return E_OK;
}

/// C menu_opts_on: set menu options.
export fn menu_opts_on(menu_handle: ?*MENU, opts: c_int) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const bits: u32 = @bitCast(opts);
    menu.menuOptsOn(merged, @truncate(bits)) catch |err| return codeOf(err);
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

/// C post_menu: draw the menu into its subwindow, window or stdscr.
export fn post_menu(menu_handle: ?*MENU) callconv(.c) c_int {
    const merged = menuFrom(menu_handle) orelse return E_BAD_ARGUMENT;
    const win = merged.usersub orelse merged.userwin orelse defaultWindow() orelse
        return E_BAD_STATE;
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

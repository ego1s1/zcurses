//! Menu library: items, menus, options, pattern matching, the driver and
//! posting. Mirrors ncurses/menu (menu.h, m_driver.c, m_global.c,
//! m_item_new.c, m_new.c, m_pattern.c, m_post.c, m_scale.c, m_spacing.c and
//! m_format.c).
//!
//! Scope of this slice: ASCII text widths (one column per byte, no wcwidth),
//! attribute, hook and user-pointer storage with accessors (posting paints the
//! fore, back and grey attributes per C's _nc_Post_Item), no mouse handling,
//! and posting directly into a caller window instead of C's pad/subpad stack.
//! setMenuFormat and setMenuSpacing are ported and feed both posting and
//! scaleMenu; setMenuMark replaces the mark with an owned copy and
//! recalculates the geometry.
//!
//! Ownership: newItem copies the name and description into the item (C keeps
//! the caller's pointers) and freeItem releases them. newMenu copies the item
//! pointer array and owns that copy; it never owns the items themselves.
//!
//! Deliberate divergences from C: option changes always recompute the
//! geometry (C only does when O_SHOWDESC is switched on), and the
//! case-sensitive prefix check advances the pattern pointer (C's loop does
//! not, so only one-character prefixes match with O_IGNORECASE off).
//!
//! C's E_* return codes are Zig errors here; E_OK is a successful return:
//! E_BAD_ARGUMENT (-2) BadArgument, E_POSTED (-3) Posted, E_CONNECTED (-4)
//! Connected, E_BAD_STATE (-5) BadState, E_NOT_POSTED (-7) NotPosted,
//! E_UNKNOWN_COMMAND (-8) UnknownCommand, E_NO_MATCH (-9) NoMatch,
//! E_NOT_SELECTABLE (-10) NotSelectable, E_NOT_CONNECTED (-11) NotConnected,
//! E_REQUEST_DENIED (-12) RequestDenied.

const std = @import("std");
const addch = @import("base/addch.zig");
const ops = @import("base/ops.zig");
const attr = @import("core/attr.zig");
const line = @import("core/line.zig");
const window = @import("core/window.zig");

// ---------------------------------------------------------------------------
// Options (menu.h O_* constants)
// ---------------------------------------------------------------------------

pub const MenuOptions = u16;
pub const ItemOptions = u16;

pub const O_ONEVALUE: MenuOptions = 0x01;
pub const O_SHOWDESC: MenuOptions = 0x02;
pub const O_ROWMAJOR: MenuOptions = 0x04;
pub const O_IGNORECASE: MenuOptions = 0x08;
pub const O_SHOWMATCH: MenuOptions = 0x10;
pub const O_NONCYCLIC: MenuOptions = 0x20;
pub const O_MOUSE_MENU: MenuOptions = 0x40;

/// menu.priv.h ALL_MENU_OPTS, the default option set.
pub const ALL_MENU_OPTS: MenuOptions = O_ONEVALUE | O_SHOWDESC | O_ROWMAJOR |
    O_IGNORECASE | O_SHOWMATCH | O_NONCYCLIC | O_MOUSE_MENU;

pub const O_SELECTABLE: ItemOptions = 0x01;
pub const ALL_ITEM_OPTS: ItemOptions = O_SELECTABLE;

// ---------------------------------------------------------------------------
// Requests (menu.h REQ_* constants, KEY_MAX plus an offset)
// ---------------------------------------------------------------------------

pub const KEY_MAX: i32 = 0x1ff;

pub const REQ_LEFT_ITEM: i32 = KEY_MAX + 1;
pub const REQ_RIGHT_ITEM: i32 = KEY_MAX + 2;
pub const REQ_UP_ITEM: i32 = KEY_MAX + 3;
pub const REQ_DOWN_ITEM: i32 = KEY_MAX + 4;
pub const REQ_SCR_ULINE: i32 = KEY_MAX + 5;
pub const REQ_SCR_DLINE: i32 = KEY_MAX + 6;
pub const REQ_SCR_DPAGE: i32 = KEY_MAX + 7;
pub const REQ_SCR_UPAGE: i32 = KEY_MAX + 8;
pub const REQ_FIRST_ITEM: i32 = KEY_MAX + 9;
pub const REQ_LAST_ITEM: i32 = KEY_MAX + 10;
pub const REQ_NEXT_ITEM: i32 = KEY_MAX + 11;
pub const REQ_PREV_ITEM: i32 = KEY_MAX + 12;
pub const REQ_TOGGLE_ITEM: i32 = KEY_MAX + 13;
pub const REQ_CLEAR_PATTERN: i32 = KEY_MAX + 14;
pub const REQ_BACK_PATTERN: i32 = KEY_MAX + 15;
pub const REQ_NEXT_MATCH: i32 = KEY_MAX + 16;
pub const REQ_PREV_MATCH: i32 = KEY_MAX + 17;

pub const MAX_MENU_COMMAND: i32 = KEY_MAX + 17;

/// Backspace code (menu.priv.h BS).
pub const BS: i32 = 8;

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

/// Failures of the menu API, each standing for one of C's negative E_*
/// return codes (see the module documentation for the mapping).
pub const Error = error{
    BadArgument,
    Posted,
    Connected,
    BadState,
    NotPosted,
    UnknownCommand,
    NoMatch,
    NotSelectable,
    NotConnected,
    RequestDenied,
};

// ---------------------------------------------------------------------------
// Items
// ---------------------------------------------------------------------------

/// A menu entry (menu.h ITEM). Index, grid position and neighbor links are
/// filled in by the menu it is connected to.
pub const Item = struct {
    name: []u8,
    description: []u8,
    imenu: ?*Menu = null,
    /// Application data pointer (C userptr).
    userptr: ?*anyopaque = null,
    opt: ItemOptions = ALL_ITEM_OPTS,
    index: i16 = 0,
    /// Grid cell of the item inside its menu, set when items are linked.
    y: i16 = 0,
    x: i16 = 0,
    value: bool = false,
    left: ?*Item = null,
    right: ?*Item = null,
    up: ?*Item = null,
    down: ?*Item = null,
};

/// All bytes printable in the C locale, the ASCII subset this module
/// supports (C uses iswprint on the wide path).
fn isPrintable(text: []const u8) bool {
    for (text) |ch| {
        if (!std.ascii.isPrint(ch)) return false;
    }
    return true;
}

/// C new_item: create an item with a name and an optional description. The
/// name must be a non-empty printable string; a description that is empty or
/// not printable is dropped, exactly like C. Unlike C the strings are copied
/// and owned by the item.
pub fn newItem(
    allocator: std.mem.Allocator,
    name: []const u8,
    description: []const u8,
) !*Item {
    if (name.len == 0 or !isPrintable(name)) return error.BadArgument;

    const item = try allocator.create(Item);
    errdefer allocator.destroy(item);

    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);

    var desc_copy: []u8 = &.{};
    if (description.len != 0 and isPrintable(description)) {
        desc_copy = try allocator.dupe(u8, description);
    }

    item.* = .{ .name = name_copy, .description = desc_copy };
    return item;
}

/// C free_item: release an item that is not connected to a menu. Connected
/// items are E_CONNECTED.
pub fn freeItem(allocator: std.mem.Allocator, item: *Item) Error!void {
    if (item.imenu != null) return error.Connected;
    allocator.free(item.name);
    allocator.free(item.description);
    allocator.destroy(item);
}

/// C item_name: the item's name text.
pub fn itemName(item: *const Item) []const u8 {
    return item.name;
}

/// C item_description: the item's description text (empty when none).
pub fn itemDescription(item: *const Item) []const u8 {
    return item.description;
}

/// C item_index: the item's position in its menu, or null when the item is
/// not connected (C returns ERR there).
pub fn itemIndex(item: *const Item) ?i32 {
    if (item.imenu == null) return null;
    return item.index;
}

/// C item_value: whether the item is selected.
pub fn itemValue(item: *const Item) bool {
    return item.value;
}

/// C set_item_value: select or deselect an item. Denied for a non-selectable
/// item or one connected to a single-valued menu.
pub fn setItemValue(item: *Item, value: bool) Error!void {
    if (item.opt & O_SELECTABLE == 0) return error.RequestDenied;
    if (item.imenu) |menu| {
        if (menu.opt & O_ONEVALUE != 0) return error.RequestDenied;
    }
    if (item.value != value) {
        item.value = value;
        if (item.imenu) |menu| {
            if (menu.posted) drawMenu(menu);
        }
    }
}

/// C item_opts.
pub fn itemOpts(item: *const Item) ItemOptions {
    return ALL_ITEM_OPTS & item.opt;
}

/// C set_item_opts: set the item options, clearing the value when the item
/// stops being selectable and redrawing a posted menu.
pub fn setItemOpts(item: *Item, opts: ItemOptions) Error!void {
    const next = opts & ALL_ITEM_OPTS;
    if (item.opt == next) return;
    item.opt = next;
    if (next & O_SELECTABLE == 0 and item.value) item.value = false;
    if (item.imenu) |menu| {
        if (menu.posted) drawMenu(menu);
    }
}

/// C item_opts_on.
pub fn itemOptsOn(item: *Item, opts: ItemOptions) Error!void {
    return setItemOpts(item, item.opt | (opts & ALL_ITEM_OPTS));
}

/// C item_opts_off.
pub fn itemOptsOff(item: *Item, opts: ItemOptions) Error!void {
    return setItemOpts(item, item.opt & ~(opts & ALL_ITEM_OPTS));
}

// ---------------------------------------------------------------------------
// Menus
// ---------------------------------------------------------------------------

const DEFAULT_FROWS: i16 = 16;
const DEFAULT_FCOLS: i16 = 1;
const DEFAULT_MARK: [:0]const u8 = "-";

const MAX_SPC_DESC: i32 = 8;
const MAX_SPC_COLS: i32 = 8;
const MAX_SPC_ROWS: i32 = 3;

/// Application hook (menu.h Menu_Hook), called with the menu handle.
pub const MenuHook = *const fn (menu: *Menu) callconv(.c) void;

/// A menu (menu.h MENU) over an owned copy of an item pointer array.
pub const Menu = struct {
    height: i16 = 0,
    width: i16 = 0,
    /// Number of item rows and columns in the whole menu. One column
    /// before connection keeps the geometry arithmetic non-negative.
    rows: i16 = 0,
    cols: i16 = 1,
    /// Requested format (rows and columns shown at once).
    frows: i16 = DEFAULT_FROWS,
    fcols: i16 = DEFAULT_FCOLS,
    /// Number of item rows that fit in the requested format.
    arows: i16 = 0,
    namelen: i16 = 0,
    desclen: i16 = 0,
    itemlen: i16 = 0,
    spc_desc: i16 = 1,
    spc_cols: i16 = 1,
    spc_rows: i16 = 1,
    /// Match buffer, namelen + 1 NUL-terminated bytes while connected.
    pattern: []u8 = &.{},
    pindex: i16 = 0,
    /// Owned copy of the connected item pointers.
    items: []*Item = &.{},
    curitem: ?*Item = null,
    toprow: i16 = 0,
    mark: [:0]const u8 = DEFAULT_MARK,
    /// Whether `mark` is an owned copy that freeMenu must release.
    mark_allocated: bool = false,
    pad: u8 = ' ',
    /// Selection, non-selection and inactive attributes (C fore, back, grey).
    fore: attr.chtype = attr.A_REVERSE,
    back: attr.chtype = attr.A_NORMAL,
    grey: attr.chtype = attr.A_UNDERLINE,
    opt: MenuOptions = ALL_MENU_OPTS,
    posted: bool = false,
    /// Window the menu is posted into; borrowed, cleared by unpostMenu.
    win: ?*window.Window = null,
    /// C userwin: application window set by setMenuWin (borrowed).
    userwin: ?*window.Window = null,
    /// C usersub: application subwindow set by setMenuSub (borrowed).
    usersub: ?*window.Window = null,
    /// Application data pointer (C userptr).
    userptr: ?*anyopaque = null,
    /// Application hooks (C menuinit, menuterm, iteminit, itemterm).
    menuinit: ?MenuHook = null,
    menuterm: ?MenuHook = null,
    iteminit: ?MenuHook = null,
    itemterm: ?MenuHook = null,

    pub fn itemCount(self: *const Menu) i32 {
        return @intCast(self.items.len);
    }
};

fn textWidth(text: []const u8) i16 {
    // ASCII-only subset: one column per byte. C sums wcwidth on the wide path.
    return @intCast(text.len);
}

/// C ComputeMaximum_NameDesc_Lengths.
fn computeMaximumNameDescLengths(menu: *Menu) void {
    var max_name: i16 = 0;
    var max_desc: i16 = 0;
    for (menu.items) |item| {
        max_name = @max(max_name, textWidth(item.name));
        max_desc = @max(max_desc, textWidth(item.description));
    }
    menu.namelen = max_name;
    menu.desclen = max_desc;
}

/// C _nc_Connect_Items: index the items, reset values for a single-valued
/// menu, size the pattern buffer and lay the menu out.
fn connectItems(allocator: std.mem.Allocator, menu: *Menu, items: []const *Item) !void {
    if (items.len == 0) return;
    for (items) |item| {
        if (item.imenu != null) return error.Connected;
    }

    const owned = try allocator.alloc(*Item, items.len);
    @memcpy(owned, items);
    menu.items = owned;
    errdefer {
        for (owned) |item| {
            item.imenu = null;
            item.index = 0;
        }
        if (menu.pattern.len != 0) allocator.free(menu.pattern);
        menu.pattern = &.{};
        menu.pindex = 0;
        menu.items = &.{};
        allocator.free(owned);
    }

    for (owned, 0..) |item, i| {
        if (menu.opt & O_ONEVALUE != 0) item.value = false;
        item.index = @intCast(i);
        item.imenu = menu;
    }

    computeMaximumNameDescLengths(menu);
    menu.pattern = try allocator.alloc(u8, @as(usize, @intCast(menu.namelen)) + 1);
    @memset(menu.pattern, 0);
    resetPattern(menu);

    applyFormat(menu, menu.frows, menu.fcols);
}

/// C _nc_Disconnect_Items: unlink the menu from its items and drop the
/// pattern buffer.
fn disconnectItems(allocator: std.mem.Allocator, menu: *Menu) void {
    for (menu.items) |item| {
        item.imenu = null;
        item.index = 0;
    }
    if (menu.pattern.len != 0) allocator.free(menu.pattern);
    menu.pattern = &.{};
    menu.pindex = 0;
    menu.items = &.{};
    menu.curitem = null;
}

/// C new_menu: create a menu over `items`. The item array is copied and owned
/// by the menu; the items stay owned by the caller. An empty array creates an
/// unconnected menu, like C.
pub fn newMenu(allocator: std.mem.Allocator, items: []const *Item) !*Menu {
    const menu = try allocator.create(Menu);
    errdefer allocator.destroy(menu);
    menu.* = .{};
    if (items.len != 0) {
        errdefer disconnectItems(allocator, menu);
        try connectItems(allocator, menu, items);
    }
    return menu;
}

/// C free_menu: disconnect the items and release the menu and its owned
/// array and pattern. The items are left for the caller to free.
pub fn freeMenu(allocator: std.mem.Allocator, menu: *Menu) Error!void {
    if (menu.posted) return error.Posted;
    if (menu.items.len != 0) {
        const items = menu.items;
        disconnectItems(allocator, menu);
        allocator.free(items);
    }
    if (menu.mark_allocated) allocator.free(menu.mark);
    allocator.destroy(menu);
}

/// C menu_items.
pub fn menuItems(menu: *const Menu) []const *Item {
    return menu.items;
}

/// C set_menu_items: replace the connected item array. An empty array
/// disconnects the menu; an item already connected elsewhere is E_CONNECTED
/// and leaves the menu unchanged.
pub fn setMenuItems(allocator: std.mem.Allocator, menu: *Menu, items: []const *Item) !void {
    if (menu.posted) return error.Posted;
    // Handing back the array already connected is a no-op, and items owned by
    // this menu are about to be disconnected rather than rejected.
    if (items.ptr == menu.items.ptr and items.len == menu.items.len) return;
    for (items) |item| {
        if (item.imenu) |owner| {
            if (owner != menu) return error.Connected;
        }
    }
    if (menu.items.len != 0) {
        const old = menu.items;
        disconnectItems(allocator, menu);
        allocator.free(old);
    }
    try connectItems(allocator, menu, items);
}

/// C current_item.
pub fn currentItem(menu: *const Menu) ?*Item {
    if (menu.items.len == 0) return null;
    return menu.curitem;
}

/// C set_current_item: make an item of this menu current, clearing the
/// pattern and scrolling it into view.
pub fn setCurrentItem(menu: *Menu, item: *Item) Error!void {
    if (item.imenu != menu) return error.BadArgument;
    if (item == menu.curitem) return;
    resetPattern(menu);
    adjustCurrentItem(menu, menu.toprow, item);
}

// ---------------------------------------------------------------------------
// Menu options
// ---------------------------------------------------------------------------

/// C menu_opts.
pub fn menuOpts(menu: *const Menu) MenuOptions {
    return ALL_MENU_OPTS & menu.opt;
}

/// C set_menu_opts: replace the options, relaid out when the orientation
/// changes. Rejected while posted.
pub fn setMenuOpts(menu: *Menu, opts: MenuOptions) Error!void {
    if (menu.posted) return error.Posted;
    const next = opts & ALL_MENU_OPTS;
    const rowmajor_changed = (next & O_ROWMAJOR) != (menu.opt & O_ROWMAJOR);
    const noncyclic_changed = (next & O_NONCYCLIC) != (menu.opt & O_NONCYCLIC);
    const showdesc_changed = (next & O_SHOWDESC) != (menu.opt & O_SHOWDESC);
    menu.opt = next;

    if (rowmajor_changed and menu.items.len != 0) {
        menu.toprow = 0;
        menu.curitem = menu.items[0];
        applyFormat(menu, menu.frows, menu.fcols);
    } else {
        if (noncyclic_changed) linkItems(menu);
        if (showdesc_changed) calculateItemLengthAndWidth(menu);
    }

    if (next & O_ONEVALUE != 0) {
        for (menu.items) |item| item.value = false;
    }
}

/// C menu_opts_on.
pub fn menuOptsOn(menu: *Menu, opts: MenuOptions) Error!void {
    return setMenuOpts(menu, menu.opt | (opts & ALL_MENU_OPTS));
}

/// C menu_opts_off.
pub fn menuOptsOff(menu: *Menu, opts: MenuOptions) Error!void {
    return setMenuOpts(menu, menu.opt & ~(opts & ALL_MENU_OPTS));
}

/// C menu_mark: the current-item mark string (empty when there is none).
pub fn menuMark(menu: *const Menu) [:0]const u8 {
    return menu.mark;
}

/// C set_menu_mark: replace the mark with an owned copy. An empty or
/// non-printable mark clears it. A posted menu only accepts a mark of the
/// current length; otherwise the geometry is recalculated.
pub fn setMenuMark(allocator: std.mem.Allocator, menu: *Menu, mark: []const u8) !void {
    const printable = mark.len != 0 and isPrintable(mark);
    const len: usize = if (printable) mark.len else 0;
    if (menu.posted and menu.mark.len != len) return error.BadArgument;

    var new_mark: [:0]const u8 = "";
    if (len != 0) new_mark = try allocator.dupeSentinel(u8, mark, 0);

    if (menu.mark_allocated) allocator.free(menu.mark);
    menu.mark = new_mark;
    menu.mark_allocated = len != 0;

    if (menu.posted) {
        drawMenu(menu);
    } else {
        calculateItemLengthAndWidth(menu);
    }
}

/// C menu_pad: the name/description separator character.
pub fn menuPad(menu: *const Menu) i32 {
    return menu.pad;
}

/// C set_menu_pad: set the separator, which must be printable; a posted menu
/// is redrawn.
pub fn setMenuPad(menu: *Menu, pad: i32) Error!void {
    const byte: u8 = @truncate(@as(u32, @bitCast(pad)));
    if (!std.ascii.isPrint(byte)) return error.BadArgument;
    menu.pad = byte;
    if (menu.posted) drawMenu(menu);
}

fn validAttribute(value: attr.chtype) bool {
    return value == attr.A_NORMAL or (value & attr.A_ATTRIBUTES) == value;
}

/// C menu_fore: attribute for the current or selected items.
pub fn menuFore(menu: *const Menu) attr.chtype {
    return menu.fore;
}

/// C set_menu_fore: replace the selection attribute and redraw a posted menu.
pub fn setMenuFore(menu: *Menu, value: attr.chtype) Error!void {
    if (!validAttribute(value)) return error.BadArgument;
    if (menu.fore == value) return;
    menu.fore = value;
    if (menu.posted) drawMenu(menu);
}

/// C menu_back: attribute for selectable but unselected items.
pub fn menuBack(menu: *const Menu) attr.chtype {
    return menu.back;
}

/// C set_menu_back: replace the non-selection attribute and redraw a posted
/// menu.
pub fn setMenuBack(menu: *Menu, value: attr.chtype) Error!void {
    if (!validAttribute(value)) return error.BadArgument;
    if (menu.back == value) return;
    menu.back = value;
    if (menu.posted) drawMenu(menu);
}

/// C menu_grey: attribute for non-selectable items.
pub fn menuGrey(menu: *const Menu) attr.chtype {
    return menu.grey;
}

/// C set_menu_grey: replace the inactive attribute and redraw a posted menu.
pub fn setMenuGrey(menu: *Menu, value: attr.chtype) Error!void {
    if (!validAttribute(value)) return error.BadArgument;
    if (menu.grey == value) return;
    menu.grey = value;
    if (menu.posted) drawMenu(menu);
}

// ---------------------------------------------------------------------------
// Hooks, user pointers and windows
// ---------------------------------------------------------------------------

/// C menu_init: the hook called around posting and top-row changes.
pub fn menuInit(menu: *const Menu) ?MenuHook {
    return menu.menuinit;
}

/// C set_menu_init.
pub fn setMenuInit(menu: *Menu, hook: ?MenuHook) void {
    menu.menuinit = hook;
}

/// C menu_term: the hook called around unposting and top-row changes.
pub fn menuTerm(menu: *const Menu) ?MenuHook {
    return menu.menuterm;
}

/// C set_menu_term.
pub fn setMenuTerm(menu: *Menu, hook: ?MenuHook) void {
    menu.menuterm = hook;
}

/// C item_init: the hook called around posting and item changes.
pub fn itemInit(menu: *const Menu) ?MenuHook {
    return menu.iteminit;
}

/// C set_item_init.
pub fn setItemInit(menu: *Menu, hook: ?MenuHook) void {
    menu.iteminit = hook;
}

/// C item_term: the hook called around unposting and item changes.
pub fn itemTerm(menu: *const Menu) ?MenuHook {
    return menu.itemterm;
}

/// C set_item_term.
pub fn setItemTerm(menu: *Menu, hook: ?MenuHook) void {
    menu.itemterm = hook;
}

/// C menu_userptr: the application pointer stored on the menu.
pub fn menuUserptr(menu: *const Menu) ?*anyopaque {
    return menu.userptr;
}

/// C set_menu_userptr.
pub fn setMenuUserptr(menu: *Menu, ptr: ?*anyopaque) void {
    menu.userptr = ptr;
}

/// C item_userptr: the application pointer stored on the item.
pub fn itemUserptr(item: *const Item) ?*anyopaque {
    return item.userptr;
}

/// C set_item_userptr.
pub fn setItemUserptr(item: *Item, ptr: ?*anyopaque) void {
    item.userptr = ptr;
}

/// C item_visible: whether the item is inside a posted menu's visible rows.
pub fn itemVisible(item: *const Item) bool {
    const menu = item.imenu orelse return false;
    if (!menu.posted) return false;
    const y: i32 = item.y;
    return y >= menu.toprow and y < @as(i32, menu.toprow) + @as(i32, menu.arows);
}

/// C menu_win: the application window, or null when none was set.
pub fn menuWin(menu: *const Menu) ?*window.Window {
    return menu.userwin;
}

/// C menu_sub: the application subwindow, falling back to the window.
pub fn menuSub(menu: *const Menu) ?*window.Window {
    return menu.usersub orelse menu.userwin;
}

/// C set_menu_win: store the application window. Rejected while posted.
pub fn setMenuWin(menu: *Menu, win: ?*window.Window) Error!void {
    if (menu.posted) return error.Posted;
    menu.userwin = win;
}

/// C set_menu_sub: store the application subwindow. Rejected while posted.
pub fn setMenuSub(menu: *Menu, win: ?*window.Window) Error!void {
    if (menu.posted) return error.Posted;
    menu.usersub = win;
}

// ---------------------------------------------------------------------------
// Top row
// ---------------------------------------------------------------------------

/// C top_row: the first visible row, or null when no items are connected.
pub fn topRow(menu: *const Menu) ?i32 {
    if (menu.items.len == 0) return null;
    return menu.toprow;
}

/// C set_top_row: scroll so `row` is the top row and its first item current.
pub fn setTopRow(menu: *Menu, row: i32) Error!void {
    if (menu.items.len == 0) return error.NotConnected;
    const max_row: i32 = @as(i32, menu.rows) - @as(i32, menu.arows);
    if (row < 0 or row > max_row) return error.BadArgument;
    if (row == menu.toprow) return;
    const index: usize = @intCast(if (menu.opt & O_ROWMAJOR != 0) row * menu.cols else row);
    resetPattern(menu);
    newTopRowAndCurrentItem(menu, @intCast(row), menu.items[index]);
}

// ---------------------------------------------------------------------------
// Format, spacing and scaling
// ---------------------------------------------------------------------------

/// C _nc_Calculate_Item_Length_and_Width: the display height of the visible
/// rows and the width of one item and of the whole menu.
fn calculateItemLengthAndWidth(menu: *Menu) void {
    const spc_rows: i32 = menu.spc_rows;
    const arows: i32 = menu.arows;
    menu.height = @intCast(1 + spc_rows * (arows - 1));

    var l: i32 = @as(i32, menu.namelen) + @as(i32, @intCast(menu.mark.len));
    if (menu.opt & O_SHOWDESC != 0 and menu.desclen > 0) {
        l += @as(i32, menu.desclen) + @as(i32, menu.spc_desc);
    }
    menu.itemlen = @intCast(l);

    var width: i32 = l * @as(i32, menu.cols);
    width += (@as(i32, menu.cols) - 1) * @as(i32, menu.spc_cols);
    menu.width = @intCast(width);
}

/// C set_menu_format's connected-menu branch: recompute rows, cols and arows
/// from the item count and requested format, then relink and rescale.
fn applyFormat(menu: *Menu, rows: i32, cols: i32) void {
    const n: i32 = @intCast(menu.items.len);
    const total_rows: i32 = @divTrunc(n - 1, cols) + 1;
    const total_cols: i32 = if (menu.opt & O_ROWMAJOR != 0)
        @min(n, cols)
    else
        @divTrunc(n - 1, total_rows) + 1;

    menu.rows = @intCast(total_rows);
    menu.cols = @intCast(total_cols);
    menu.arows = @intCast(@min(total_rows, rows));
    menu.toprow = 0;
    menu.curitem = menu.items[0];
    calculateItemLengthAndWidth(menu);
    linkItems(menu);
}

/// C set_menu_format: set the maximum rows and columns shown at once. Zero
/// keeps the current value of each.
pub fn setMenuFormat(menu: *Menu, rows_in: i32, cols_in: i32) Error!void {
    if (rows_in < 0 or cols_in < 0) return error.BadArgument;
    if (rows_in > std.math.maxInt(i16) or cols_in > std.math.maxInt(i16)) {
        return error.BadArgument;
    }
    if (menu.posted) return error.Posted;
    if (menu.items.len == 0) return error.NotConnected;

    var rows = rows_in;
    var cols = cols_in;
    if (rows == 0) rows = menu.frows;
    if (cols == 0) cols = menu.fcols;

    resetPattern(menu);
    menu.frows = @intCast(rows);
    menu.fcols = @intCast(cols);
    applyFormat(menu, rows, cols);
}

/// C menu_format.
pub fn menuFormat(menu: *const Menu, rows: ?*i32, cols: ?*i32) void {
    if (rows) |value| value.* = menu.frows;
    if (cols) |value| value.* = menu.fcols;
}

/// C set_menu_spacing: set the description, column and row spacing. Zero
/// becomes one, like C.
pub fn setMenuSpacing(menu: *Menu, desc: i32, rows: i32, cols: i32) Error!void {
    if (menu.posted) return error.Posted;
    if (desc < 0 or desc > MAX_SPC_DESC or
        rows < 0 or rows > MAX_SPC_ROWS or
        cols < 0 or cols > MAX_SPC_COLS)
    {
        return error.BadArgument;
    }
    menu.spc_desc = @intCast(if (desc != 0) desc else 1);
    menu.spc_rows = @intCast(if (rows != 0) rows else 1);
    menu.spc_cols = @intCast(if (cols != 0) cols else 1);
    calculateItemLengthAndWidth(menu);
}

/// C menu_spacing.
pub fn menuSpacing(menu: *const Menu, desc: ?*i32, rows: ?*i32, cols: ?*i32) void {
    if (desc) |value| value.* = menu.spc_desc;
    if (rows) |value| value.* = menu.spc_rows;
    if (cols) |value| value.* = menu.spc_cols;
}

/// C scale_menu: the minimum window size for the menu's display.
pub fn scaleMenu(menu: *const Menu, rows: ?*i32, cols: ?*i32) Error!void {
    if (menu.items.len == 0) return error.NotConnected;
    if (rows) |value| value.* = menu.height;
    if (cols) |value| value.* = menu.width;
}

/// C _nc_Link_Items: set each item's grid position and four neighbors.
fn linkItems(menu: *Menu) void {
    if (menu.items.len == 0) return;
    const n = menu.items.len;
    const rows: usize = @intCast(menu.rows);
    const cols: usize = @intCast(menu.cols);
    const cycle = menu.opt & O_NONCYCLIC == 0;

    if (menu.opt & O_ROWMAJOR != 0) {
        var col: usize = 0;
        var row: usize = 0;
        for (menu.items, 0..) |item, i| {
            const last_in_row = row * cols + (cols - 1);
            item.left = if (col != 0)
                menu.items[i - 1]
            else if (cycle)
                menu.items[if (last_in_row >= n) n - 1 else last_in_row]
            else
                null;

            item.right = if (col < cols - 1 and i + 1 < n)
                menu.items[i + 1]
            else if (cycle)
                menu.items[row * cols]
            else
                null;

            const last_in_column = (rows - 1) * cols + col;
            item.up = if (row != 0)
                menu.items[i - cols]
            else if (cycle)
                menu.items[if (last_in_column >= n) n - 1 else last_in_column]
            else
                null;

            item.down = if (i + cols < n)
                menu.items[i + cols]
            else if (cycle)
                menu.items[if (row + 1 < rows) n - 1 else col]
            else
                null;

            item.x = @intCast(col);
            item.y = @intCast(row);
            col += 1;
            if (col == cols) {
                row += 1;
                col = 0;
            }
        }
    } else {
        const number_of_rows = rows;
        var row: usize = 0;
        var col: usize = 0;
        for (0..n) |_| {
            const i = col * number_of_rows + row;
            const item = menu.items[i];
            const last_in_column = (cols - 1) * number_of_rows + row;
            item.left = if (col != 0)
                menu.items[i - number_of_rows]
            else if (cycle)
                menu.items[if (last_in_column >= n) last_in_column - number_of_rows else last_in_column]
            else
                null;

            item.right = if (i + number_of_rows < n)
                menu.items[i + number_of_rows]
            else if (cycle)
                menu.items[row]
            else
                null;

            const last_in_row = col * number_of_rows + (number_of_rows - 1);
            item.up = if (row != 0)
                menu.items[i - 1]
            else if (cycle)
                menu.items[if (last_in_row >= n) n - 1 else last_in_row]
            else
                null;

            item.down = if (row < number_of_rows - 1)
                menu.items[if (i + 1 < n) i + 1 else (col - 1) * number_of_rows + row + 1]
            else if (cycle)
                menu.items[col * number_of_rows]
            else
                null;

            item.x = @intCast(col);
            item.y = @intCast(row);
            row += 1;
            if (row == number_of_rows) {
                col += 1;
                row = 0;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Pattern matching
// ---------------------------------------------------------------------------

/// menu.priv.h Reset_Pattern.
fn resetPattern(menu: *Menu) void {
    menu.pindex = 0;
    if (menu.pattern.len != 0) menu.pattern[0] = 0;
}

/// The current NUL-free prefix of the match buffer.
fn patternString(menu: *const Menu) []const u8 {
    if (menu.pattern.len == 0) return "";
    return menu.pattern[0..@intCast(menu.pindex)];
}

/// C menu_pattern: the NUL-terminated match buffer (empty when none is set).
pub fn menuPattern(menu: *const Menu) [:0]const u8 {
    if (menu.pattern.len == 0) return "";
    return menu.pattern[0..@intCast(menu.pindex) :0];
}

/// menu.priv.h Add_Character_To_Pattern.
fn addCharacterToPattern(menu: *Menu, ch: u8) void {
    menu.pattern[@intCast(menu.pindex)] = ch;
    menu.pindex += 1;
    menu.pattern[@intCast(menu.pindex)] = 0;
}

/// menu.priv.h Remove_Character_From_Pattern.
fn removeCharacterFromPattern(menu: *Menu) void {
    menu.pindex -= 1;
    menu.pattern[@intCast(menu.pindex)] = 0;
}

/// m_driver.c Is_Sub_String: whether `part` is a prefix of `string`. Unlike
/// C's case-sensitive loop, every matched byte advances both pointers.
fn isSubString(ignore_case: bool, part: []const u8, string: []const u8) bool {
    var i: usize = 0;
    while (i < string.len and i < part.len) : (i += 1) {
        if (ignore_case) {
            if (std.ascii.toUpper(string[i]) != std.ascii.toUpper(part[i])) break;
        } else if (string[i] != part[i]) break;
    }
    return i == part.len;
}

/// C _nc_Match_Next_Character_In_Item_Name: a printable `ch` extends the
/// pattern and searches from the current item, NUL searches the next match,
/// BS the previous one. On success `item` is the matching item.
fn matchNextCharacterInItemName(menu: *Menu, ch: i32, item: **Item) Error!void {
    const n: i32 = @intCast(menu.items.len);
    var idx: i32 = item.*.index;
    var found = false;
    var passed = false;

    if (ch != 0 and ch != BS) {
        if (@as(i32, menu.pindex) + 1 > @as(i32, menu.namelen)) return error.NoMatch;
        addCharacterToPattern(menu, @intCast(ch));
        idx -= 1;
        if (idx < 0) idx = n - 1;
    }

    const last = idx;
    while (true) {
        if (ch == BS) {
            idx -= 1;
            if (idx < 0) idx = n - 1;
        } else {
            idx += 1;
            if (idx >= n) idx = 0;
        }
        const candidate = menu.items[@intCast(idx)];
        if (isSubString(menu.opt & O_IGNORECASE != 0, patternString(menu), candidate.name)) {
            found = true;
        } else {
            passed = true;
        }
        if (found or idx == last) break;
    }

    if (found) {
        if (!(idx == item.*.index and passed)) {
            item.* = menu.items[@intCast(idx)];
            return;
        }
    } else if (ch != 0 and ch != BS and menu.pindex > 0) {
        removeCharacterFromPattern(menu);
    }
    return error.NoMatch;
}

/// C set_menu_pattern: set the match pattern and move to the first matching
/// item. E_NOT_CONNECTED without items, E_NO_MATCH when the pattern fails.
pub fn setMenuPattern(menu: *Menu, pattern: []const u8) Error!void {
    if (menu.items.len == 0) return error.NotConnected;
    resetPattern(menu);
    if (pattern.len == 0) {
        positionCursor(menu);
        return;
    }

    const matchpos = menu.toprow;
    var matchitem = menu.curitem orelse return error.BadState;
    for (pattern) |ch| {
        if (!std.ascii.isPrint(ch)) {
            resetPattern(menu);
            positionCursor(menu);
            return error.NoMatch;
        }
        matchNextCharacterInItemName(menu, ch, &matchitem) catch {
            resetPattern(menu);
            positionCursor(menu);
            return error.NoMatch;
        };
    }
    adjustCurrentItem(menu, matchpos, matchitem);
}

// ---------------------------------------------------------------------------
// Posting and drawing
// ---------------------------------------------------------------------------

/// Clear the menu's rectangle in a window, widening each row's dirty range.
/// C does this with werase under a background set to the menu attributes;
/// `attrs` is what every cleared cell carries (menu.back while drawing,
/// A_NORMAL when unposting).
fn clearRegion(menu: *const Menu, win: *window.Window, attrs: attr.chtype) void {
    if (menu.height <= 0 or menu.width <= 0) return;
    const rows = @min(win.height(), @as(usize, @intCast(menu.height)));
    const cols = @min(win.width(), @as(usize, @intCast(menu.width)));
    var blank = line.blankCell();
    blank.attr = attrs & attr.A_ATTRIBUTES;
    for (0..rows) |y| {
        const row = &win.line[y];
        for (0..cols) |x| row.text[x] = blank;
        addch.changedRange(row, 0, @intCast(cols - 1));
    }
}

/// Add one byte carrying `attrs`, ignoring add errors like C, which discards
/// the return of waddch and waddnstr.
fn addAttrCh(win: *window.Window, ch: u8, attrs: attr.chtype) void {
    addch.waddch(win, @as(attr.chtype, ch) | (attrs & attr.A_ATTRIBUTES)) catch {};
}

/// Add a byte string carrying `attrs`.
fn addAttrStr(win: *window.Window, text: []const u8, attrs: attr.chtype) void {
    for (text) |ch| addAttrCh(win, ch, attrs);
}

/// C _nc_Post_Item: draw the mark, the padded name and the optional
/// description at the window cursor, with the selection (fore), non-selection
/// (back) and inactive (grey) attributes applied as C does.
fn postItem(menu: *const Menu, item: *Item, win: *window.Window) void {
    const item_y: i32 = win.cury;
    const item_x: i32 = win.curx;
    var count: i32 = 0;
    const marklen: i32 = @intCast(menu.mark.len);

    const is_current = if (menu.curitem) |cur| cur == item else false;
    const selectable = item.opt & O_SELECTABLE != 0;

    // The marker area uses the background attribute. In a multi-valued menu
    // a selected marker that is not the current one uses fore too, as C does
    // with wattron: the marker keeps the background bits and gains fore.
    if (item.value or is_current) {
        if (marklen > 0) {
            const mark_attrs = if (menu.opt & O_ONEVALUE == 0 and item.value and !is_current)
                menu.back | menu.fore
            else
                menu.back;
            addAttrStr(win, menu.mark, mark_attrs);
        }
    } else {
        var i: i32 = marklen;
        while (i > 0) : (i -= 1) addAttrCh(win, ' ', menu.back);
    }
    count += marklen;

    // Inactive items are grey, the current or selected ones fore, the rest
    // back. The name padding and the description share the attribute.
    const text_attrs = if (!selectable)
        menu.grey
    else if (item.value or is_current)
        menu.fore
    else
        menu.back;

    addAttrStr(win, item.name, text_attrs);
    var pad = @as(i32, menu.namelen) - @as(i32, textWidth(item.name));
    while (pad > 0) : (pad -= 1) addAttrCh(win, ' ', text_attrs);
    count += menu.namelen;

    if (menu.opt & O_SHOWDESC != 0 and menu.desclen > 0) {
        const middle: i32 = @divTrunc(menu.spc_desc, 2);
        var sep_y: i32 = -1;
        var sep_x: i32 = -1;
        var i: i32 = 0;
        while (i < menu.spc_desc) : (i += 1) {
            if (i == middle) {
                addAttrCh(win, menu.pad, text_attrs);
                sep_y = win.cury;
                sep_x = win.curx;
            } else {
                addAttrCh(win, ' ', text_attrs);
            }
        }
        addAttrStr(win, item.description, text_attrs);
        var rest = @as(i32, menu.desclen) - @as(i32, textWidth(item.description));
        while (rest > 0) : (rest -= 1) addAttrCh(win, ' ', text_attrs);
        count += menu.desclen + menu.spc_desc;

        // With multiple spacing rows, blank the gap below the item and repeat
        // the description separator pad under it, both with the background
        // attribute (C switches from grey/fore to back here).
        if (menu.spc_rows > 1) {
            const save_y = win.cury;
            const save_x = win.curx;
            const win_height: i32 = @intCast(win.height());
            var j: i32 = 1;
            while (j < menu.spc_rows) : (j += 1) {
                if (item_y + j < win_height) {
                    ops.wmove(win, item_y + j, item_x) catch {};
                    var k: i32 = 0;
                    while (k < count) : (k += 1) addAttrCh(win, ' ', menu.back);
                }
                if (sep_y >= 0 and sep_x > 0 and sep_y + j < win_height) {
                    ops.wmove(win, sep_y + j, sep_x - 1) catch {};
                    addAttrCh(win, menu.pad, menu.back);
                }
            }
            ops.wmove(win, save_y, save_x) catch {};
        }
    }
}

/// C _nc_Draw_Menu: erase the menu rectangle and draw the linked item grid.
fn drawMenu(menu: *Menu) void {
    const win = menu.win orelse return;
    if (menu.items.len == 0) return;
    // C sets the window background to menu->back before werase.
    clearRegion(menu, win, menu.back);

    var item: ?*Item = menu.items[0];
    const lastvert: ?*Item = if (menu.opt & O_NONCYCLIC != 0) null else item;
    var y: i32 = 0;

    while (true) {
        ops.wmove(win, y, 0) catch return;

        var hitem: ?*Item = item;
        const lasthor: ?*Item = if (menu.opt & O_NONCYCLIC != 0) null else hitem;
        while (true) {
            postItem(menu, hitem.?, win);
            hitem = hitem.?.right;

            const more = hitem != null and hitem != lasthor;
            if (more) {
                const cy: i32 = win.cury;
                const cx: i32 = win.curx;
                var j: i32 = 0;
                while (j < menu.spc_rows) : (j += 1) {
                    ops.wmove(win, cy + j, cx) catch {};
                    var i: i32 = 0;
                    while (i < menu.spc_cols) : (i += 1) addAttrCh(win, ' ', menu.back);
                }
                ops.wmove(win, cy, cx + menu.spc_cols) catch {};
            }
            if (!more) break;
        }

        item = item.?.down;
        y += menu.spc_rows;
        if (item == null or item == lastvert) break;
    }
    positionCursor(menu);
}

/// C pos_menu_cursor: put the window cursor on the current item, offset by
/// the pattern when O_SHOWMATCH is set.
fn positionCursor(menu: *const Menu) void {
    const win = menu.win orelse return;
    const item = menu.curitem orelse return;
    var x: i32 = @as(i32, item.x) * (@as(i32, menu.spc_cols) + @as(i32, menu.itemlen));
    const y: i32 = (@as(i32, item.y) - @as(i32, menu.toprow)) * @as(i32, menu.spc_rows);
    if (menu.opt & O_SHOWMATCH != 0 and menu.pindex > 0) {
        x += @as(i32, menu.pindex) + @as(i32, @intCast(menu.mark.len)) - 1;
    }
    ops.wmove(win, y, x) catch {};
}

/// C post_menu: draw the menu into `win` and remember it for later redraws.
/// The window must stay alive until unpostMenu.
pub fn postMenu(menu: *Menu, win: *window.Window) Error!void {
    if (menu.posted) return error.Posted;
    if (menu.items.len == 0) return error.NotConnected;

    if (menu.opt & O_ONEVALUE == 0) {
        for (menu.items) |item| item.value = false;
    }
    menu.win = win;
    menu.posted = true;
    drawMenu(menu);
}

/// C unpost_menu: clear the menu rectangle from its window and detach.
pub fn unpostMenu(menu: *Menu) Error!void {
    if (!menu.posted) return error.NotPosted;
    if (menu.win) |win| {
        clearRegion(menu, win, attr.A_NORMAL);
        ops.wmove(win, 0, 0) catch {};
    }
    menu.win = null;
    menu.posted = false;
}

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

/// C _nc_New_TopRow_and_CurrentItem without hooks: clamp the top row to the
/// scrollable range, store the current item and redraw a posted menu.
fn newTopRowAndCurrentItem(menu: *Menu, new_toprow: i16, new_current: *Item) void {
    const room: i32 = @as(i32, menu.rows) - @as(i32, menu.frows);
    menu.toprow = if (room >= 0) @intCast(@min(room, @as(i32, new_toprow))) else 0;
    menu.curitem = new_current;
    if (menu.posted) drawMenu(menu);
}

/// menu.priv.h Adjust_Current_Item: scroll the item into view.
fn adjustCurrentItem(menu: *Menu, row_in: i16, item: *Item) void {
    var row: i32 = row_in;
    const item_y: i32 = item.y;
    if (item_y < row) row = item_y;
    if (item_y >= row + @as(i32, menu.arows)) {
        row = if (item_y < @as(i32, menu.rows) - row)
            item_y
        else
            @as(i32, menu.rows) - @as(i32, menu.arows);
    }
    newTopRowAndCurrentItem(menu, @intCast(row), item);
}

/// m_driver.c NAVIGATE: follow a neighbor link or deny the request at a
/// boundary.
fn navigate(item: **Item, target: ?*Item) Error!void {
    if (target == null) return error.RequestDenied;
    item.* = target.?;
}

/// C menu_driver: dispatch an item request or a printable pattern character.
pub fn menuDriver(menu: *Menu, c: i32) Error!void {
    if (!menu.posted) return error.NotPosted;
    var item = menu.curitem orelse return error.BadState;
    var my_top_row = menu.toprow;

    if (c > KEY_MAX and c <= MAX_MENU_COMMAND) {
        if (!(c == REQ_BACK_PATTERN or c == REQ_NEXT_MATCH or c == REQ_PREV_MATCH)) {
            resetPattern(menu);
        }
        switch (c) {
            REQ_LEFT_ITEM => try navigate(&item, item.left),
            REQ_RIGHT_ITEM => try navigate(&item, item.right),
            REQ_UP_ITEM => try navigate(&item, item.up),
            REQ_DOWN_ITEM => try navigate(&item, item.down),
            REQ_SCR_ULINE => {
                if (my_top_row == 0 or item.up == null) return error.RequestDenied;
                my_top_row -= 1;
                item = item.up.?;
            },
            REQ_SCR_DLINE => {
                if (my_top_row + menu.arows >= menu.rows or item.down == null) {
                    return error.RequestDenied;
                }
                my_top_row += 1;
                item = item.down.?;
            },
            REQ_SCR_DPAGE => {
                var rdiff: i32 = @as(i32, menu.rows) - (@as(i32, menu.arows) + my_top_row);
                if (rdiff > menu.arows) rdiff = menu.arows;
                if (rdiff <= 0) return error.RequestDenied;
                my_top_row += @intCast(rdiff);
                while (rdiff > 0 and item.down != null) : (rdiff -= 1) item = item.down.?;
            },
            REQ_SCR_UPAGE => {
                var rdiff: i32 = @min(@as(i32, menu.arows), @as(i32, my_top_row));
                if (rdiff <= 0) return error.RequestDenied;
                my_top_row -= @intCast(rdiff);
                while (rdiff > 0 and item.up != null) : (rdiff -= 1) item = item.up.?;
            },
            REQ_FIRST_ITEM => item = menu.items[0],
            REQ_LAST_ITEM => item = menu.items[menu.items.len - 1],
            REQ_NEXT_ITEM => {
                if (@as(usize, @intCast(item.index)) + 1 >= menu.items.len) {
                    if (menu.opt & O_NONCYCLIC != 0) return error.RequestDenied;
                    item = menu.items[0];
                } else {
                    item = menu.items[@intCast(item.index + 1)];
                }
            },
            REQ_PREV_ITEM => {
                if (item.index <= 0) {
                    if (menu.opt & O_NONCYCLIC != 0) return error.RequestDenied;
                    item = menu.items[menu.items.len - 1];
                } else {
                    item = menu.items[@intCast(item.index - 1)];
                }
            },
            REQ_TOGGLE_ITEM => {
                if (menu.opt & O_ONEVALUE != 0) return error.RequestDenied;
                if (item.opt & O_SELECTABLE == 0) return error.NotSelectable;
                item.value = !item.value;
            },
            REQ_CLEAR_PATTERN => {},
            REQ_BACK_PATTERN => {
                if (menu.pindex <= 0) return error.RequestDenied;
                removeCharacterFromPattern(menu);
                positionCursor(menu);
            },
            REQ_NEXT_MATCH => {
                if (patternString(menu).len != 0) {
                    try matchNextCharacterInItemName(menu, 0, &item);
                } else if (@as(usize, @intCast(item.index)) + 1 < menu.items.len) {
                    item = menu.items[@intCast(item.index + 1)];
                } else if (menu.opt & O_NONCYCLIC != 0) {
                    return error.RequestDenied;
                } else {
                    item = menu.items[0];
                }
            },
            REQ_PREV_MATCH => {
                if (patternString(menu).len != 0) {
                    try matchNextCharacterInItemName(menu, BS, &item);
                } else if (item.index > 0) {
                    item = menu.items[@intCast(item.index - 1)];
                } else if (menu.opt & O_NONCYCLIC != 0) {
                    return error.RequestDenied;
                } else {
                    item = menu.items[menu.items.len - 1];
                }
            },
            else => return error.UnknownCommand,
        }
    } else if (c >= 0 and c <= 0xff and std.ascii.isPrint(@intCast(c))) {
        try matchNextCharacterInItemName(menu, c, &item);
    } else {
        return error.UnknownCommand;
    }

    const item_y: i32 = item.y;
    if (item_y < my_top_row) {
        my_top_row = item.y;
    } else if (item_y >= @as(i32, my_top_row) + @as(i32, menu.arows)) {
        my_top_row = @intCast(item_y - @as(i32, menu.arows) + 1);
    }
    newTopRowAndCurrentItem(menu, my_top_row, item);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    items: []*Item,
    menu: *Menu,

    fn deinit(self: Fixture, allocator: std.mem.Allocator) void {
        freeMenu(allocator, self.menu) catch unreachable;
        for (self.items) |item| freeItem(allocator, item) catch unreachable;
        allocator.free(self.items);
    }
};

/// Build `names.len` items with the given (or empty) descriptions, connect
/// them to a menu, and return both the item array and the menu.
fn fixture(
    allocator: std.mem.Allocator,
    names: []const []const u8,
    descriptions: []const []const u8,
) !Fixture {
    const items = try allocator.alloc(*Item, names.len);
    errdefer allocator.free(items);
    var made: usize = 0;
    errdefer for (items[0..made]) |item| freeItem(allocator, item) catch {};
    for (names, 0..) |name, i| {
        const desc = if (i < descriptions.len) descriptions[i] else "";
        items[i] = try newItem(allocator, name, desc);
        made += 1;
    }
    const menu = try newMenu(allocator, items);
    return .{ .items = items, .menu = menu };
}

fn rowText(win: *window.Window, y: usize, buf: []u8) []u8 {
    const width = @min(buf.len, win.width());
    for (0..width) |x| {
        const c = win.getCell(y, x) catch unreachable;
        buf[x] = @intCast(c.chars[0]);
    }
    return buf[0..width];
}

fn fillWindow(win: *window.Window, ch: u8) void {
    var c = line.blankCell();
    c.chars[0] = ch;
    for (0..win.height()) |y| {
        for (0..win.width()) |x| {
            win.setCell(y, x, c) catch unreachable;
        }
    }
}

fn expectCellAttr(win: *window.Window, y: usize, x: usize, expected: attr.chtype) !void {
    try testing.expectEqual(expected, (win.getCell(y, x) catch unreachable).attr);
}

test "item and menu lifecycle with zero leaks" {
    const allocator = testing.allocator;

    const item = try newItem(allocator, "alpha", "first");
    try testing.expectEqualStrings("alpha", itemName(item));
    try testing.expectEqualStrings("first", itemDescription(item));
    try testing.expectEqual(@as(?*Menu, null), item.imenu);
    try testing.expectEqual(@as(?i32, null), itemIndex(item));
    try freeItem(allocator, item);

    const f = try fixture(allocator, &.{ "one", "two" }, &.{ "", "second" });
    defer f.deinit(allocator);

    try testing.expectEqual(@as(i32, 2), f.menu.itemCount());
    try testing.expectEqual(f.items[0], f.menu.curitem.?);
    try testing.expectEqual(@as(?i32, 0), itemIndex(f.items[0]));
    try testing.expectEqual(@as(?i32, 1), itemIndex(f.items[1]));
    try testing.expectEqual(f.menu, f.items[1].imenu.?);
    // The menu owns a copy of the pointer array, not the caller's array.
    try testing.expect(f.menu.items.ptr != f.items.ptr);
    // A connected item cannot be freed; the menu must release it first.
    try testing.expectError(error.Connected, freeItem(allocator, f.items[0]));
}

test "newItem rejects bad names and drops bad descriptions" {
    const allocator = testing.allocator;
    try testing.expectError(error.BadArgument, newItem(allocator, "", ""));
    try testing.expectError(error.BadArgument, newItem(allocator, "bad\x01", ""));

    const item = try newItem(allocator, "ok", "bad\x01desc");
    defer freeItem(allocator, item) catch unreachable;
    // C silently drops a non-printable description.
    try testing.expectEqualStrings("", itemDescription(item));
}

test "newMenu rejects an item already connected to another menu" {
    const allocator = testing.allocator;
    const f = try fixture(allocator, &.{"one"}, &.{});
    defer f.deinit(allocator);

    const other = [_]*Item{f.items[0]};
    try testing.expectError(error.Connected, newMenu(allocator, &other));
    // The failed attempt left the existing connection intact.
    try testing.expectEqual(f.menu, f.items[0].imenu.?);
}

test "next and prev and first and last with boundary denial" {
    const allocator = testing.allocator;
    const f = try fixture(allocator, &.{ "alpha", "beta", "gamma" }, &.{});
    defer f.deinit(allocator);
    const menu = f.menu;

    const win = try window.create(allocator, 3, 8, 0, 0, 0);
    defer window.destroy(win, allocator);
    try postMenu(menu, win);
    defer unpostMenu(menu) catch {};

    // Default options include O_NONCYCLIC, so boundaries are denied.
    try testing.expect(menuOpts(menu) & O_NONCYCLIC != 0);
    try menuDriver(menu, REQ_DOWN_ITEM);
    try testing.expectEqual(f.items[1], menu.curitem.?);
    try menuDriver(menu, REQ_NEXT_ITEM);
    try testing.expectEqual(f.items[2], menu.curitem.?);
    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_NEXT_ITEM));
    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_DOWN_ITEM));
    try testing.expectEqual(f.items[2], menu.curitem.?);

    try menuDriver(menu, REQ_FIRST_ITEM);
    try testing.expectEqual(f.items[0], menu.curitem.?);
    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_PREV_ITEM));
    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_UP_ITEM));
    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_LEFT_ITEM));
    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_RIGHT_ITEM));

    try menuDriver(menu, REQ_LAST_ITEM);
    try testing.expectEqual(f.items[2], menu.curitem.?);
    try menuDriver(menu, REQ_PREV_ITEM);
    try testing.expectEqual(f.items[1], menu.curitem.?);

    // Turning O_NONCYCLIC off makes the same requests wrap. Options cannot
    // change while posted (C E_POSTED), so repost around the change.
    try unpostMenu(menu);
    try menuOptsOff(menu, O_NONCYCLIC);
    try postMenu(menu, win);

    try menuDriver(menu, REQ_LAST_ITEM);
    try menuDriver(menu, REQ_NEXT_ITEM);
    try testing.expectEqual(f.items[0], menu.curitem.?);
    try menuDriver(menu, REQ_PREV_ITEM);
    try testing.expectEqual(f.items[2], menu.curitem.?);
    try menuDriver(menu, REQ_UP_ITEM);
    try testing.expectEqual(f.items[1], menu.curitem.?);
    try menuDriver(menu, REQ_DOWN_ITEM);
    try testing.expectEqual(f.items[2], menu.curitem.?);
    // A single column cycles left and right onto the item itself.
    try menuDriver(menu, REQ_RIGHT_ITEM);
    try testing.expectEqual(f.items[2], menu.curitem.?);
}

test "scroll requests move the top row and the current item" {
    const allocator = testing.allocator;
    const f = try fixture(
        allocator,
        &.{ "a", "b", "c", "d", "e", "f", "g", "h" },
        &.{},
    );
    defer f.deinit(allocator);
    const menu = f.menu;
    // Two visible rows out of eight.
    try setMenuFormat(menu, 2, 1);

    const win = try window.create(allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, allocator);
    try postMenu(menu, win);
    defer unpostMenu(menu) catch {};

    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_SCR_ULINE));
    try menuDriver(menu, REQ_SCR_DLINE);
    try testing.expectEqual(@as(i16, 1), menu.toprow);
    try testing.expectEqual(f.items[1], menu.curitem.?);
    try menuDriver(menu, REQ_SCR_ULINE);
    try testing.expectEqual(@as(i16, 0), menu.toprow);
    try testing.expectEqual(f.items[0], menu.curitem.?);

    // A page is clamped to the number of visible rows.
    try menuDriver(menu, REQ_SCR_DPAGE);
    try testing.expectEqual(@as(i16, 2), menu.toprow);
    try testing.expectEqual(f.items[2], menu.curitem.?);
    try menuDriver(menu, REQ_SCR_UPAGE);
    try testing.expectEqual(@as(i16, 0), menu.toprow);
    try testing.expectEqual(f.items[0], menu.curitem.?);

    // Three pages down reach the last scrollable top row, then DLINE denies.
    try menuDriver(menu, REQ_SCR_DPAGE);
    try menuDriver(menu, REQ_SCR_DPAGE);
    try menuDriver(menu, REQ_SCR_DPAGE);
    try testing.expectEqual(@as(i16, 6), menu.toprow);
    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_SCR_DLINE));
}

test "toggle flips the item value, denied for onevalue and unselectable" {
    const allocator = testing.allocator;
    const f = try fixture(allocator, &.{ "alpha", "beta" }, &.{});
    defer f.deinit(allocator);
    const menu = f.menu;

    const win = try window.create(allocator, 2, 8, 0, 0, 0);
    defer window.destroy(win, allocator);
    try postMenu(menu, win);
    defer unpostMenu(menu) catch {};

    // O_ONEVALUE is on by default: C denies the toggle.
    try testing.expectError(error.RequestDenied, menuDriver(menu, REQ_TOGGLE_ITEM));
    try testing.expect(!itemValue(f.items[0]));

    try unpostMenu(menu);
    try menuOptsOff(menu, O_ONEVALUE);
    try postMenu(menu, win);

    try menuDriver(menu, REQ_TOGGLE_ITEM);
    try testing.expect(itemValue(f.items[0]));
    try menuDriver(menu, REQ_TOGGLE_ITEM);
    try testing.expect(!itemValue(f.items[0]));

    try itemOptsOff(f.items[0], O_SELECTABLE);
    try testing.expectError(error.NotSelectable, menuDriver(menu, REQ_TOGGLE_ITEM));

    // setItemValue follows the same rules.
    try testing.expectError(error.RequestDenied, setItemValue(f.items[0], true));
    try setItemValue(f.items[1], true);
    try testing.expect(itemValue(f.items[1]));
}

test "pattern search matches prefixes, ignores case, and resets on miss" {
    const allocator = testing.allocator;
    const f = try fixture(allocator, &.{ "alpha", "bravo", "charlie" }, &.{});
    defer f.deinit(allocator);
    const menu = f.menu;

    const win = try window.create(allocator, 3, 8, 0, 0, 0);
    defer window.destroy(win, allocator);
    try postMenu(menu, win);
    defer unpostMenu(menu) catch {};

    // O_IGNORECASE is on by default.
    try setMenuPattern(menu, "BR");
    try testing.expectEqual(f.items[1], menu.curitem.?);
    try testing.expectEqualStrings("BR", menuPattern(menu));

    // A miss returns E_NO_MATCH and clears the pattern.
    try testing.expectError(error.NoMatch, setMenuPattern(menu, "zz"));
    try testing.expectEqualStrings("", menuPattern(menu));

    // Printable keys extend the pattern through the driver.
    try setCurrentItem(menu, f.items[0]);
    try menuDriver(menu, 'c');
    try testing.expectEqual(f.items[2], menu.curitem.?);
    try testing.expectEqualStrings("c", menuPattern(menu));
    try menuDriver(menu, 'h');
    try testing.expectEqualStrings("ch", menuPattern(menu));

    // Backspace removes one character, clear empties the buffer.
    try menuDriver(menu, REQ_BACK_PATTERN);
    try testing.expectEqualStrings("c", menuPattern(menu));
    try menuDriver(menu, REQ_CLEAR_PATTERN);
    try testing.expectEqualStrings("", menuPattern(menu));

    // A non-matching key is E_NO_MATCH and restores the pattern.
    try testing.expectError(error.NoMatch, menuDriver(menu, 'z'));
    try testing.expectEqualStrings("", menuPattern(menu));

    // NEXT_MATCH walks matches without a pattern.
    try setCurrentItem(menu, f.items[0]);
    try menuDriver(menu, REQ_NEXT_MATCH);
    try testing.expectEqual(f.items[1], menu.curitem.?);
}

test "postMenu renders the grid and marks the current item" {
    const allocator = testing.allocator;
    const f = try fixture(
        allocator,
        &.{ "alpha", "beta", "gamma" },
        &.{ "first", "second", "third" },
    );
    defer f.deinit(allocator);

    const win = try window.create(allocator, 3, 13, 0, 0, 0);
    defer window.destroy(win, allocator);
    try postMenu(f.menu, win);
    defer unpostMenu(f.menu) catch {};

    // One mark, a 5-wide name, one separator and a 6-wide description.
    var buf: [13]u8 = undefined;
    try testing.expectEqualStrings("-alpha first ", rowText(win, 0, &buf));
    try testing.expectEqualStrings(" beta  second", rowText(win, 1, &buf));
    try testing.expectEqualStrings(" gamma third ", rowText(win, 2, &buf));
    // The cursor sits on the current item.
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);

    // Moving the current item moves the mark and redraws.
    try menuDriver(f.menu, REQ_NEXT_ITEM);
    try testing.expectEqualStrings(" alpha first ", rowText(win, 0, &buf));
    try testing.expectEqualStrings("-beta  second", rowText(win, 1, &buf));
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);

    // Posting twice is E_POSTED; freeing a posted menu is too.
    try testing.expectError(error.Posted, postMenu(f.menu, win));
    try testing.expectError(error.Posted, freeMenu(allocator, f.menu));
}

test "postMenu applies fore, back and grey to the posted grid" {
    const allocator = testing.allocator;
    const f = try fixture(allocator, &.{ "ab", "cd", "ef" }, &.{});
    defer f.deinit(allocator);
    const menu = f.menu;

    const fore: attr.chtype = attr.A_REVERSE | attr.A_BOLD;
    const back: attr.chtype = attr.A_UNDERLINE;
    const grey: attr.chtype = attr.A_DIM;
    try setMenuFore(menu, fore);
    try setMenuBack(menu, back);
    try setMenuGrey(menu, grey);
    // Multi-valued so a non-current item can hold a selected marker, and an
    // inactive item for the grey attribute.
    try menuOptsOff(menu, O_ONEVALUE);
    try itemOptsOff(f.items[2], O_SELECTABLE);

    const win = try window.create(allocator, 3, 3, 0, 0, 0);
    defer window.destroy(win, allocator);
    try postMenu(menu, win);
    defer unpostMenu(menu) catch {};

    // Posting clears the values, so select item 1 afterwards; the setter
    // redraws the posted menu.
    try setItemValue(f.items[1], true);

    // Row 0 is the current item: marker back, name fore.
    try expectCellAttr(win, 0, 0, back);
    try expectCellAttr(win, 0, 1, fore);
    try expectCellAttr(win, 0, 2, fore);
    // Row 1 is selected but not current: the marker gains fore on top of
    // back and the name is fore.
    try expectCellAttr(win, 1, 0, back | fore);
    try expectCellAttr(win, 1, 1, fore);
    try expectCellAttr(win, 1, 2, fore);
    // Row 2 is inactive: marker back, name grey.
    try expectCellAttr(win, 2, 0, back);
    try expectCellAttr(win, 2, 1, grey);
    try expectCellAttr(win, 2, 2, grey);

    // Moving the current item repaints: row 0 goes back, row 1's marker
    // becomes the current (back) marker while its name stays fore.
    try menuDriver(menu, REQ_NEXT_ITEM);
    try expectCellAttr(win, 0, 0, back);
    try expectCellAttr(win, 0, 1, back);
    try expectCellAttr(win, 1, 0, back);
    try expectCellAttr(win, 1, 1, fore);

    // Attribute setters redraw a posted menu.
    try setMenuFore(menu, attr.A_BLINK);
    try expectCellAttr(win, 1, 1, attr.A_BLINK);
}

test "unpostMenu clears the menu region and keeps the rest" {
    const allocator = testing.allocator;
    const f = try fixture(
        allocator,
        &.{ "alpha", "beta", "gamma" },
        &.{ "first", "second", "third" },
    );
    defer f.deinit(allocator);

    // Bigger than the 3x13 menu so the untouched border is visible.
    const win = try window.create(allocator, 5, 16, 0, 0, 0);
    defer window.destroy(win, allocator);
    fillWindow(win, 'X');
    try postMenu(f.menu, win);

    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("-alpha first XXX", rowText(win, 0, &buf));

    try unpostMenu(f.menu);
    try testing.expect(!f.menu.posted);
    try testing.expectEqual(@as(?*window.Window, null), f.menu.win);
    try testing.expectEqualStrings("             XXX", rowText(win, 0, &buf));
    try testing.expectEqualStrings("             XXX", rowText(win, 1, &buf));
    try testing.expectEqualStrings("             XXX", rowText(win, 2, &buf));
    // Rows and columns outside the menu rectangle are untouched.
    try testing.expectEqualStrings("XXXXXXXXXXXXXXXX", rowText(win, 3, &buf));
    try testing.expectEqualStrings("XXXXXXXXXXXXXXXX", rowText(win, 4, &buf));
    // The window cursor is homed like C's werase.
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);

    try testing.expectError(error.NotPosted, unpostMenu(f.menu));
}

test "scaleMenu reports dimensions derived from the C m_scale logic" {
    const allocator = testing.allocator;
    const f = try fixture(
        allocator,
        &.{ "alpha", "beta", "gamma" },
        &.{ "first", "second", "third" },
    );
    defer f.deinit(allocator);

    // Defaults: frows 16, fcols 1, spc_* 1, mark "-".
    //   rows = 3, cols = 1, arows = min(3, 16) = 3
    //   height = 1 + spc_rows * (arows - 1) = 3
    //   namelen = 5, desclen = 6
    //   itemlen = namelen + marklen + desclen + spc_desc = 5 + 1 + 6 + 1 = 13
    //   width = itemlen * cols + (cols - 1) * spc_cols = 13
    var rows: i32 = 0;
    var cols: i32 = 0;
    try scaleMenu(f.menu, &rows, &cols);
    try testing.expectEqual(@as(i32, 3), rows);
    try testing.expectEqual(@as(i32, 13), cols);

    // O_SHOWDESC off drops the description and its spacing:
    //   itemlen = 5 + 1 = 6, width = 6.
    try menuOptsOff(f.menu, O_SHOWDESC);
    try scaleMenu(f.menu, &rows, &cols);
    try testing.expectEqual(@as(i32, 3), rows);
    try testing.expectEqual(@as(i32, 6), cols);

    // Description spacing 3, column spacing 2, format 2x2:
    //   rows = (3 - 1) / 2 + 1 = 2, cols = min(3, 2) = 2, arows = 2
    //   height = 1 + 2 * (2 - 1) = 3
    //   itemlen = 5 + 1 + 6 + 3 = 15
    //   width = 15 * 2 + (2 - 1) * 2 = 32
    try menuOptsOn(f.menu, O_SHOWDESC);
    try setMenuSpacing(f.menu, 3, 2, 2);
    try setMenuFormat(f.menu, 2, 2);
    try scaleMenu(f.menu, &rows, &cols);
    try testing.expectEqual(@as(i32, 3), rows);
    try testing.expectEqual(@as(i32, 32), cols);

    // The 2x2 format links items into a grid: item 0's right neighbor is 1.
    try testing.expectEqual(f.items[1], f.items[0].right.?);
    try testing.expectEqual(f.items[2], f.items[0].down.?);
}

test "post and scale reject a menu without items" {
    const allocator = testing.allocator;
    const menu = try newMenu(allocator, &.{});
    defer freeMenu(allocator, menu) catch unreachable;

    var rows: i32 = 0;
    var cols: i32 = 0;
    try testing.expectError(error.NotConnected, scaleMenu(menu, &rows, &cols));

    const win = try window.create(allocator, 1, 1, 0, 0, 0);
    defer window.destroy(win, allocator);
    try testing.expectError(error.NotConnected, postMenu(menu, win));
    try testing.expectError(error.NotPosted, menuDriver(menu, REQ_NEXT_ITEM));
}

test "attributes, mark, pad and hooks round-trip" {
    const allocator = testing.allocator;
    const f = try fixture(allocator, &.{ "alpha", "beta" }, &.{});
    defer f.deinit(allocator);
    const menu = f.menu;

    // Defaults match _nc_Default_Menu.
    try testing.expectEqual(attr.A_REVERSE, menuFore(menu));
    try testing.expectEqual(attr.A_NORMAL, menuBack(menu));
    try testing.expectEqual(attr.A_UNDERLINE, menuGrey(menu));
    try testing.expectEqual(@as(i32, ' '), menuPad(menu));
    try testing.expectEqualStrings("-", menuMark(menu));

    try setMenuFore(menu, attr.A_REVERSE | attr.A_BOLD);
    try testing.expectEqual(attr.A_REVERSE | attr.A_BOLD, menuFore(menu));
    // Character bits are not a valid attribute.
    try testing.expectError(error.BadArgument, setMenuFore(menu, 0x1));
    try setMenuBack(menu, attr.A_UNDERLINE);
    try setMenuGrey(menu, attr.A_NORMAL);
    try testing.expectEqual(attr.A_UNDERLINE, menuBack(menu));
    try testing.expectEqual(attr.A_NORMAL, menuGrey(menu));

    try setMenuPad(menu, '|');
    try testing.expectEqual(@as(i32, '|'), menuPad(menu));
    try testing.expectError(error.BadArgument, setMenuPad(menu, 0x1));

    // A mark is copied and owned; the geometry tracks its length.
    var rows: i32 = 0;
    var cols: i32 = 0;
    try scaleMenu(menu, &rows, &cols);
    const before = cols;
    try setMenuMark(allocator, menu, ">>");
    try testing.expectEqualStrings(">>", menuMark(menu));
    try scaleMenu(menu, &rows, &cols);
    try testing.expectEqual(before + 1, cols);
    try setMenuMark(allocator, menu, "");
    try testing.expectEqualStrings("", menuMark(menu));

    const Hook = struct {
        fn call(_: *Menu) callconv(.c) void {}
    };
    setMenuInit(menu, Hook.call);
    setItemTerm(menu, Hook.call);
    try testing.expectEqual(@as(?MenuHook, Hook.call), menuInit(menu));
    try testing.expectEqual(@as(?MenuHook, Hook.call), itemTerm(menu));
    try testing.expectEqual(@as(?MenuHook, null), menuTerm(menu));

    var payload: u32 = 7;
    setMenuUserptr(menu, &payload);
    setItemUserptr(f.items[0], &payload);
    try testing.expectEqual(@as(?*anyopaque, &payload), menuUserptr(menu));
    try testing.expectEqual(@as(?*anyopaque, &payload), itemUserptr(f.items[0]));
}

test "top row, visibility and item array replacement" {
    const allocator = testing.allocator;
    const f = try fixture(allocator, &.{ "a", "b", "c", "d" }, &.{});
    defer f.deinit(allocator);
    const menu = f.menu;
    try setMenuFormat(menu, 2, 1);

    const win = try window.create(allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, allocator);
    try setMenuWin(menu, win);
    try testing.expectEqual(@as(?*window.Window, win), menuWin(menu));
    // menu_sub falls back to the window when no subwindow is set.
    try testing.expectEqual(@as(?*window.Window, win), menuSub(menu));
    try postMenu(menu, win);
    defer unpostMenu(menu) catch {};

    try testing.expectEqual(@as(?i32, 0), topRow(menu));
    try testing.expect(itemVisible(f.items[0]));
    try testing.expect(!itemVisible(f.items[2]));

    try setTopRow(menu, 2);
    try testing.expectEqual(@as(?i32, 2), topRow(menu));
    try testing.expectEqual(f.items[2], menu.curitem.?);
    try testing.expect(itemVisible(f.items[2]));
    try testing.expect(!itemVisible(f.items[0]));
    try testing.expectError(error.BadArgument, setTopRow(menu, 3));
    // Window setters are rejected while posted.
    try testing.expectError(error.Posted, setMenuWin(menu, null));
    try testing.expectError(error.Posted, setMenuSub(menu, win));

    try unpostMenu(menu);
    const item = try newItem(allocator, "solo", "");
    var one = [_]*Item{item};
    try setMenuItems(allocator, menu, &one);
    try testing.expectEqual(@as(usize, 1), menu.items.len);
    try testing.expectEqual(item, menu.items[0]);
    try testing.expectEqual(@as(?i32, 0), topRow(menu));

    // Disconnect before releasing the item; the menu goes back to empty.
    try setMenuItems(allocator, menu, &.{});
    try freeItem(allocator, item);
}

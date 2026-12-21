//! C ABI shims for the remaining WINDOW exports: borders and lines,
//! backgrounds, change-attributes, pads and their refreshes, screen files,
//! resizing, overlay copies, the WINDOW accessors and the option switches.
//!
//! Every export carries the full C signature from include/curses.h and
//! delegates to the merged core: borders through src/core/box.zig, pads
//! through src/base/pad.zig, resizing through src/base/resize.zig, screen
//! files through src/core/scrfile.zig, and cell edits through
//! src/base/addch.zig and src/core/cchar.zig. WINDOW pointers are opaque to C
//! and are cast to the merged Window at this boundary; the stdscr forms
//! resolve the current screen's stdscr (src/core/lifecycle.zig).
//!
//! Backgrounds: the merged WINDOW carries one background cell
//! (Window.background) standing in for C's `_bkgd` chtype and `_bkgrnd`
//! cchar_t. wbkgd applies it to every cell like C, but the merged erase paths
//! in src/base/ops.zig still fill with a plain blank, so erasing after wbkgd
//! does not repaint the background yet; the narrow and wide views also share
//! one cell, so setting one drops the other's multi-character detail.
//!
//! getattrs and wcolor_set read and write C's `_attrs`/`_color` through the
//! attribute shims exported by src/cabi/color.zig, because that state lives
//! there until the window core owns it. The idlok, idcok, immedok and syncok
//! switches are recorded on the WINDOW and reported by their is_* predicates,
//! but the merged update and add paths do not consult them yet.
//!
//! subpad takes offsets inside the pad (the merged pad helper's derwin
//! semantics) rather than C's screen-relative subwin coordinates.
//!
//! wgetbkgd is only a macro in include/curses.h (getbkgd is the exported
//! function) and is not in the symbol baseline, so it is not exported here.
//! is_keypad stays a stub: keypad state is process-global in
//! src/cabi/input.zig and the merged WINDOW has no `_use_keypad` field.
//!
//! FILE arguments are libc streams. Their descriptor is taken with fileno and
//! driven through the merged scrfile reader and writer; getwin reads the rest
//! of the descriptor and seeks it back to just past the dump when the
//! descriptor is seekable, so a caller must fflush a stream it has buffered
//! on.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const addch = @import("../base/addch.zig");
const ops = @import("../base/ops.zig");
const pads = @import("../base/pad.zig");
const resize = @import("../base/resize.zig");
const attr = @import("../core/attr.zig");
const box_mod = @import("../core/box.zig");
const cchar = @import("../core/cchar.zig");
const cell = @import("../core/cell.zig");
const lifecycle = @import("../core/lifecycle.zig");
const line = @import("../core/line.zig");
const screen = @import("../core/screen.zig");
const scrfile = @import("../core/scrfile.zig");
const window = @import("../core/window.zig");
const putchar = @import("../tty/putchar.zig");

const WINDOW = cabi.WINDOW;
const Screen = screen.Screen;
const Window = window.Window;
const chtype = cabi.chtype;
const attr_t = cabi.attr_t;
const cchar_t = cell.cchar_t;
/// C `NCURSES_PAIRS_T` (short in the configured build).
const pair_t = cchar.pair_t;
const ERR = cabi.ERR;
const OK = cabi.OK;

const allocator = std.heap.c_allocator;

/// Flag bit standing in for C `win->_leaveok`, shared with
/// src/cabi/windows.zig where leaveok() records it.
const LEAVE_OK: u16 = 0x100;

/// POSIX whence values for lseek. std.c.SEEK is a plain int on Darwin and an
/// enum on Linux, so the values are spelled out.
const seek_set: c_int = 0;
const seek_cur: c_int = 1;

// libc helpers the header uses but Zig's std.c does not wrap.
extern "c" fn fileno(stream: *std.c.FILE) c_int;
extern "c" fn wcwidth(wc: c_int) c_int;

// C ABI entry points already exported by sibling shim modules. Calling them
// the way C code would keeps one copy of the state they own instead of
// duplicating it here.
extern fn wattr_get(win: ?*WINDOW, at: ?*attr_t, p: ?*pair_t, opts: ?*anyopaque) c_int;
extern fn wattr_set(win: ?*WINDOW, at: attr_t, p: pair_t, opts: ?*anyopaque) c_int;
extern fn wrefresh(win: ?*WINDOW) c_int;
extern fn doupdate() c_int;

fn processIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn windowHandle(win: *Window) *WINDOW {
    return @ptrCast(win);
}

fn windowFrom(handle: ?*WINDOW) ?*Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn windowFromConst(handle: ?*const WINDOW) ?*const Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

/// The current screen's stdscr, or null before initscr.
fn stdscrWindow() ?*Window {
    const sp = lifecycle.currentScreen() orelse return null;
    return sp.stdscr;
}

/// Map a merged operation result onto the C convention.
fn okOrErr(result: anyerror!void) c_int {
    result catch return ERR;
    return OK;
}

/// C `_nc_wacs_width`: the libc display width of one wide character.
fn widthOf(ch: cell.wchar_t) c_int {
    return wcwidth(ch);
}

/// Link a window into the screen registry. Screen.linkWindow is private, and
/// pads are created through the merged pad helpers rather than newWindow, so
/// the three list assignments are repeated here.
fn registerWindow(sp: *Screen, win: *Window) void {
    win.prev = null;
    win.next = sp.windows;
    if (sp.windows) |head| head.prev = win;
    sp.windows = win;
}

// ---------------------------------------------------------------------------
// Borders
// ---------------------------------------------------------------------------

export fn wborder(
    handle: ?*WINDOW,
    ls: chtype,
    rs: chtype,
    ts: chtype,
    bs: chtype,
    tl: chtype,
    tr: chtype,
    bl: chtype,
    br: chtype,
) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    box_mod.wborder(win, box_mod.ascii_acs, .{
        .left = ls,
        .right = rs,
        .top = ts,
        .bottom = bs,
        .top_left = tl,
        .top_right = tr,
        .bottom_left = bl,
        .bottom_right = br,
    }) catch return ERR;
    return OK;
}

export fn border(
    ls: chtype,
    rs: chtype,
    ts: chtype,
    bs: chtype,
    tl: chtype,
    tr: chtype,
    bl: chtype,
    br: chtype,
) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wborder(windowHandle(win), ls, rs, ts, bs, tl, tr, bl, br);
}

export fn box(handle: ?*WINDOW, verch: chtype, horch: chtype) callconv(.c) c_int {
    return wborder(handle, verch, verch, horch, horch, 0, 0, 0, 0);
}

/// The eight edges of a wide border, already resolved to cells.
const Edges = struct {
    left: cell.NCURSES_CH_T,
    right: cell.NCURSES_CH_T,
    top: cell.NCURSES_CH_T,
    bottom: cell.NCURSES_CH_T,
    top_left: cell.NCURSES_CH_T,
    top_right: cell.NCURSES_CH_T,
    bottom_left: cell.NCURSES_CH_T,
    bottom_right: cell.NCURSES_CH_T,
};

/// A C cchar_t border argument, or the ASCII ACS fallback when it is null.
fn wideEdge(given: ?*const cchar_t, fallback: chtype) cell.NCURSES_CH_T {
    if (given) |value| return value.*;
    return addch.cellFromCh(fallback);
}

/// Draw a wide border cell by cell, with the same write order and dirty rows
/// as box_mod.wborder (edges first, corners last).
fn drawBorder(win: *Window, edges: Edges) c_int {
    if (win.maxy < 0 or win.maxx < 0) return ERR;
    const endy: usize = @intCast(win.maxy);
    const endx: usize = @intCast(win.maxx);

    for (0..endx + 1) |i| {
        win.setCell(0, i, edges.top) catch return ERR;
        win.setCell(endy, i, edges.bottom) catch return ERR;
    }
    win.touchLine(0, 1) catch return ERR;
    win.touchLine(endy, 1) catch return ERR;

    for (0..endy + 1) |i| {
        win.setCell(i, 0, edges.left) catch return ERR;
        win.setCell(i, endx, edges.right) catch return ERR;
        win.touchLine(i, 1) catch return ERR;
    }

    win.setCell(0, 0, edges.top_left) catch return ERR;
    win.setCell(0, endx, edges.top_right) catch return ERR;
    win.setCell(endy, 0, edges.bottom_left) catch return ERR;
    win.setCell(endy, endx, edges.bottom_right) catch return ERR;
    return OK;
}

export fn wborder_set(
    handle: ?*WINDOW,
    ls: ?*const cchar_t,
    rs: ?*const cchar_t,
    ts: ?*const cchar_t,
    bs: ?*const cchar_t,
    tl: ?*const cchar_t,
    tr: ?*const cchar_t,
    bl: ?*const cchar_t,
    br: ?*const cchar_t,
) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return drawBorder(win, .{
        .left = wideEdge(ls, box_mod.ascii_acs.vline),
        .right = wideEdge(rs, box_mod.ascii_acs.vline),
        .top = wideEdge(ts, box_mod.ascii_acs.hline),
        .bottom = wideEdge(bs, box_mod.ascii_acs.hline),
        .top_left = wideEdge(tl, box_mod.ascii_acs.ulcorner),
        .top_right = wideEdge(tr, box_mod.ascii_acs.urcorner),
        .bottom_left = wideEdge(bl, box_mod.ascii_acs.llcorner),
        .bottom_right = wideEdge(br, box_mod.ascii_acs.lrcorner),
    });
}

export fn border_set(
    ls: ?*const cchar_t,
    rs: ?*const cchar_t,
    ts: ?*const cchar_t,
    bs: ?*const cchar_t,
    tl: ?*const cchar_t,
    tr: ?*const cchar_t,
    bl: ?*const cchar_t,
    br: ?*const cchar_t,
) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wborder_set(windowHandle(win), ls, rs, ts, bs, tl, tr, bl, br);
}

export fn box_set(
    handle: ?*WINDOW,
    verch: ?*const cchar_t,
    horch: ?*const cchar_t,
) callconv(.c) c_int {
    return wborder_set(handle, verch, verch, horch, horch, null, null, null, null);
}

// ---------------------------------------------------------------------------
// Horizontal and vertical lines
// ---------------------------------------------------------------------------

/// C whline's body: write `ch` from the cursor to the right edge, at most `n`
/// cells (all remaining cells when n is negative), without moving the cursor.
fn hlineCell(win: *Window, ch: cell.NCURSES_CH_T, n: c_int) c_int {
    if (win.maxy < 0 or win.maxx < 0) return ERR;
    if (win.cury < 0 or win.cury > win.maxy or win.curx < 0 or win.curx > win.maxx) return ERR;

    const y: usize = @intCast(win.cury);
    const start: usize = @intCast(win.curx);
    const end: usize = @intCast(win.maxx);
    const room = end - start + 1;
    const count: usize = if (n < 0) room else @min(@as(usize, @intCast(n)), room);
    if (count == 0) return OK;

    const row = &win.line[y];
    const rendered = addch.render(win, ch);
    var x = start;
    while (x < start + count) : (x += 1) {
        row.text[x] = rendered;
        addch.changedCell(row, @intCast(x));
    }
    return OK;
}

/// C wvline's body: the same down one column.
fn vlineCell(win: *Window, ch: cell.NCURSES_CH_T, n: c_int) c_int {
    if (win.maxy < 0 or win.maxx < 0) return ERR;
    if (win.cury < 0 or win.cury > win.maxy or win.curx < 0 or win.curx > win.maxx) return ERR;

    const x: usize = @intCast(win.curx);
    const start: usize = @intCast(win.cury);
    const end: usize = @intCast(win.maxy);
    const room = end - start + 1;
    const count: usize = if (n < 0) room else @min(@as(usize, @intCast(n)), room);

    const rendered = addch.render(win, ch);
    var y = start;
    while (y < start + count) : (y += 1) {
        win.line[y].text[x] = rendered;
        addch.changedCell(&win.line[y], @intCast(x));
    }
    return OK;
}

export fn whline(handle: ?*WINDOW, ch: chtype, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return hlineCell(win, addch.cellFromCh(ch), n);
}

export fn hline(ch: chtype, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return whline(windowHandle(win), ch, n);
}

export fn mvwhline(handle: ?*WINDOW, y: c_int, x: c_int, ch: chtype, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return whline(handle, ch, n);
}

export fn mvhline(y: c_int, x: c_int, ch: chtype, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return mvwhline(windowHandle(win), y, x, ch, n);
}

export fn wvline(handle: ?*WINDOW, ch: chtype, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return vlineCell(win, addch.cellFromCh(ch), n);
}

export fn vline(ch: chtype, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wvline(windowHandle(win), ch, n);
}

export fn mvwvline(handle: ?*WINDOW, y: c_int, x: c_int, ch: chtype, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return wvline(handle, ch, n);
}

export fn mvvline(y: c_int, x: c_int, ch: chtype, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return mvwvline(windowHandle(win), y, x, ch, n);
}

export fn whline_set(handle: ?*WINDOW, wch: ?*const cchar_t, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const ch = wch orelse return ERR;
    return hlineCell(win, ch.*, n);
}

export fn hline_set(wch: ?*const cchar_t, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return whline_set(windowHandle(win), wch, n);
}

export fn mvwhline_set(
    handle: ?*WINDOW,
    y: c_int,
    x: c_int,
    wch: ?*const cchar_t,
    n: c_int,
) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return whline_set(handle, wch, n);
}

export fn mvhline_set(y: c_int, x: c_int, wch: ?*const cchar_t, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return mvwhline_set(windowHandle(win), y, x, wch, n);
}

export fn wvline_set(handle: ?*WINDOW, wch: ?*const cchar_t, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const ch = wch orelse return ERR;
    return vlineCell(win, ch.*, n);
}

export fn vline_set(wch: ?*const cchar_t, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wvline_set(windowHandle(win), wch, n);
}

export fn mvwvline_set(
    handle: ?*WINDOW,
    y: c_int,
    x: c_int,
    wch: ?*const cchar_t,
    n: c_int,
) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return wvline_set(handle, wch, n);
}

export fn mvvline_set(y: c_int, x: c_int, wch: ?*const cchar_t, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return mvwvline_set(windowHandle(win), y, x, wch, n);
}

// ---------------------------------------------------------------------------
// Backgrounds
// ---------------------------------------------------------------------------

/// C wbkgd's cell loop: record the new background and repaint every cell that
/// held the old one, then merge the new rendition into the rest.
fn applyBackground(win: *Window, rendered: cell.NCURSES_CH_T) void {
    const old = win.background;
    win.background = rendered;
    if (putchar.charEqual(rendered, old)) return;

    for (win.line) |*row| {
        for (row.text, 0..) |*data, x| {
            if (putchar.charEqual(data.*, old)) {
                data.* = rendered;
                addch.changedCell(row, @intCast(x));
            } else {
                cchar.setAttr(data, data.attr | rendered.attr);
                cchar.setPair(data, cchar.getPair(data.*) | cchar.getPair(rendered));
            }
        }
    }
}

fn backgroundCell(win: *Window, ch: chtype) cell.NCURSES_CH_T {
    return addch.render(win, addch.cellFromCh(ch));
}

export fn wbkgd(handle: ?*WINDOW, ch: chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    applyBackground(win, backgroundCell(win, ch));
    return OK;
}

export fn bkgd(ch: chtype) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wbkgd(windowHandle(win), ch);
}

export fn wbkgdset(handle: ?*WINDOW, ch: chtype) callconv(.c) void {
    const win = windowFrom(handle) orelse return;
    win.background = backgroundCell(win, ch);
}

export fn bkgdset(ch: chtype) callconv(.c) void {
    const win = stdscrWindow() orelse return;
    wbkgdset(windowHandle(win), ch);
}

/// C getbkgd returns the chtype `_bkgd`; the merged cell is folded back to
/// its first character plus the attribute word.
export fn getbkgd(handle: ?*WINDOW) callconv(.c) chtype {
    const win = windowFrom(handle) orelse return 0;
    const background = win.background;
    const ch: chtype = @truncate(@as(u32, @bitCast(background.chars[0])));
    return ch | background.attr;
}

export fn wbkgrnd(handle: ?*WINDOW, wch: ?*const cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const ch = wch orelse return ERR;
    applyBackground(win, addch.render(win, ch.*));
    return OK;
}

export fn bkgrnd(wch: ?*const cchar_t) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wbkgrnd(windowHandle(win), wch);
}

export fn wbkgrndset(handle: ?*WINDOW, wch: ?*const cchar_t) callconv(.c) void {
    const win = windowFrom(handle) orelse return;
    const ch = wch orelse return;
    win.background = addch.render(win, ch.*);
}

export fn bkgrndset(wch: ?*const cchar_t) callconv(.c) void {
    const win = stdscrWindow() orelse return;
    wbkgrndset(windowHandle(win), wch);
}

export fn wgetbkgrnd(handle: ?*WINDOW, wch: ?*cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const out = wch orelse return ERR;
    out.* = win.background;
    return OK;
}

export fn getbkgrnd(wch: ?*cchar_t) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wgetbkgrnd(windowHandle(win), wch);
}

// ---------------------------------------------------------------------------
// Change attributes
// ---------------------------------------------------------------------------

/// C wchgat: apply `at` and the pair to `n` cells from the cursor (to the end
/// of the line when n is negative). `opts`, when given, overrides the pair.
fn chgatCells(
    win: *Window,
    n: c_int,
    at: attr_t,
    color: pair_t,
    opts: ?*const anyopaque,
) c_int {
    if (win.maxy < 0 or win.maxx < 0) return ERR;
    if (win.cury < 0 or win.cury > win.maxy or win.curx < 0 or win.curx > win.maxx) return ERR;

    const y: usize = @intCast(win.cury);
    const x: usize = @intCast(win.curx);
    const maxx: usize = @intCast(win.maxx);
    const pair: i32 = if (opts) |o|
        @as(*const pair_t, @ptrCast(@alignCast(o))).*
    else
        color;

    // C computes limit = x + n - 1 in int; n == 0 therefore leaves the loop
    // empty and the call reports ERR.
    var limit: usize = maxx;
    if (n >= 0) {
        const end: i64 = @as(i64, @intCast(x)) + n;
        if (end <= @as(i64, @intCast(maxx))) {
            if (end <= @as(i64, @intCast(x))) return ERR;
            limit = @intCast(end - 1);
        }
    }

    const row = &win.line[y];
    var column = x;
    while (column <= limit) : (column += 1) {
        cchar.setAttr(&row.text[column], at);
        cchar.setPair(&row.text[column], pair);
        addch.changedCell(row, @intCast(column));
    }
    return OK;
}

export fn wchgat(
    handle: ?*WINDOW,
    n: c_int,
    at: attr_t,
    color: pair_t,
    opts: ?*const anyopaque,
) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return chgatCells(win, n, at, color, opts);
}

export fn chgat(n: c_int, at: attr_t, color: pair_t, opts: ?*const anyopaque) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wchgat(windowHandle(win), n, at, color, opts);
}

export fn mvwchgat(
    handle: ?*WINDOW,
    y: c_int,
    x: c_int,
    n: c_int,
    at: attr_t,
    color: pair_t,
    opts: ?*const anyopaque,
) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return wchgat(handle, n, at, color, opts);
}

export fn mvchgat(
    y: c_int,
    x: c_int,
    n: c_int,
    at: attr_t,
    color: pair_t,
    opts: ?*const anyopaque,
) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return mvwchgat(windowHandle(win), y, x, n, at, color, opts);
}

export fn wcolor_set(handle: ?*WINDOW, color: pair_t, opts: ?*anyopaque) callconv(.c) c_int {
    _ = opts;
    const win = windowFrom(handle) orelse return ERR;
    var at: attr_t = 0;
    var old: pair_t = 0;
    _ = wattr_get(windowHandle(win), &at, &old, null);
    return wattr_set(windowHandle(win), at, color, null);
}

export fn color_set(color: pair_t, opts: ?*anyopaque) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wcolor_set(windowHandle(win), color, opts);
}

// ---------------------------------------------------------------------------
// Pads
// ---------------------------------------------------------------------------

/// C `_pad`: the pad viewport cached by the last pad refresh.
const Viewport = struct {
    pminrow: i32 = 0,
    pmincol: i32 = 0,
    sminrow: i32 = 0,
    smincol: i32 = 0,
    smaxrow: i32 = 0,
    smaxcol: i32 = 0,
};

/// Per-pad viewport cache standing in for C's `_pad` fields. Entries are keyed
/// by the window handle and, like the attribute table in src/cabi/color.zig,
/// are never reclaimed when the pad is deleted.
var pad_viewports: std.AutoHashMapUnmanaged(*Window, Viewport) = .{};

fn rememberViewport(win: *Window, viewport: Viewport) void {
    pad_viewports.put(allocator, win, viewport) catch {};
}

fn viewportOf(win: *Window) Viewport {
    return pad_viewports.get(win) orelse .{};
}

export fn newpad(nlines: c_int, ncols: c_int) callconv(.c) ?*WINDOW {
    const sp = lifecycle.currentScreen() orelse return null;
    if (nlines <= 0 or ncols <= 0) return null;
    const win = pads.newpad(sp.allocator, @intCast(nlines), @intCast(ncols)) catch return null;
    registerWindow(sp, win);
    return windowHandle(win);
}

export fn subpad(
    orig: ?*WINDOW,
    nlines: c_int,
    ncols: c_int,
    begy: c_int,
    begx: c_int,
) callconv(.c) ?*WINDOW {
    const parent = windowFrom(orig) orelse return null;
    const sp = lifecycle.currentScreen() orelse return null;
    if (nlines < 0 or ncols < 0 or begy < 0 or begx < 0) return null;
    const win = pads.subpad(sp.allocator, parent, @intCast(nlines), @intCast(ncols), begy, begx) catch return null;
    registerWindow(sp, win);
    return windowHandle(win);
}

export fn pnoutrefresh(
    handle: ?*WINDOW,
    pminrow: c_int,
    pmincol: c_int,
    sminrow: c_int,
    smincol: c_int,
    smaxrow: c_int,
    smaxcol: c_int,
) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const sp = lifecycle.currentScreen() orelse return ERR;
    const target = sp.newscr orelse return ERR;
    pads.pnoutrefresh(
        win,
        target,
        pminrow,
        pmincol,
        sminrow,
        smincol,
        smaxrow,
        smaxcol,
    ) catch return ERR;
    rememberViewport(win, .{
        .pminrow = pminrow,
        .pmincol = pmincol,
        .sminrow = sminrow,
        .smincol = smincol,
        .smaxrow = smaxrow,
        .smaxcol = smaxcol,
    });
    return OK;
}

export fn prefresh(
    handle: ?*WINDOW,
    pminrow: c_int,
    pmincol: c_int,
    sminrow: c_int,
    smincol: c_int,
    smaxrow: c_int,
    smaxcol: c_int,
) callconv(.c) c_int {
    if (pnoutrefresh(handle, pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol) == ERR) {
        return ERR;
    }
    return doupdate();
}

/// Refresh a pad through its cached viewport.
fn refreshCached(win: *Window) c_int {
    const viewport = viewportOf(win);
    return prefresh(
        windowHandle(win),
        viewport.pminrow,
        viewport.pmincol,
        viewport.sminrow,
        viewport.smincol,
        viewport.smaxrow,
        viewport.smaxcol,
    );
}

export fn pechochar(handle: ?*WINDOW, ch: chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    var code = okOrErr(addch.waddch(win, ch));
    if (pads.isPad(win)) {
        if (refreshCached(win) == ERR) code = ERR;
    } else if (wrefresh(handle) == ERR) {
        code = ERR;
    }
    return code;
}

export fn pecho_wchar(handle: ?*WINDOW, wch: ?*const cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const ch = wch orelse return ERR;
    var code = okOrErr(addch.waddWch(win, ch.*, widthOf));
    if (pads.isPad(win)) {
        if (refreshCached(win) == ERR) code = ERR;
    } else if (wrefresh(handle) == ERR) {
        code = ERR;
    }
    return code;
}

// ---------------------------------------------------------------------------
// Screen files
// ---------------------------------------------------------------------------

fn fileDescriptor(stream: *std.c.FILE) ?std.posix.fd_t {
    const fd = fileno(stream);
    if (fd < 0) return null;
    return @intCast(fd);
}

/// Read every remaining byte of `fd` into memory.
fn readRemaining(fd: std.posix.fd_t) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    while (true) {
        const count = try std.posix.read(fd, &buffer);
        if (count == 0) break;
        try bytes.appendSlice(allocator, buffer[0..count]);
    }
    return bytes.toOwnedSlice(allocator);
}

export fn getwin(stream: ?*std.c.FILE) callconv(.c) ?*WINDOW {
    const file = stream orelse return null;
    const sp = lifecycle.currentScreen() orelse return null;
    const fd = fileDescriptor(file) orelse return null;

    // Remember where the stream was so the descriptor can be left just past
    // the dump. A pipe cannot seek; it is read to the end instead.
    const start = std.c.lseek(fd, 0, seek_cur);
    const bytes = readRemaining(fd) catch return null;
    defer allocator.free(bytes);

    var reader = std.Io.Reader.fixed(bytes);
    const win = scrfile.getwin(sp, &reader, widthOf) catch return null;
    if (start >= 0) {
        _ = std.c.lseek(fd, start + @as(std.c.off_t, @intCast(reader.seek)), seek_set);
    }
    return windowHandle(win);
}

export fn putwin(handle: ?*WINDOW, stream: ?*std.c.FILE) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const file = stream orelse return ERR;
    const fd = fileDescriptor(file) orelse return ERR;

    var buffer: [4096]u8 = undefined;
    const io_file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
    var writer = io_file.writerStreaming(processIo(), &buffer);
    scrfile.putwin(win, &writer.interface, widthOf) catch return ERR;
    writer.interface.flush() catch return ERR;
    return OK;
}

fn pathOf(path: ?[*:0]const u8) ?[]const u8 {
    const text = path orelse return null;
    return std.mem.span(text);
}

export fn scr_dump(path: ?[*:0]const u8) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const name = pathOf(path) orelse return ERR;
    scrfile.scrDumpFile(sp, processIo(), name, widthOf) catch return ERR;
    return OK;
}

export fn scr_restore(path: ?[*:0]const u8) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const name = pathOf(path) orelse return ERR;
    scrfile.scrRestoreFile(sp, processIo(), name, widthOf) catch return ERR;
    return OK;
}

export fn scr_init(path: ?[*:0]const u8) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const name = pathOf(path) orelse return ERR;
    scrfile.scrInitFile(sp, processIo(), name, widthOf) catch return ERR;
    return OK;
}

export fn scr_set(path: ?[*:0]const u8) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const name = pathOf(path) orelse return ERR;
    scrfile.scrSetFile(sp, processIo(), name, widthOf) catch return ERR;
    return OK;
}

// ---------------------------------------------------------------------------
// Resizing
// ---------------------------------------------------------------------------

export fn wresize(handle: ?*WINDOW, lines: c_int, cols: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    if (lines <= 0 or cols <= 0) return ERR;
    resize.wresize(allocator, win, @intCast(lines), @intCast(cols)) catch return ERR;
    // C repairs subwindows of the resized window; the merged registry knows
    // them, so the current screen supplies the list.
    if (lifecycle.currentScreen()) |sp| resize.repairSubwindows(sp, win);
    return OK;
}

export fn resizeterm(lines: c_int, cols: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    if (lines <= 0 or cols <= 0) return ERR;
    resize.resizeterm(sp, @intCast(lines), @intCast(cols)) catch return ERR;
    return OK;
}

export fn resize_term(lines: c_int, cols: c_int) callconv(.c) c_int {
    return resizeterm(lines, cols);
}

export fn is_term_resized(lines: c_int, cols: c_int) callconv(.c) bool {
    // C compares against the LINES and COLS globals, which are zero before a
    // screen exists; the merged SCREEN holds them once installed.
    const sp = lifecycle.currentScreen();
    const screen_lines: c_int = if (sp) |s| @intCast(s.lines) else 0;
    const screen_cols: c_int = if (sp) |s| @intCast(s.columns) else 0;
    return lines != screen_lines or cols != screen_cols;
}

// ---------------------------------------------------------------------------
// Overlay and copy
// ---------------------------------------------------------------------------

export fn copywin(
    src_handle: ?*const WINDOW,
    dst_handle: ?*WINDOW,
    sminrow: c_int,
    smincol: c_int,
    dminrow: c_int,
    dmincol: c_int,
    dmaxrow: c_int,
    dmaxcol: c_int,
    overlay_mode: c_int,
) callconv(.c) c_int {
    const src = windowFromConst(src_handle) orelse return ERR;
    const dst = windowFrom(dst_handle) orelse return ERR;
    if (sminrow < 0 or smincol < 0 or dminrow < 0 or dmincol < 0) return ERR;
    if (dmaxrow < dminrow or dmaxcol < dmincol) return ERR;
    if (dmaxrow > dst.maxy or dmaxcol > dst.maxx) return ERR;

    const last_row: usize = @intCast(dmaxrow);
    const last_col: usize = @intCast(dmaxcol);
    const src_maxy: i64 = src.maxy;
    const src_maxx: i64 = src.maxx;

    var dy: usize = @intCast(dminrow);
    var sy: i64 = sminrow;
    while (dy <= last_row) : ({
        dy += 1;
        sy += 1;
    }) {
        if (sy > src_maxy) break;
        var dx: usize = @intCast(dmincol);
        var sx: i64 = smincol;
        while (dx <= last_col) : ({
            dx += 1;
            sx += 1;
        }) {
            if (sx > src_maxx) break;
            const source = src.line[@intCast(sy)].text[@intCast(sx)];
            if (overlay_mode != 0 and putchar.isBlank(source)) continue;
            dst.line[dy].text[dx] = source;
            addch.changedCell(&dst.line[dy], @intCast(dx));
        }
    }
    return OK;
}

export fn overwrite(src: ?*const WINDOW, dst: ?*WINDOW) callconv(.c) c_int {
    const target = windowFrom(dst) orelse return ERR;
    return copywin(src, dst, 0, 0, 0, 0, target.maxy, target.maxx, 0);
}

export fn overlay(src: ?*const WINDOW, dst: ?*WINDOW) callconv(.c) c_int {
    const target = windowFrom(dst) orelse return ERR;
    return copywin(src, dst, 0, 0, 0, 0, target.maxy, target.maxx, 1);
}

// ---------------------------------------------------------------------------
// Window accessors
// ---------------------------------------------------------------------------

export fn getbegy(handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    return win.begy;
}

export fn getbegx(handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    return win.begx;
}

/// C getmaxy returns the row count, one more than the last row index.
export fn getmaxy(handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    return @as(c_int, @intCast(win.maxy)) + 1;
}

/// C getmaxx returns the column count, one more than the last column index.
export fn getmaxx(handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    return @as(c_int, @intCast(win.maxx)) + 1;
}

export fn getcury(handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    return win.cury;
}

export fn getcurx(handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    return win.curx;
}

export fn getpary(handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    const sub = win.subwindow() orelse return -1;
    return sub.pary;
}

export fn getparx(handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    const sub = win.subwindow() orelse return -1;
    return sub.parx;
}

/// C getattrs returns `win->_attrs`, which the attribute shim in
/// src/cabi/color.zig owns; a null window is C's 0.
export fn getattrs(handle: ?*const WINDOW) callconv(.c) c_int {
    const opaque_handle = handle orelse return 0;
    const mutable: *WINDOW = @constCast(opaque_handle);
    var at: attr_t = 0;
    var pair: pair_t = 0;
    if (wattr_get(mutable, &at, &pair, null) == ERR) return 0;
    return @bitCast(at);
}

export fn wgetparent(handle: ?*const WINDOW) callconv(.c) ?*WINDOW {
    const win = windowFromConst(handle) orelse return null;
    const parent = win.parentWindow() orelse return null;
    return windowHandle(parent);
}

// ---------------------------------------------------------------------------
// Window predicates
// ---------------------------------------------------------------------------

export fn is_cleared(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return ops.isCleared(win);
}

export fn is_pad(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return pads.isPad(win);
}

export fn is_subwin(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.isSubwindow();
}

export fn is_scrollok(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.isScrollok();
}

export fn is_idcok(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.idcok;
}

export fn is_idlok(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.idlok;
}

export fn is_immedok(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.immedok;
}

export fn is_syncok(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.syncok;
}

export fn is_leaveok(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.flags & LEAVE_OK != 0;
}

export fn is_linetouched(handle: ?*const WINDOW, y: c_int) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    if (y < 0) return false;
    return win.isLineTouched(@intCast(y));
}

export fn is_nodelay(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.delay == 0;
}

export fn is_notimeout(handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(handle) orelse return false;
    return win.notimeout;
}

// ---------------------------------------------------------------------------
// Window options and synchronization
// ---------------------------------------------------------------------------

export fn idcok(handle: ?*WINDOW, bf: bool) callconv(.c) void {
    const win = windowFrom(handle) orelse return;
    win.idcok = bf;
}

export fn idlok(handle: ?*WINDOW, bf: bool) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    win.idlok = bf;
    return OK;
}

export fn immedok(handle: ?*WINDOW, bf: bool) callconv(.c) void {
    const win = windowFrom(handle) orelse return;
    win.immedok = bf;
}

export fn syncok(handle: ?*WINDOW, bf: bool) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    win.syncok = bf;
    return OK;
}

export fn wtouchln(handle: ?*WINDOW, y: c_int, n: c_int, changed: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    if (y < 0 or n < 0) return ERR;
    win.wtouchln(@intCast(y), @intCast(n), changed != 0) catch return ERR;
    return OK;
}

/// C wsyncup: mark the region a subwindow covers in every ancestor changed.
export fn wsyncup(handle: ?*WINDOW) callconv(.c) void {
    const win = windowFrom(handle) orelse return;
    var child = win;
    while (child.subwindow()) |sub| {
        const parent = sub.parent;
        const top: usize = @intCast(sub.pary);
        const left: i64 = sub.parx;
        const right: i64 = left + child.maxx;
        const parent_max: i64 = parent.maxx;
        const last_x: i64 = @min(right, parent_max);
        var row: usize = 0;
        while (row <= @as(usize, @intCast(child.maxy))) : (row += 1) {
            const parent_row = top + row;
            if (parent_row > @as(usize, @intCast(parent.maxy))) break;
            const target = &parent.line[parent_row];
            if (last_x < left) continue;
            if (target.firstchar == line.NOCHANGE or target.firstchar > left) {
                target.firstchar = @intCast(left);
            }
            if (target.lastchar == line.NOCHANGE or target.lastchar < last_x) {
                target.lastchar = @intCast(last_x);
            }
        }
        child = parent;
    }
}

/// C wsyncdown: touch the rows of a subwindow whose parent rows changed.
export fn wsyncdown(handle: ?*WINDOW) callconv(.c) void {
    const win = windowFrom(handle) orelse return;
    var child = win;
    while (child.subwindow()) |sub| {
        const parent = sub.parent;
        const top: usize = @intCast(sub.pary);
        var row: usize = 0;
        while (row <= @as(usize, @intCast(child.maxy))) : (row += 1) {
            const parent_row = top + row;
            if (parent_row > @as(usize, @intCast(parent.maxy))) break;
            if (parent.isLineTouched(parent_row)) {
                child.touchLine(row, 1) catch {};
            }
        }
        child = parent;
    }
}

/// C wcursyncup: move every ancestor's cursor to the child's position.
export fn wcursyncup(handle: ?*WINDOW) callconv(.c) void {
    const win = windowFrom(handle) orelse return;
    var child = win;
    while (child.subwindow()) |sub| {
        const parent = sub.parent;
        parent.cury = @intCast(@min(
            @as(i64, child.cury) + sub.pary,
            @as(i64, parent.maxy),
        ));
        parent.curx = @intCast(@min(
            @as(i64, child.curx) + sub.parx,
            @as(i64, parent.maxx),
        ));
        child = parent;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

test "hline and vline write cells, clamp to the window and keep the cursor" {
    const win = try window.create(std.testing.allocator, 3, 6, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(win);
    win.untouch();

    try std.testing.expectEqual(@as(c_int, OK), mvwvline(handle, 1, 2, 'x', 10));
    // Rows 1 and 2 only, column 2.
    try std.testing.expectEqual(@as(cell.wchar_t, 'x'), (try win.getCell(1, 2)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, 'x'), (try win.getCell(2, 2)).chars[0]);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.line[2].lastchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);

    try std.testing.expectEqual(@as(c_int, OK), mvwhline(handle, 0, 4, 'y', 10));
    // Columns 4 and 5 only on row 0.
    try std.testing.expectEqual(@as(cell.wchar_t, 'y'), (try win.getCell(0, 4)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, 'y'), (try win.getCell(0, 5)).chars[0]);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.line[0].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), win.line[0].lastchar);
    // The cursor stays where wmove put it.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.curx);
}

test "wborder draws the ascii fallback box and corners win" {
    const win = try window.create(std.testing.allocator, 3, 5, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(win);

    try std.testing.expectEqual(@as(c_int, OK), wborder(handle, 0, 0, 0, 0, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), (try win.getCell(0, 0)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), (try win.getCell(0, 4)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), (try win.getCell(2, 0)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), (try win.getCell(2, 4)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, '-'), (try win.getCell(0, 2)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, '|'), (try win.getCell(1, 0)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, '|'), (try win.getCell(1, 4)).chars[0]);
    // Every row is fully dirty, as C wborder leaves it.
    for (win.line) |row| {
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), row.firstchar);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), row.lastchar);
    }

    // A null window is ERR.
    try std.testing.expectEqual(@as(c_int, ERR), wborder(null, 0, 0, 0, 0, 0, 0, 0, 0));
}

test "wborder_set writes wide cells from cchar_t arguments" {
    const win = try window.create(std.testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(win);

    const left = charCell('L');
    const top = charCell('T');
    const corner = charCell('C');
    try std.testing.expectEqual(
        @as(c_int, OK),
        wborder_set(handle, &left, null, &top, null, &corner, null, null, null),
    );
    try std.testing.expectEqual(@as(cell.wchar_t, 'C'), (try win.getCell(0, 0)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, 'T'), (try win.getCell(0, 2)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, 'L'), (try win.getCell(1, 0)).chars[0]);
    // Nulled edges fall back to the ASCII ACS table.
    try std.testing.expectEqual(@as(cell.wchar_t, '|'), (try win.getCell(1, 3)).chars[0]);

    // hline_set and vline_set take a cchar_t at the cursor.
    try ops.wmove(win, 1, 1);
    const mark = charCell('M');
    try std.testing.expectEqual(@as(c_int, OK), whline_set(handle, &mark, 2));
    try std.testing.expectEqual(@as(cell.wchar_t, 'M'), (try win.getCell(1, 1)).chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, 'M'), (try win.getCell(1, 2)).chars[0]);

    try std.testing.expectEqual(@as(c_int, ERR), whline_set(handle, null, 2));
}

test "wbkgd applies the background and replaces the old one" {
    const win = try window.create(std.testing.allocator, 2, 3, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(win);
    try win.setCell(0, 0, charCell('A'));

    try std.testing.expectEqual(@as(c_int, OK), wbkgd(handle, ' ' | attr.A_REVERSE));
    try std.testing.expectEqual(
        @as(chtype, ' ' | attr.A_REVERSE),
        getbkgd(handle),
    );
    // Blank cells became the background cell...
    try std.testing.expectEqual(@as(cell.wchar_t, ' '), (try win.getCell(0, 1)).chars[0]);
    try std.testing.expectEqual(
        @as(attr_t, attr.A_REVERSE),
        (try win.getCell(0, 1)).attr,
    );
    // ...and the non-blank cell gained the background rendition.
    try std.testing.expectEqual(@as(cell.wchar_t, 'A'), (try win.getCell(0, 0)).chars[0]);
    try std.testing.expectEqual(
        @as(attr_t, attr.A_REVERSE),
        (try win.getCell(0, 0)).attr,
    );

    // A second background replaces the first wherever it still appears.
    try std.testing.expectEqual(@as(c_int, OK), wbkgd(handle, ' ' | attr.A_BOLD));
    try std.testing.expectEqual(
        @as(attr_t, attr.A_BOLD),
        (try win.getCell(0, 1)).attr,
    );

    // Wide set and get round trip the same cell.
    const wide = charCell('W');
    try std.testing.expectEqual(@as(c_int, OK), wbkgrnd(handle, &wide));
    var out: cchar_t = std.mem.zeroes(cchar_t);
    try std.testing.expectEqual(@as(c_int, OK), wgetbkgrnd(handle, &out));
    try std.testing.expectEqual(@as(cell.wchar_t, 'W'), out.chars[0]);
    try std.testing.expectEqual(@as(c_int, ERR), wgetbkgrnd(handle, null));
}

test "wchgat changes a cell range from the cursor" {
    const win = try window.create(std.testing.allocator, 2, 5, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(win);
    try ops.wmove(win, 0, 1);
    try std.testing.expectEqual(@as(c_int, OK), wchgat(handle, 2, attr.A_BOLD, 3, null));
    // setPair mirrors the pair into the attribute's color field.
    try std.testing.expectEqual(@as(attr_t, attr.A_BOLD | attr.ColorPair(3)), (try win.getCell(0, 1)).attr);
    try std.testing.expectEqual(@as(i32, 3), (try win.getCell(0, 2)).ext_color);
    // Outside the range nothing changed.
    try std.testing.expectEqual(@as(attr_t, 0), (try win.getCell(0, 0)).attr);
    try std.testing.expectEqual(@as(attr_t, 0), (try win.getCell(0, 3)).attr);

    // n < 0 runs to the end of the line.
    try ops.wmove(win, 0, 3);
    try std.testing.expectEqual(@as(c_int, OK), wchgat(handle, -1, attr.A_UNDERLINE, 0, null));
    try std.testing.expectEqual(@as(attr_t, attr.A_UNDERLINE), (try win.getCell(0, 4)).attr);
    // n == 0 is C's ERR.
    try std.testing.expectEqual(@as(c_int, ERR), wchgat(handle, 0, 0, 0, null));
}

test "copywin copies a rectangle with the C clipping rules" {
    const src = try window.create(std.testing.allocator, 3, 3, 0, 0, 0);
    defer window.destroy(src, std.testing.allocator);
    const dst = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(dst, std.testing.allocator);

    try src.setCell(0, 0, charCell('A'));
    try src.setCell(1, 1, charCell(' '));
    try src.setCell(2, 2, charCell('Z'));

    // Overwrite copies blanks too, clipping at the destination edge.
    try std.testing.expectEqual(
        @as(c_int, OK),
        copywin(@ptrCast(src), @ptrCast(dst), 0, 0, 0, 0, 1, 3, 0),
    );
    try std.testing.expectEqual(charCell('A'), try dst.getCell(0, 0));
    // Source column 3 is past the source width, so destination column 3 keeps
    // its old value; the blank source cell at (1,1) overwrote (1,1).
    try std.testing.expectEqual(line.blankCell(), try dst.getCell(1, 1));

    // Overlay skips blank source cells.
    try dst.setCell(1, 1, charCell('K'));
    try std.testing.expectEqual(
        @as(c_int, OK),
        copywin(@ptrCast(src), @ptrCast(dst), 0, 0, 0, 0, 1, 3, 1),
    );
    try std.testing.expectEqual(charCell('K'), try dst.getCell(1, 1));

    // Out of range requests are ERR.
    try std.testing.expectEqual(
        @as(c_int, ERR),
        copywin(@ptrCast(src), @ptrCast(dst), 0, 0, 0, 0, 2, 3, 0),
    );
    try std.testing.expectEqual(
        @as(c_int, ERR),
        copywin(@ptrCast(src), @ptrCast(dst), 0, 0, 1, 0, 0, 3, 0),
    );
}

test "window accessors report geometry, parent and offsets" {
    const parent = try window.create(std.testing.allocator, 6, 8, 2, 3, 0);
    defer window.destroy(parent, std.testing.allocator);
    const child = try window.derwin(parent, std.testing.allocator, 2, 3, 1, 2);
    defer window.destroy(child, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(child);

    try std.testing.expectEqual(@as(c_int, 3), getbegy(handle));
    try std.testing.expectEqual(@as(c_int, 5), getbegx(handle));
    try std.testing.expectEqual(@as(c_int, 2), getmaxy(handle));
    try std.testing.expectEqual(@as(c_int, 3), getmaxx(handle));
    try std.testing.expectEqual(@as(c_int, 1), getpary(handle));
    try std.testing.expectEqual(@as(c_int, 2), getparx(handle));
    try std.testing.expectEqual(@as(?*WINDOW, @ptrCast(parent)), wgetparent(handle));
    try std.testing.expect(is_subwin(handle));
    try std.testing.expect(!is_pad(handle));

    // A plain window reports -1 offsets and no parent.
    const plain: *WINDOW = @ptrCast(parent);
    try std.testing.expectEqual(@as(c_int, -1), getpary(plain));
    try std.testing.expectEqual(@as(c_int, -1), getparx(plain));
    try std.testing.expectEqual(@as(?*WINDOW, null), wgetparent(plain));
    // A null handle is ERR for the accessors.
    try std.testing.expectEqual(@as(c_int, ERR), getmaxy(null));
}

test "wsyncup marks the parent region of a subwindow" {
    const parent = try window.create(std.testing.allocator, 4, 6, 0, 0, 0);
    defer window.destroy(parent, std.testing.allocator);
    const child = try window.derwin(parent, std.testing.allocator, 2, 3, 1, 2);
    defer window.destroy(child, std.testing.allocator);
    parent.untouch();

    wsyncup(@ptrCast(child));
    try std.testing.expect(parent.isLineTouched(1));
    try std.testing.expect(parent.isLineTouched(2));
    try std.testing.expect(!parent.isLineTouched(0));
    try std.testing.expect(!parent.isLineTouched(3));
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), parent.line[1].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), parent.line[1].lastchar);
}

test "wtouchln honors the changed flag and range" {
    const win = try window.create(std.testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(win);
    win.untouch();

    try std.testing.expectEqual(@as(c_int, OK), wtouchln(handle, 1, 1, 1));
    try std.testing.expect(win.isLineTouched(1));
    try std.testing.expectEqual(@as(c_int, OK), wtouchln(handle, 1, 1, 0));
    try std.testing.expect(!win.isLineTouched(1));
    try std.testing.expectEqual(@as(c_int, ERR), wtouchln(handle, 5, 1, 1));
    try std.testing.expectEqual(@as(c_int, ERR), wtouchln(handle, -1, 1, 1));
}

test "idlok idcok immedok syncok flags and their predicates" {
    const win = try window.create(std.testing.allocator, 2, 2, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(win);

    try std.testing.expect(!is_idlok(handle));
    // C initializes _idcok to TRUE.
    try std.testing.expect(is_idcok(handle));
    try std.testing.expect(!is_immedok(handle));
    try std.testing.expect(!is_syncok(handle));
    try std.testing.expect(!is_nodelay(handle));
    try std.testing.expect(!is_notimeout(handle));

    try std.testing.expectEqual(@as(c_int, OK), idlok(handle, true));
    idcok(handle, false);
    immedok(handle, true);
    try std.testing.expectEqual(@as(c_int, OK), syncok(handle, true));

    try std.testing.expect(is_idlok(handle));
    try std.testing.expect(!is_idcok(handle));
    try std.testing.expect(is_immedok(handle));
    try std.testing.expect(is_syncok(handle));

    win.delay = 0;
    win.notimeout = true;
    try std.testing.expect(is_nodelay(handle));
    try std.testing.expect(is_notimeout(handle));
}

test "newpad and subpad register on the screen and set the pad flag" {
    // The C ABI allocates windows with the C allocator, so the screen uses it
    // too and delscreen frees them consistently.
    const sp = try screen.newterm(allocator, 10, 20);
    defer lifecycle.delscreen(sp);
    lifecycle.setCurrentScreen(sp);

    const pad_handle = newpad(5, 8) orelse return error.Unexpected;
    const pad = windowFrom(pad_handle).?;
    try std.testing.expect(is_pad(pad_handle));
    try std.testing.expectEqual(window.ISPAD, pad.flags);
    // Registered: delwin finds it.
    try sp.delwin(pad);

    const parent_handle = newpad(4, 6) orelse return error.Unexpected;
    const parent = windowFrom(parent_handle).?;
    const sub_handle = subpad(parent_handle, 2, 3, 1, 1) orelse return error.Unexpected;
    try std.testing.expect(is_subwin(sub_handle));
    try std.testing.expect(is_pad(sub_handle));
    try sp.delwin(windowFrom(sub_handle).?);
    try sp.delwin(parent);
}

test "pnoutrefresh copies a pad viewport and caches it" {
    const sp = try screen.newterm(allocator, 6, 10);
    defer lifecycle.delscreen(sp);
    lifecycle.setCurrentScreen(sp);
    defer {
        pad_viewports.deinit(allocator);
        pad_viewports = .{};
    }

    const pad_handle = newpad(6, 10) orelse return error.Unexpected;
    const pad = windowFrom(pad_handle).?;
    defer sp.delwin(pad) catch {};

    try pad.setCell(0, 0, charCell('P'));
    try std.testing.expectEqual(@as(c_int, OK), pnoutrefresh(pad_handle, 0, 0, 1, 2, 2, 5));
    try std.testing.expectEqual(charCell('P'), try sp.newscr.?.getCell(1, 2));
    const viewport = viewportOf(pad);
    try std.testing.expectEqual(@as(i32, 1), viewport.sminrow);
    try std.testing.expectEqual(@as(i32, 2), viewport.smincol);
    try std.testing.expectEqual(@as(i32, 2), viewport.smaxrow);
    try std.testing.expectEqual(@as(i32, 5), viewport.smaxcol);

    // An inverted viewport is ERR and leaves the cache alone.
    try std.testing.expectEqual(@as(c_int, ERR), pnoutrefresh(pad_handle, 0, 0, 3, 0, 2, 5));
    try std.testing.expectEqual(viewport, viewportOf(pad));
}

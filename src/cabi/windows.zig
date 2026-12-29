//! C ABI shims for the WINDOW layer: creation, content edits, line
//! operations, scrolling, touch tracking, window options and refresh.
//!
//! Every export carries the full C signature from include/curses.h and
//! delegates to the merged core: `Screen` owns the window registry
//! (src/core/screen.zig), edits go through src/base/addch.zig, ops.zig and
//! scroll.zig, and terminal output runs through update.doupdate
//! (src/tty/update.zig) over the current SCREEN from src/core/lifecycle.zig.
//! WINDOW pointers are opaque to C and are cast to the merged Window at this
//! boundary. The stdscr forms resolve the current screen's stdscr.
//!
//! The merged WINDOW does not carry C's _idlok, _idcok or _leaveok fields.
//! leaveok is recorded in an unused flag bit and handed to update.Options, so
//! doupdate honors it; idlok and idcok stay stubs because the merged update
//! path takes no such option. _clear rides on the established ops.CLEAR bit.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const addch_mod = @import("../base/addch.zig");
const ops = @import("../base/ops.zig");
const scroll_mod = @import("../base/scroll.zig");
const lifecycle = @import("../core/lifecycle.zig");
const line = @import("../core/line.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const fallback = @import("../gen/fallback.zig");
const putchar = @import("../tty/putchar.zig");
const update = @import("../tty/update.zig");
const terminfo_mod = @import("terminfo.zig");

const WINDOW = cabi.WINDOW;
const Screen = screen.Screen;
const Window = window.Window;
const chtype = cabi.chtype;
const ERR = cabi.ERR;
const OK = cabi.OK;

/// Flag bits standing in for WINDOW fields the merged struct does not carry
/// yet. ops.CLEAR (0x80) is the established precedent; these continue past it.
const LEAVE_OK: u16 = 0x100;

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

/// The current screen's stdscr, or null before initscr.
fn stdscrWindow() ?*Window {
    const sp = lifecycle.currentScreen() orelse return null;
    return sp.stdscr;
}

/// A C int origin as the merged NCURSES_SIZE_T, or null when it cannot fit.
fn originArg(value: c_int) ?line.NCURSES_SIZE_T {
    if (value < 0) return null;
    return std.math.cast(line.NCURSES_SIZE_T, value);
}

/// Map a merged operation result onto the C convention.
fn okOrErr(result: anyerror!void) c_int {
    result catch return ERR;
    return OK;
}

/// A C string argument as a slice, or null for a null pointer.
fn textOf(str: ?[*:0]const u8) ?[]const u8 {
    const text = str orelse return null;
    return std.mem.span(text);
}

// ---------------------------------------------------------------------------
// Window creation and deletion
// ---------------------------------------------------------------------------

export fn newwin(nlines: c_int, ncols: c_int, begin_y: c_int, begin_x: c_int) callconv(.c) ?*WINDOW {
    const sp = lifecycle.currentScreen() orelse return null;
    if (nlines <= 0 or ncols <= 0) return null;
    const begy = originArg(begin_y) orelse return null;
    const begx = originArg(begin_x) orelse return null;
    const win = sp.newWindow(@intCast(nlines), @intCast(ncols), begy, begx) catch return null;
    return windowHandle(win);
}

export fn delwin(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const sp = lifecycle.currentScreen() orelse return ERR;
    sp.delwin(win) catch return ERR;
    return OK;
}

export fn derwin(
    orig: ?*WINDOW,
    nlines: c_int,
    ncols: c_int,
    begy: c_int,
    begx: c_int,
) callconv(.c) ?*WINDOW {
    const parent = windowFrom(orig) orelse return null;
    const sp = lifecycle.currentScreen() orelse return null;
    if (nlines < 0 or ncols < 0) return null;
    const win = sp.newDerwin(parent, @intCast(nlines), @intCast(ncols), begy, begx) catch return null;
    return windowHandle(win);
}

export fn subwin(
    orig: ?*WINDOW,
    nlines: c_int,
    ncols: c_int,
    begy: c_int,
    begx: c_int,
) callconv(.c) ?*WINDOW {
    const parent = windowFrom(orig) orelse return null;
    const sp = lifecycle.currentScreen() orelse return null;
    if (nlines < 0 or ncols < 0) return null;
    const win = sp.newSubwin(parent, @intCast(nlines), @intCast(ncols), begy, begx) catch return null;
    return windowHandle(win);
}

/// C dupwin: a registered window with the same geometry, header fields and
/// cells. A subwindow is duplicated as an independent owned window with the
/// same absolute origin, since the merged registry has no parent duplication.
export fn dupwin(handle: ?*WINDOW) callconv(.c) ?*WINDOW {
    const source = windowFrom(handle) orelse return null;
    const sp = lifecycle.currentScreen() orelse return null;
    const copy = sp.newWindow(source.height(), source.width(), source.begy, source.begx) catch return null;
    copy.cury = source.cury;
    copy.curx = source.curx;
    copy.attrs = source.attrs;
    copy.pair = source.pair;
    copy.background = source.background;
    copy.flags = source.flags;
    copy.scroll_ok = source.scroll_ok;
    copy.delay = source.delay;
    copy.notimeout = source.notimeout;
    for (copy.line, source.line) |*to, *from| {
        @memcpy(to.text, from.text);
        to.firstchar = from.firstchar;
        to.lastchar = from.lastchar;
        to.oldindex = from.oldindex;
    }
    return windowHandle(copy);
}

export fn mvwin(handle: ?*WINDOW, y: c_int, x: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const sp = lifecycle.currentScreen() orelse return ERR;
    sp.moveWindow(win, y, x) catch return ERR;
    return OK;
}

// ---------------------------------------------------------------------------
// Character and string output
// ---------------------------------------------------------------------------

fn addAt(win: *Window, y: c_int, x: c_int, ch: chtype) c_int {
    ops.wmove(win, y, x) catch return ERR;
    const rc = okOrErr(addch_mod.waddch(win, ch));
    immedRefresh(win);
    return rc;
}

fn addStrAt(win: *Window, y: c_int, x: c_int, text: []const u8, limit: c_int) c_int {
    ops.wmove(win, y, x) catch return ERR;
    const rc = okOrErr(addch_mod.waddnstr(win, text, limit));
    immedRefresh(win);
    return rc;
}

/// C immedok: every content change refreshes the window immediately.
fn immedRefresh(win: *Window) void {
    if (win.immedok) _ = wrefresh(windowHandle(win));
}

export fn waddch(handle: ?*WINDOW, ch: chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const rc = okOrErr(addch_mod.waddch(win, ch));
    immedRefresh(win);
    return rc;
}

export fn addch(ch: chtype) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    const rc = okOrErr(addch_mod.waddch(win, ch));
    immedRefresh(win);
    return rc;
}

export fn mvwaddch(handle: ?*WINDOW, y: c_int, x: c_int, ch: chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return addAt(win, y, x, ch);
}

export fn mvaddch(y: c_int, x: c_int, ch: chtype) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return addAt(win, y, x, ch);
}

export fn waddnstr(handle: ?*WINDOW, str: ?[*:0]const u8, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const text = textOf(str) orelse return ERR;
    const rc = okOrErr(addch_mod.waddnstr(win, text, n));
    immedRefresh(win);
    return rc;
}

export fn waddstr(handle: ?*WINDOW, str: ?[*:0]const u8) callconv(.c) c_int {
    return waddnstr(handle, str, -1);
}

export fn mvwaddnstr(
    handle: ?*WINDOW,
    y: c_int,
    x: c_int,
    str: ?[*:0]const u8,
    n: c_int,
) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const text = textOf(str) orelse return ERR;
    return addStrAt(win, y, x, text, n);
}

export fn mvwaddstr(handle: ?*WINDOW, y: c_int, x: c_int, str: ?[*:0]const u8) callconv(.c) c_int {
    return mvwaddnstr(handle, y, x, str, -1);
}

export fn addnstr(str: ?[*:0]const u8, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    const text = textOf(str) orelse return ERR;
    const rc = okOrErr(addch_mod.waddnstr(win, text, n));
    immedRefresh(win);
    return rc;
}

export fn addstr(str: ?[*:0]const u8) callconv(.c) c_int {
    return addnstr(str, -1);
}

export fn mvaddnstr(y: c_int, x: c_int, str: ?[*:0]const u8, n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    const text = textOf(str) orelse return ERR;
    return addStrAt(win, y, x, text, n);
}

export fn mvaddstr(y: c_int, x: c_int, str: ?[*:0]const u8) callconv(.c) c_int {
    return mvaddnstr(y, x, str, -1);
}

// ---------------------------------------------------------------------------
// Cursor movement
// ---------------------------------------------------------------------------

export fn wmove(handle: ?*WINDOW, y: c_int, x: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return okOrErr(ops.wmove(win, y, x));
}

export fn move(y: c_int, x: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return okOrErr(ops.wmove(win, y, x));
}

// ---------------------------------------------------------------------------
// Clearing and erasing
// ---------------------------------------------------------------------------

export fn werase(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.werase(win);
    return OK;
}

export fn erase() callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    ops.werase(win);
    return OK;
}

export fn wclear(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wclear(win);
    return OK;
}

export fn clear() callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    ops.wclear(win);
    return OK;
}

export fn wclrtobot(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return okOrErr(ops.wclrtobot(win));
}

export fn clrtobot() callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return okOrErr(ops.wclrtobot(win));
}

export fn wclrtoeol(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return okOrErr(ops.wclrtoeol(win));
}

export fn clrtoeol() callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return okOrErr(ops.wclrtoeol(win));
}

// ---------------------------------------------------------------------------
// Insert and delete
// ---------------------------------------------------------------------------

export fn winsch(handle: ?*WINDOW, ch: chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return okOrErr(ops.winsch(win, ch));
}

export fn insch(ch: chtype) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return okOrErr(ops.winsch(win, ch));
}

export fn mvwinsch(handle: ?*WINDOW, y: c_int, x: c_int, ch: chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return okOrErr(ops.winsch(win, ch));
}

export fn mvinsch(y: c_int, x: c_int, ch: chtype) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return okOrErr(ops.winsch(win, ch));
}

export fn wdelch(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return okOrErr(ops.wdelch(win));
}

export fn delch() callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return okOrErr(ops.wdelch(win));
}

export fn mvwdelch(handle: ?*WINDOW, y: c_int, x: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return okOrErr(ops.wdelch(win));
}

export fn mvdelch(y: c_int, x: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return okOrErr(ops.wdelch(win));
}

export fn winsdelln(handle: ?*WINDOW, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    scroll_mod.winsdelln(win, n);
    return OK;
}

export fn insdelln(n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    scroll_mod.winsdelln(win, n);
    return OK;
}

// ---------------------------------------------------------------------------
// Scrolling
// ---------------------------------------------------------------------------

export fn wscrl(handle: ?*WINDOW, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return okOrErr(scroll_mod.wscrl(win, n));
}

export fn scroll(handle: ?*WINDOW) callconv(.c) c_int {
    return wscrl(handle, 1);
}

// ---------------------------------------------------------------------------
// Touch tracking and redraw
// ---------------------------------------------------------------------------

export fn touchline(handle: ?*WINDOW, start: c_int, count: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    if (start < 0 or count < 0) return ERR;
    win.touchLine(@intCast(start), @intCast(count)) catch return ERR;
    return OK;
}

export fn touchwin(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    win.touch();
    return OK;
}

export fn untouchwin(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    win.untouch();
    return OK;
}

export fn is_wintouched(handle: ?*WINDOW) callconv(.c) bool {
    const win = windowFrom(handle) orelse return false;
    return win.isTouched();
}

/// C wredrawln: touch the window rows and the matching curscr rows, then
/// invalidate the curscr cells so the next update rewrites them from newscr.
export fn wredrawln(handle: ?*WINDOW, beg: c_int, num: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const sp = lifecycle.currentScreen() orelse return ERR;
    const curscr = sp.curscr orelse return ERR;

    const start: usize = if (beg < 0) 0 else @intCast(beg);
    const count: usize = if (num < 0) 0 else @intCast(num);

    win.touchLine(start, count) catch return ERR;
    const screen_start = @as(i64, @intCast(start)) + win.begy;
    if (screen_start < 0 or screen_start > curscr.maxy) return ERR;
    curscr.touchLine(@intCast(screen_start), count) catch return ERR;

    var end = start + count;
    const rows_left = @as(i64, curscr.maxy) + 1 - win.begy;
    if (rows_left < 0) return OK;
    if (end > @as(usize, @intCast(rows_left))) end = @intCast(rows_left);
    if (end > win.height()) end = win.height();

    const begx: usize = @intCast(win.begx);
    const columns_left = @as(i64, curscr.maxx) + 1 - @as(i64, @intCast(begx));
    const len = @min(win.width(), @as(usize, @intCast(@max(columns_left, 0))));

    var i: usize = start;
    while (i < end) : (i += 1) {
        const row: usize = @intCast(@as(i64, @intCast(i)) + win.begy);
        for (curscr.line[row].text[begx..][0..len]) |*slot| slot.* = line.blankCell();
    }
    return OK;
}

// ---------------------------------------------------------------------------
// Window options
// ---------------------------------------------------------------------------

export fn clearok(handle: ?*WINDOW, bf: bool) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    if (bf) win.flags |= ops.CLEAR else win.flags &= ~ops.CLEAR;
    return OK;
}

export fn scrollok(handle: ?*WINDOW, bf: bool) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    win.scrollok(bf);
    return OK;
}

export fn leaveok(handle: ?*WINDOW, bf: bool) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    if (bf) win.flags |= LEAVE_OK else win.flags &= ~LEAVE_OK;
    return OK;
}

// ---------------------------------------------------------------------------
// Refresh
// ---------------------------------------------------------------------------

/// Physical terminal state kept between updates, like C's _cursrow/_curscol.
var update_state: update.State = .{};

/// Capability indices for one update, resolved from the standard terminfo
/// table positions in the compiled-in fallback data.
fn capIndices() lifecycle.CapsIndices {
    return .{
        .move = .{
            .cr = fallback.caps.strings.cr,
            .cup = fallback.caps.strings.cup,
            .cud1 = fallback.caps.strings.cud1,
            .cub1 = fallback.caps.strings.cub1,
            .cuf1 = fallback.caps.strings.cuf1,
            .cuu1 = fallback.caps.strings.cuu1,
        },
        .attr = terminfo_mod.attribute_indices,
        .enter_am_mode = terminfo_mod.capIndex("smam", .string),
        .exit_am_mode = terminfo_mod.capIndex("rmam", .string),
        .parm_ich = terminfo_mod.capIndex("ich", .string),
        .enter_insert_mode = terminfo_mod.capIndex("smir", .string),
        .exit_insert_mode = terminfo_mod.capIndex("rmir", .string),
        .insert_character = terminfo_mod.capIndex("ich1", .string),
        .acsc = terminfo_mod.capIndex("acsc", .string),
        .clear_screen = fallback.caps.strings.clear,
        .clr_eos = fallback.caps.strings.ed,
        .clr_eol = fallback.caps.strings.el,
        .auto_right_margin = fallback.caps.booleans.am,
    };
}

fn updateCaps(sp: *Screen) ?update.Caps {
    const term = if (sp.termtype) |*value| value else return null;
    return lifecycle.updateCaps(term, capIndices()) catch null;
}

/// C wnoutrefresh's merge of one window into newscr: copy changed cells at the
/// window's screen origin, transfer the clear and leaveok flags, move the
/// queued cursor and consume the source's changed ranges. The merged tree has
/// no public window-to-newscr merge yet, so this follows the private
/// syncWindow in src/core/lifecycle.zig with C's origin offset and flag
/// transfer. Pads need pnoutrefresh's viewport and are rejected here.
fn wnoutrefreshWindow(win: *Window, sp: *Screen) c_int {
    const newscr = sp.newscr orelse return ERR;
    if (win.flags & window.ISPAD != 0) return ERR;
    if (win == newscr) {
        // Copying newscr onto itself only consumes its changed ranges.
        for (win.line) |*row| {
            row.firstchar = line.NOCHANGE;
            row.lastchar = line.NOCHANGE;
        }
        return OK;
    }

    const begy: i64 = win.begy;
    const begx: i64 = win.begx;
    const newscr_maxy: i64 = newscr.maxy;
    var src_row: usize = 0;
    var dst_row: i64 = begy;
    while (src_row <= @as(usize, @intCast(win.maxy)) and dst_row <= newscr_maxy) : ({
        src_row += 1;
        dst_row += 1;
    }) {
        const oline = &win.line[src_row];
        const nline = &newscr.line[@intCast(dst_row)];

        if (oline.firstchar != line.NOCHANGE) {
            var last_src: i64 = oline.lastchar;
            const limit_x: i64 = @min(@as(i64, win.maxx), @as(i64, newscr.maxx) - begx);
            if (last_src > limit_x) last_src = limit_x;

            var src_col: i64 = oline.firstchar;
            var dst_col: i64 = src_col + begx;
            while (src_col <= last_src) : ({
                src_col += 1;
                dst_col += 1;
            }) {
                if (dst_col < 0 or dst_col > newscr.maxx) continue;
                const source_cell = oline.text[@intCast(src_col)];
                const target: usize = @intCast(dst_col);
                if (!putchar.charEqual(source_cell, nline.text[target])) {
                    nline.text[target] = source_cell;
                    addch_mod.changedCell(nline, @intCast(target));
                }
            }
        }
        oline.firstchar = line.NOCHANGE;
        oline.lastchar = line.NOCHANGE;
        oline.oldindex = @intCast(src_row);
    }

    if (ops.isCleared(win)) {
        win.flags &= ~ops.CLEAR;
        newscr.flags |= ops.CLEAR;
    }
    if (win.flags & LEAVE_OK == 0) {
        const y = @as(i64, win.cury) + begy;
        const x = @as(i64, win.curx) + begx;
        newscr.cury = @intCast(@max(@min(y, newscr_maxy), 0));
        newscr.curx = @intCast(@max(@min(x, @as(i64, newscr.maxx)), 0));
    }
    if (win.flags & LEAVE_OK != 0) {
        newscr.flags |= LEAVE_OK;
    } else {
        newscr.flags &= ~LEAVE_OK;
    }
    win.flags &= ~window.HASMOVED;
    return OK;
}

/// C recur_wrefresh (ncurses/base/lib_getch.c): before waiting for input,
/// flush a window that has a changed row or has moved. Pads are never
/// refreshed here. Shared with the wgetch pre-read refresh in cabi/input.zig;
/// it only writes output, so it can never recurse into a read.
pub fn refreshBeforeInput(win: *Window) void {
    if (win.flags & window.ISPAD != 0) return;
    if (!win.isTouched() and (win.flags & window.HASMOVED) == 0) return;
    _ = wrefresh(windowHandle(win));
}

export fn wnoutrefresh(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const sp = lifecycle.currentScreen() orelse return ERR;
    return wnoutrefreshWindow(win, sp);
}

export fn doupdate() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    var caps = updateCaps(sp) orelse return ERR;

    var buffer: [4096]u8 = undefined;
    const file = std.Io.File{ .handle = sp.output_fd, .flags = .{ .nonblocking = false } };
    var file_writer = file.writerStreaming(processIo(), &buffer);

    var colors = terminfo_mod.ColorEmitter{
        .writer = &file_writer.interface,
        .term = if (sp.termtype) |*value| value else null,
    };
    caps.attr_hooks = .{
        .color = colors.hook(),
        .expand = terminfo_mod.expandVidAttributes,
    };

    const leave = if (sp.newscr) |newscr| newscr.flags & LEAVE_OK != 0 else false;
    update.doupdate(
        &file_writer.interface,
        sp,
        caps,
        .{ .leaveok = leave },
        &update_state,
    ) catch return ERR;
    if (colors.failed) return ERR;
    file_writer.interface.flush() catch return ERR;
    return OK;
}

export fn wrefresh(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const sp = lifecycle.currentScreen() orelse return ERR;

    // Refreshing curscr repaints the whole screen from newscr.
    if (sp.curscr == win) {
        win.flags |= ops.CLEAR;
        return doupdate();
    }
    if (wnoutrefreshWindow(win, sp) == ERR) return ERR;
    const result = doupdate();
    win.flags &= ~ops.CLEAR;
    return result;
}

export fn refresh() callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wrefresh(windowHandle(win));
}

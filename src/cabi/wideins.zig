//! C ABI shims for wide insert (wins_wch, wins_nwstr, wins_wstr and their
//! ins/mv/mvw forms) and for the wide cell conversions setcchar/getcchar.
//!
//! Every export carries the full C signature from include/curses.h and
//! delegates to the merged core: src/base/addch.zig for cell placement,
//! rendering and changed-range bookkeeping, src/base/ops.zig for the narrow
//! winsch fallback, src/core/cchar.zig for the cell conversions and
//! src/core/line.zig rows for the shifted cells. WINDOW pointers are opaque
//! to C and are cast to the merged Window at this boundary, and the stdscr
//! forms resolve the current screen's stdscr.
//!
//! The insert path follows ncurses lib_insch.c and widechar/lib_ins_wch.c:
//! the row shifts right by the character's display width, the base cell lands
//! at the cursor and the following cells are tagged as continuation cells.
//! The changed range runs from the cursor to the right edge. Inserting at the
//! right edge keeps the base cell and still reports OK, and once the cursor is
//! past the edge the insert is a no-op that reports OK, exactly like C's
//! `if (win->_curx <= win->_maxx)` guard. Inserting a string inserts each
//! character in turn and restores the cursor once at the end.
//!
//! wins_nwstr keeps the ncurses 6.4 length rule: a non-positive n inserts the
//! whole string, a positive n limits the count.
//!
//! Display widths come from libc wcwidth, the same policy C ncurses uses
//! (`_nc_wacs_width`), injected into the merged paths so tests can pin it.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const addch_mod = @import("../base/addch.zig");
const ops = @import("../base/ops.zig");
const attr = @import("../core/attr.zig");
const cchar = @import("../core/cchar.zig");
const cell = @import("../core/cell.zig");
const lifecycle = @import("../core/lifecycle.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");

const WINDOW = cabi.WINDOW;
const Window = window.Window;
const cchar_t = cell.cchar_t;
const chtype = cabi.chtype;
const wchar_t = cell.wchar_t;
const attr_t = cell.attr_t;
const pair_t = cchar.pair_t;
const ERR = cabi.ERR;
const OK = cabi.OK;

/// libc width policy for one wide character (C `wcwidth`).
extern "c" fn wcwidth(wc: c_int) c_int;

fn widthOf(ch: wchar_t) c_int {
    return wcwidth(ch);
}

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

fn windowFrom(handle: ?*WINDOW) ?*Window {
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

/// The C `w*` shape on stdscr.
fn onStdscr(comptime f: anytype, args: anytype) c_int {
    const win = stdscrWindow() orelse return ERR;
    return @call(.auto, f, .{win} ++ args);
}

/// The C `mv*` shape on stdscr: move, then run the window form.
fn movedOnStdscr(y: c_int, x: c_int, comptime f: anytype, args: anytype) c_int {
    const win = stdscrWindow() orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return @call(.auto, f, .{win} ++ args);
}

/// The C `mvw*` shape: cast the opaque WINDOW, move, then run the window form.
fn movedOnWindow(handle: ?*WINDOW, y: c_int, x: c_int, comptime f: anytype, args: anytype) c_int {
    const win = windowFrom(handle) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return @call(.auto, f, .{win} ++ args);
}

fn positionLegal(win: *const Window) bool {
    return win.maxy >= 0 and win.maxx >= 0 and
        win.cury >= 0 and win.curx >= 0 and
        win.cury <= win.maxy and win.curx <= win.maxx;
}

fn sizeMax() line.NCURSES_SIZE_T {
    return std.math.maxInt(line.NCURSES_SIZE_T);
}

// ---------------------------------------------------------------------------
// Wide insert: _nc_insert_wch
// ---------------------------------------------------------------------------

/// C _nc_insert_wch with an injectable width policy: shift the row right by
/// the wide character's display width and store the base cell at the cursor
/// with tagged continuation cells after it. A negative width falls back to
/// the narrow winsch path. The cursor advances by the width; wins_wch
/// restores it afterwards.
fn insertWchWidth(win: *Window, wch: ?*const cchar_t, width: cchar.WidthFn) c_int {
    const source = wch orelse return ERR;
    const measured = width(source.chars[0]);
    if (measured < 0) {
        // C winsch(win, (chtype) CharOf(CHDEREF(wch))).
        return okOrErr(ops.winsch(win, attr.CharOf(@as(chtype, @bitCast(source.chars[0])))));
    }
    const cells: usize = if (measured == 0) 1 else @intCast(measured);

    // C: past the right edge nothing is inserted and the code stays OK.
    if (win.curx > win.maxx) return OK;
    if (!positionLegal(win)) return ERR;

    const y: usize = @intCast(win.cury);
    const x: usize = @intCast(win.curx);
    const maxx: usize = @intCast(win.maxx);
    const row = &win.line[y];

    addch_mod.changedToEol(row, win.curx, win.maxx);

    // Right shift down to the cursor. C reads before the row when cells
    // exceeds x + 1; those cells are overwritten below, so they are skipped.
    var i = maxx;
    while (i > x) : (i -= 1) {
        if (i >= cells) row.text[i] = row.text[i - cells];
    }

    // A multi-column character is stored the way the merged add path stores
    // it: the base cell tagged as base, every continuation a tagged copy.
    row.text[i] = addch_mod.render(win, source.*);
    if (cells > 1) {
        var ext: usize = 1;
        while (ext < cells) : (ext += 1) {
            if (i + ext > maxx) break;
            row.text[i + ext] = row.text[i];
            cchar.setWidecExt(&row.text[i + ext], @intCast(ext));
        }
        cchar.setWidecExt(&row.text[i], 0);
    }
    win.curx = @intCast(@min(x + cells, @as(usize, @intCast(sizeMax()))));
    return OK;
}

fn insertWchCore(win: *Window, wch: ?*const cchar_t) c_int {
    return insertWchWidth(win, wch, widthOf);
}

/// C wins_wch: insert one wide cell and leave the cursor where it was.
fn winsWchWidth(win: *Window, wch: ?*const cchar_t, width: cchar.WidthFn) c_int {
    const oy = win.cury;
    const ox = win.curx;
    defer {
        win.cury = oy;
        win.curx = ox;
    }
    return insertWchWidth(win, wch, width);
}

fn winsWchCore(win: *Window, wch: ?*const cchar_t) c_int {
    return winsWchWidth(win, wch, widthOf);
}

// ---------------------------------------------------------------------------
// Insert narrow cells: _nc_insert_ch without winsch's cursor restore
// ---------------------------------------------------------------------------

/// C _nc_insert_ch for one cell. ops.winsch wraps the same work in a cursor
/// save/restore, which is wrong inside a string insert (every character would
/// land at the same spot), and its insertCh is private to ops.zig.
fn insertCh(win: *Window, ch: chtype) void {
    switch (ch) {
        '\t' => {
            if (win.curx < 0) return;
            const x: usize = @intCast(win.curx);
            var count = addch_mod.tabsize - (x % addch_mod.tabsize);
            while (count > 0) : (count -= 1) insertCh(win, ' ');
        },
        '\n', '\r', '\x08' => {
            // C ignores the result of _nc_waddch_nosync here.
            addch_mod.waddchNosync(win, addch_mod.cellFromCh(ch)) catch {};
        },
        else => {
            const ch8 = attr.CharOf(ch);
            if (std.ascii.isPrint(ch8) or (attr.AttrOf(ch) & attr.A_ALTCHARSET) != 0) {
                insertNarrowCell(win, ch);
            } else if (std.ascii.isControl(ch8)) {
                const expanded = addch_mod.unctrl(ch8);
                for (expanded.slice()) |byte| insertCh(win, attr.AttrOf(ch) | @as(chtype, byte));
            }
        },
    }
}

/// One printable cell: shift the row right by one and store it, advancing the
/// cursor. At or past the right edge C inserts nothing.
fn insertNarrowCell(win: *Window, ch: chtype) void {
    if (!positionLegal(win)) return;
    const y: usize = @intCast(win.cury);
    const x: usize = @intCast(win.curx);
    const maxx: usize = @intCast(win.maxx);
    const row = &win.line[y];

    addch_mod.changedToEol(row, win.curx, win.maxx);
    var i = maxx;
    while (i > x) : (i -= 1) row.text[i] = row.text[i - 1];
    row.text[x] = addch_mod.render(win, addch_mod.cellFromCh(ch));
    if (win.curx < sizeMax()) win.curx += 1;
}

// ---------------------------------------------------------------------------
// Wide string insert: wins_nwstr
// ---------------------------------------------------------------------------

/// C wins_nwstr with an injectable width policy: insert each wide character in
/// turn and restore the cursor once at the end. Non-7-bit characters and
/// characters whose width is not one go through the wide insert, the rest
/// through the narrow one. A non-positive n inserts the whole string.
fn insertNwstrWidth(win: *Window, wstr: ?[*]const wchar_t, n: c_int, width: cchar.WidthFn) c_int {
    const str = wstr orelse return ERR;
    const limit: usize = if (n < 1) std.math.maxInt(usize) else @intCast(n);

    const oy = win.cury;
    const ox = win.curx;
    defer {
        win.cury = oy;
        win.curx = ox;
    }

    var i: usize = 0;
    while (str[i] != 0 and i < limit) : (i += 1) {
        const ch = str[i];
        const len = width(ch);
        const seven_bit = ch >= 0 and ch <= 0x7f;
        const code: c_int = if ((len >= 0 and len != 1) or !seven_bit) wide: {
            // C SetChar zeroes the cell, stores the one character with
            // A_NORMAL and pair 0 through setcchar, then inserts it.
            var tmp = std.mem.zeroes(cchar_t);
            tmp.chars[0] = ch;
            break :wide insertWchWidth(win, &tmp, width);
        } else narrow: {
            insertCh(win, @bitCast(ch));
            break :narrow OK;
        };
        if (code != OK) return code;
    }
    return OK;
}

fn insertNwstrCore(win: *Window, wstr: ?[*]const wchar_t, n: c_int) c_int {
    return insertNwstrWidth(win, wstr, n, widthOf);
}

fn insertWstrCore(win: *Window, wstr: ?[*]const wchar_t) c_int {
    return insertNwstrCore(win, wstr, -1);
}

// ---------------------------------------------------------------------------
// setcchar / getcchar
// ---------------------------------------------------------------------------

/// C setcchar: build a wide cell from a NUL-terminated wide string. The
/// extended pair in `opts`, when given, wins over the pair argument.
fn setccharImpl(
    wcval: ?*cchar_t,
    wch: ?[*]const wchar_t,
    attrs: attr_t,
    pair_arg: pair_t,
    opts: ?*const anyopaque,
    width: cchar.WidthFn,
) c_int {
    const dest = wcval orelse return ERR;
    const str = wch orelse return ERR;
    var pair: i32 = pair_arg;
    if (opts) |o| pair = @as(*const c_int, @ptrCast(@alignCast(o))).*;
    cchar.setcchar(dest, std.mem.sliceTo(str, 0), attrs, pair, width) catch return ERR;
    return OK;
}

/// C getcchar: with a null wch report the buffer length the cell needs;
/// otherwise copy the wide string plus its NUL and report attributes and
/// pair. The extended pair is written back through `opts` when given.
fn getccharImpl(
    wcval: ?*const cchar_t,
    wch: ?[*]wchar_t,
    attrs: ?*attr_t,
    pair_arg: ?*pair_t,
    opts: ?*anyopaque,
) c_int {
    const source = wcval orelse return ERR;
    const out = wch orelse return @intCast(cchar.getccharLen(source));
    const at = attrs orelse return ERR;
    const pr = pair_arg orelse return ERR;

    // C writes at most CCHARW_MAX characters and the NUL; the caller's buffer
    // contract is getccharLen, which never exceeds that.
    const got = cchar.getcchar(source, out[0 .. cchar.CCHARW_MAX + 1]) catch |err| switch (err) {
        error.NegativePair => {
            // C has already copied the string and stored the outputs; only
            // the return code is ERR.
            const raw = cchar.getPair(source.*);
            at.* = attr.AttrOf(source.attr);
            if (opts) |o| @as(*c_int, @ptrCast(@alignCast(o))).* = raw;
            pr.* = cchar.limitPairs(raw);
            return ERR;
        },
        // BufferTooSmall cannot happen with the CCHARW_MAX + 1 slice; the
        // remaining error belongs to setcchar only.
        else => return ERR,
    };
    at.* = got.attrs;
    if (opts) |o| @as(*c_int, @ptrCast(@alignCast(o))).* = got.ext_pair;
    pr.* = got.pair;
    return OK;
}

export fn setcchar(
    wcval: ?*cchar_t,
    wch: ?[*]const wchar_t,
    attrs: attr_t,
    pair: pair_t,
    opts: ?*const anyopaque,
) callconv(.c) c_int {
    return setccharImpl(wcval, wch, attrs, pair, opts, widthOf);
}

export fn getcchar(
    wcval: ?*const cchar_t,
    wch: ?[*]wchar_t,
    attrs: ?*attr_t,
    pair: ?*pair_t,
    opts: ?*anyopaque,
) callconv(.c) c_int {
    return getccharImpl(wcval, wch, attrs, pair, opts);
}

// ---------------------------------------------------------------------------
// Exports
// ---------------------------------------------------------------------------

export fn wins_wch(handle: ?*WINDOW, wch: ?*const cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return winsWchCore(win, wch);
}

export fn wins_nwstr(handle: ?*WINDOW, wstr: ?[*]const wchar_t, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return insertNwstrCore(win, wstr, n);
}

export fn wins_wstr(handle: ?*WINDOW, wstr: ?[*]const wchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return insertWstrCore(win, wstr);
}

export fn ins_wch(wch: ?*const cchar_t) callconv(.c) c_int {
    return onStdscr(winsWchCore, .{wch});
}

export fn ins_nwstr(wstr: ?[*]const wchar_t, n: c_int) callconv(.c) c_int {
    return onStdscr(insertNwstrCore, .{ wstr, n });
}

export fn ins_wstr(wstr: ?[*]const wchar_t) callconv(.c) c_int {
    return onStdscr(insertWstrCore, .{wstr});
}

export fn mvins_wch(y: c_int, x: c_int, wch: ?*const cchar_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, winsWchCore, .{wch});
}

export fn mvins_nwstr(y: c_int, x: c_int, wstr: ?[*]const wchar_t, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, insertNwstrCore, .{ wstr, n });
}

export fn mvins_wstr(y: c_int, x: c_int, wstr: ?[*]const wchar_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, insertWstrCore, .{wstr});
}

export fn mvwins_wch(handle: ?*WINDOW, y: c_int, x: c_int, wch: ?*const cchar_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, winsWchCore, .{wch});
}

export fn mvwins_nwstr(
    handle: ?*WINDOW,
    y: c_int,
    x: c_int,
    wstr: ?[*]const wchar_t,
    n: c_int,
) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, insertNwstrCore, .{ wstr, n });
}

export fn mvwins_wstr(handle: ?*WINDOW, y: c_int, x: c_int, wstr: ?[*]const wchar_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, insertWstrCore, .{wstr});
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Deterministic wcwidth stand-in: combining marks are zero, CJK is two,
/// everything else is one.
fn testWidth(ch: wchar_t) c_int {
    if (ch == 0) return 0;
    if (ch >= 0x0300 and ch <= 0x036f) return 0;
    if (ch >= 0x4e00 and ch <= 0x9fff) return 2;
    return 1;
}

fn wideCellOf(ch: wchar_t) cchar_t {
    var c = std.mem.zeroes(cchar_t);
    c.chars[0] = ch;
    return c;
}

test "wide insert shifts the row right and tags continuation cells" {
    const win = try window.create(std.testing.allocator, 1, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    try addch_mod.waddnstr(win, "ABCDEFG", -1);
    win.untouch();
    try ops.wmove(win, 0, 2);

    const cjk = wideCellOf(0x6f22);
    try std.testing.expectEqual(OK, insertWchWidth(win, &cjk, testWidth));
    // The cursor advanced by the display width of the character.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.curx);

    const row = win.line[0].text;
    try std.testing.expectEqual(@as(wchar_t, 'A'), row[0].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'B'), row[1].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), row[2].chars[0]);
    try std.testing.expect(cchar.isWidecBase(row[2]));
    // The continuation carries the base cell and the ext tag in its attr.
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), row[3].chars[0]);
    try std.testing.expect(cchar.isWidecExt(row[3]));
    try std.testing.expectEqual(@as(wchar_t, 'C'), row[4].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'D'), row[5].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'E'), row[6].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'F'), row[7].chars[0]);
    // The dirty range covers the cursor through the right edge.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.line[0].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 7), win.line[0].lastchar);
}

test "wide insert at the right edge keeps the base cell and restores the cursor" {
    const win = try window.create(std.testing.allocator, 1, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    win.untouch();
    try addch_mod.waddnstr(win, "ABCDEFG", -1);
    try ops.wmove(win, 0, 7);

    const cjk = wideCellOf(0x6f22);
    try std.testing.expectEqual(OK, winsWchWidth(win, &cjk, testWidth));
    // wins_wch leaves the cursor where it was, as C does.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 7), win.curx);
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), win.line[0].text[7].chars[0]);
    try std.testing.expect(cchar.isWidecBase(win.line[0].text[7]));

    // Past the edge the insert is a no-op that still reports OK.
    win.curx = 8;
    const before = win.line[0].text[7];
    try std.testing.expectEqual(OK, insertWchWidth(win, &cjk, testWidth));
    try std.testing.expectEqual(before, win.line[0].text[7]);
}

test "wide insert of a combining mark takes one cell" {
    const win = try window.create(std.testing.allocator, 1, 6, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    win.untouch();
    try addch_mod.waddnstr(win, "abc", -1);
    try ops.wmove(win, 0, 1);

    const mark = wideCellOf(0x0301);
    try std.testing.expectEqual(OK, insertWchWidth(win, &mark, testWidth));
    // C bumps a zero width to one cell and inserts it as its own cell.
    try std.testing.expectEqual(@as(wchar_t, 0x0301), win.line[0].text[1].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'b'), win.line[0].text[2].chars[0]);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);
}

test "wide string insert places characters in order and restores the cursor" {
    const win = try window.create(std.testing.allocator, 1, 12, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    win.untouch();
    try addch_mod.waddnstr(win, "abcdef", -1);
    try ops.wmove(win, 0, 0);

    const text = [_]wchar_t{ 'X', 0x6f22, 'Y', 0 };
    try std.testing.expectEqual(OK, insertNwstrWidth(win, &text, -1, testWidth));
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);

    const row = win.line[0].text;
    try std.testing.expectEqual(@as(wchar_t, 'X'), row[0].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), row[1].chars[0]);
    try std.testing.expect(cchar.isWidecBase(row[1]));
    try std.testing.expect(cchar.isWidecExt(row[2]));
    try std.testing.expectEqual(@as(wchar_t, 'Y'), row[3].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'a'), row[4].chars[0]);

    // A positive n limits the number of inserted characters.
    try std.testing.expectEqual(OK, insertNwstrWidth(win, &text, 1, testWidth));
    try std.testing.expectEqual(@as(wchar_t, 'X'), row[0].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'X'), row[1].chars[0]);
}

test "wide string insert of a null or empty string" {
    const win = try window.create(std.testing.allocator, 1, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try std.testing.expectEqual(ERR, insertNwstrWidth(win, null, -1, testWidth));
    const empty = [_]wchar_t{0};
    try std.testing.expectEqual(OK, insertNwstrWidth(win, &empty, -1, testWidth));
}

test "setcchar and getcchar shims round trip through the merged cell" {
    var c: cchar_t = undefined;
    try std.testing.expectEqual(
        OK,
        setccharImpl(&c, &[_]wchar_t{'Q'}, attr.A_BOLD, 5, null, testWidth),
    );
    try std.testing.expectEqual(@as(wchar_t, 'Q'), c.chars[0]);
    try std.testing.expectEqual(attr.A_BOLD | attr.ColorPair(5), c.attr);

    var out: [cchar.CCHARW_MAX + 1]wchar_t = undefined;
    var at: attr_t = 0;
    var pr: pair_t = 0;
    try std.testing.expectEqual(OK, getccharImpl(&c, &out, &at, &pr, null));
    try std.testing.expectEqual(attr.A_BOLD | attr.ColorPair(5), at);
    try std.testing.expectEqual(@as(pair_t, 5), pr);
    try std.testing.expectEqual(@as(wchar_t, 'Q'), out[0]);
    try std.testing.expectEqual(@as(wchar_t, 0), out[1]);

    // A null destination or source is ERR; the length query needs only wcval.
    try std.testing.expectEqual(ERR, setccharImpl(null, &[_]wchar_t{'Q'}, 0, 0, null, testWidth));
    try std.testing.expectEqual(ERR, setccharImpl(&c, null, 0, 0, null, testWidth));
    try std.testing.expectEqual(@as(c_int, 2), getccharImpl(&c, null, null, null, null));
    try std.testing.expectEqual(ERR, getccharImpl(null, &out, &at, &pr, null));
    try std.testing.expectEqual(ERR, getccharImpl(&c, &out, null, &pr, null));
    try std.testing.expectEqual(ERR, getccharImpl(&c, &out, &at, null, null));
}

test "setcchar and getcchar carry the extended pair through opts" {
    var c: cchar_t = undefined;
    var ext: c_int = 300;
    try std.testing.expectEqual(
        OK,
        setccharImpl(&c, &[_]wchar_t{'Q'}, 0, 7, &ext, testWidth),
    );
    // The opts pair wins over the pair argument.
    try std.testing.expectEqual(@as(c_int, 300), c.ext_color);

    var got: c_int = 0;
    var out: [cchar.CCHARW_MAX + 1]wchar_t = undefined;
    var at: attr_t = 0;
    var pr: pair_t = 0;
    try std.testing.expectEqual(OK, getccharImpl(&c, &out, &at, &pr, &got));
    try std.testing.expectEqual(@as(c_int, 300), got);
    try std.testing.expectEqual(@as(pair_t, 300), pr);
}

test "getcchar reports a negative pair after copying" {
    var c = std.mem.zeroes(cchar_t);
    c.ext_color = -5;
    var out: [cchar.CCHARW_MAX + 1]wchar_t = undefined;
    var at: attr_t = 0;
    var pr: pair_t = 0;
    try std.testing.expectEqual(ERR, getccharImpl(&c, &out, &at, &pr, null));
    try std.testing.expectEqual(@as(pair_t, -5), pr);
    try std.testing.expectEqual(@as(wchar_t, 0), out[0]);
}

//! C ABI shims for the wide-character and string-content families: wide add
//! (wadd_wch, waddnwstr), chtype string add (waddchnstr), narrow string
//! insert, narrow and wide reads (inch/innstr, in_wch/in_wchnstr/inwstr), wide
//! input (get_wch/get_wstr) and the echo_wchar forms.
//!
//! Every export carries the full C signature from include/curses.h and
//! delegates to the merged core: src/base/addch.zig for the wide add cell
//! placement and the chtype string copy, src/base/ops.zig for the narrow
//! insert, Window.getCell for the read families and src/core/mb.zig for the
//! UTF-8 conversion of wide input and of the byte strings the reads produce.
//! WINDOW pointers are opaque to C and are cast to the merged Window at this
//! boundary, and the stdscr forms resolve the current screen's stdscr.
//!
//! Display widths come from libc wcwidth, the same policy C ncurses uses
//! (`_nc_wacs_width`), injected into the merged add path.
//!
//! Wide input reads bytes through the exported wgetch so it shares the
//! process input context (FIFO, key trie, pushback) that cabi/input.zig owns;
//! the merged core keeps that state private to that module. That context has
//! a single meta flag with no getter, so a wide read enables 8-bit
//! transparency and restores the default (off) afterwards.
//!
//! The wide insert family (wins_wch, wins_wstr, wins_nwstr and their mv/mvw
//! forms) stays stubbed: the merged ops.zig has no wide insert path yet.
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
const mb = @import("../core/mb.zig");
const window = @import("../core/window.zig");
const tries = @import("../input/tries.zig");

const WINDOW = cabi.WINDOW;
const Window = window.Window;
const cchar_t = cell.cchar_t;
const chtype = cabi.chtype;
const wchar_t = cell.wchar_t;
const ERR = cabi.ERR;
const OK = cabi.OK;

/// C `wint_t`: a 32-bit code unit (int on Darwin, unsigned int on Linux).
const wint_t = c_uint;

// ---------------------------------------------------------------------------
// C entry points this module re-enters
// ---------------------------------------------------------------------------

// The merged input and refresh contexts live in cabi/input.zig and
// cabi/windows.zig as module-private state. Wide input and echo need the same
// state, so they call the exported C symbols instead of keeping a second copy.
extern "c" fn wgetch(win: ?*WINDOW) c_int;
extern "c" fn meta(win: ?*WINDOW, flag: bool) c_int;
extern "c" fn ungetch(ch: c_int) c_int;
extern "c" fn wrefresh(win: ?*WINDOW) c_int;

/// libc width policy for one wide character (C `wcwidth`).
extern "c" fn wcwidth(wc: c_int) c_int;

fn widthOf(ch: wchar_t) c_int {
    return wcwidth(ch);
}

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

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

/// A cursor in the merged window as unsigned indices, or null when the
/// position is not legal (C's failed CHECK_POSITION).
fn cursorPos(win: *const Window) ?struct { y: usize, x: usize } {
    if (win.maxy < 0 or win.maxx < 0) return null;
    if (win.cury < 0 or win.curx < 0) return null;
    if (win.cury > win.maxy or win.curx > win.maxx) return null;
    return .{ .y = @intCast(win.cury), .x = @intCast(win.curx) };
}

/// Run `f(win, args...)` after moving the cursor, the C `mvw*` shape:
/// `wmove(...) == ERR ? ERR : f(...)`.
fn moved(win: *Window, y: c_int, x: c_int, comptime f: anytype, args: anytype) c_int {
    ops.wmove(win, y, x) catch return ERR;
    return @call(.auto, f, .{win} ++ args);
}

/// The C `w*` shape on stdscr.
fn onStdscr(comptime f: anytype, args: anytype) c_int {
    const win = stdscrWindow() orelse return ERR;
    return @call(.auto, f, .{win} ++ args);
}

/// The C `mv*` shape on stdscr: move, then run the window form.
fn movedOnStdscr(y: c_int, x: c_int, comptime f: anytype, args: anytype) c_int {
    const win = stdscrWindow() orelse return ERR;
    return moved(win, y, x, f, args);
}

/// The C `mvw*` shape: cast the opaque WINDOW, move, then run the window form.
fn movedOnWindow(handle: ?*WINDOW, y: c_int, x: c_int, comptime f: anytype, args: anytype) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return moved(win, y, x, f, args);
}

// ---------------------------------------------------------------------------
// Wide add: wadd_wch, waddnwstr and the chtype string copy
// ---------------------------------------------------------------------------

/// C wadd_wch with an injectable width policy.
fn addWchWidth(win: *Window, wch: ?*const cchar_t, width: cchar.WidthFn) c_int {
    const source = wch orelse return ERR;
    return okOrErr(addch_mod.waddWch(win, source.*, width));
}

fn addWchCore(win: *Window, wch: ?*const cchar_t) c_int {
    return addWchWidth(win, wch, widthOf);
}

/// C waddnwstr: one wide character at a time through wadd_wch, stopping at
/// the NUL or the n-th character and on the first add failure.
fn addNwstrWidth(win: *Window, wstr: ?[*]const wchar_t, n: c_int, width: cchar.WidthFn) c_int {
    const str = wstr orelse return ERR;
    var left: usize = if (n < 0) std.math.maxInt(usize) else @intCast(n);
    var i: usize = 0;
    var result: c_int = OK;
    while (str[i] != 0 and left > 0) : ({
        i += 1;
        left -= 1;
    }) {
        // C SetChar: one wide character, A_NORMAL, pair 0.
        var ch = std.mem.zeroes(cchar_t);
        ch.chars[0] = str[i];
        addch_mod.waddWch(win, ch, width) catch {
            result = ERR;
            break;
        };
    }
    return result;
}

fn addNwstrCore(win: *Window, wstr: ?[*]const wchar_t, n: c_int) c_int {
    return addNwstrWidth(win, wstr, n, widthOf);
}

fn addWstrCore(win: *Window, wstr: ?[*]const wchar_t) c_int {
    return addNwstrCore(win, wstr, -1);
}

/// Length of a C cchar_t array: the count before the first NUL cell (C
/// _nc_wchstrlen).
fn wchstrLen(astr: [*]const cchar_t) usize {
    var len: usize = 0;
    while (astr[len].chars[0] != 0) len += 1;
    return len;
}

/// C wadd_wchnstr: copy cells from the cursor without moving it or wrapping,
/// clipping to the end of the line, tagging continuation cells and widening
/// the dirty range. Orphaned continuation cells of an overwritten character
/// are reset to blanks, as in lib_add_wch.c.
fn addWchnstrWidth(win: *Window, astr: ?[*]const cchar_t, n: c_int, width: cchar.WidthFn) c_int {
    const source = astr orelse return ERR;
    const pos = cursorPos(win) orelse return ERR;
    const maxx: usize = @intCast(win.maxx);
    const x_start = pos.x;

    var count: usize = if (n < 0) wchstrLen(source) else @intCast(n);
    const room = maxx + 1 - x_start;
    if (count > room) count = room;
    if (count == 0) return OK;

    const row = &win.line[pos.y];
    var start = x_start;
    var end = x_start + count - 1;

    // Reset the orphaned cells of a multi-column character that reaches up to
    // the new string's location.
    if (x_start > 0 and cchar.isWidecExt(row.text[x_start])) {
        var i: usize = 0;
        while (i <= x_start) : (i += 1) {
            if (!cchar.isWidecExt(row.text[x_start - i])) {
                start -= i;
                var j = i;
                while (j > 0) : (j -= 1) {
                    row.text[x_start - j] = addch_mod.render(win, line.blankCell());
                }
                break;
            }
        }
    }

    var x = x_start;
    var i: usize = 0;
    while (i < count and source[i].chars[0] != 0 and x <= maxx) : (i += 1) {
        if (cchar.isWidecExt(source[i])) continue;

        const raw = width(source[i].chars[0]);
        const fits = @as(i64, @intCast(x)) + raw - 1 <= @as(i64, @intCast(maxx));
        if (!fits) break;

        const len: usize = if (raw > 1) @intCast(raw) else 1;
        row.text[x] = addch_mod.render(win, source[i]);
        var j: usize = 0;
        while (j < len) : (j += 1) {
            if (j != 0) row.text[x + j] = row.text[x];
            cchar.setWidecExt(&row.text[x + j], @intCast(j));
        }
        x += len;
        end += len - 1;
    }

    // Orphaned continuation cells after the copied string become blanks.
    while (x <= maxx and cchar.isWidecExt(row.text[x])) {
        row.text[x] = addch_mod.render(win, line.blankCell());
        end += 1;
        x += 1;
    }

    addch_mod.changedRange(row, @intCast(start), @intCast(@min(end, maxx)));
    return OK;
}

fn addWchnstrCore(win: *Window, astr: ?[*]const cchar_t, n: c_int) c_int {
    return addWchnstrWidth(win, astr, n, widthOf);
}

fn addWchstrCore(win: *Window, astr: ?[*]const cchar_t) c_int {
    return addWchnstrCore(win, astr, -1);
}

/// C waddchnstr over a caller array: n cells, or up to the first NUL when
/// negative. The merged core does the clamped copy.
fn addChnstrCore(win: *Window, astr: ?[*]const chtype, n: c_int) c_int {
    const source = astr orelse return ERR;
    var len: usize = 0;
    if (n < 0) {
        while (source[len] != 0) len += 1;
    } else {
        const room: usize = if (win.maxx >= win.curx and win.curx >= 0)
            @intCast(@as(i32, win.maxx) - win.curx + 1)
        else
            0;
        len = @min(@as(usize, @intCast(n)), room);
    }
    return okOrErr(addch_mod.waddchnstr(win, source[0..len], n));
}

fn addChstrCore(win: *Window, astr: ?[*]const chtype) c_int {
    return addChnstrCore(win, astr, -1);
}

export fn wadd_wch(handle: ?*WINDOW, wch: ?*const cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return addWchCore(win, wch);
}

export fn add_wch(wch: ?*const cchar_t) callconv(.c) c_int {
    return onStdscr(addWchCore, .{wch});
}

export fn mvadd_wch(y: c_int, x: c_int, wch: ?*const cchar_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, addWchCore, .{wch});
}

export fn mvwadd_wch(handle: ?*WINDOW, y: c_int, x: c_int, wch: ?*const cchar_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, addWchCore, .{wch});
}

export fn waddnwstr(handle: ?*WINDOW, wstr: ?[*]const wchar_t, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return addNwstrCore(win, wstr, n);
}

export fn addnwstr(wstr: ?[*]const wchar_t, n: c_int) callconv(.c) c_int {
    return onStdscr(addNwstrCore, .{ wstr, n });
}

export fn mvaddnwstr(y: c_int, x: c_int, wstr: ?[*]const wchar_t, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, addNwstrCore, .{ wstr, n });
}

export fn mvwaddnwstr(handle: ?*WINDOW, y: c_int, x: c_int, wstr: ?[*]const wchar_t, n: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, addNwstrCore, .{ wstr, n });
}

export fn waddwstr(handle: ?*WINDOW, wstr: ?[*]const wchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return addWstrCore(win, wstr);
}

export fn addwstr(wstr: ?[*]const wchar_t) callconv(.c) c_int {
    return onStdscr(addWstrCore, .{wstr});
}

export fn mvaddwstr(y: c_int, x: c_int, wstr: ?[*]const wchar_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, addWstrCore, .{wstr});
}

export fn mvwaddwstr(handle: ?*WINDOW, y: c_int, x: c_int, wstr: ?[*]const wchar_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, addWstrCore, .{wstr});
}

export fn wadd_wchnstr(handle: ?*WINDOW, astr: ?[*]const cchar_t, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return addWchnstrCore(win, astr, n);
}

export fn add_wchnstr(astr: ?[*]const cchar_t, n: c_int) callconv(.c) c_int {
    return onStdscr(addWchnstrCore, .{ astr, n });
}

export fn mvadd_wchnstr(y: c_int, x: c_int, astr: ?[*]const cchar_t, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, addWchnstrCore, .{ astr, n });
}

export fn mvwadd_wchnstr(handle: ?*WINDOW, y: c_int, x: c_int, astr: ?[*]const cchar_t, n: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, addWchnstrCore, .{ astr, n });
}

export fn wadd_wchstr(handle: ?*WINDOW, astr: ?[*]const cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return addWchstrCore(win, astr);
}

export fn add_wchstr(astr: ?[*]const cchar_t) callconv(.c) c_int {
    return onStdscr(addWchstrCore, .{astr});
}

export fn mvadd_wchstr(y: c_int, x: c_int, astr: ?[*]const cchar_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, addWchstrCore, .{astr});
}

export fn mvwadd_wchstr(handle: ?*WINDOW, y: c_int, x: c_int, astr: ?[*]const cchar_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, addWchstrCore, .{astr});
}

export fn waddchnstr(handle: ?*WINDOW, astr: ?[*]const chtype, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return addChnstrCore(win, astr, n);
}

export fn addchnstr(astr: ?[*]const chtype, n: c_int) callconv(.c) c_int {
    return onStdscr(addChnstrCore, .{ astr, n });
}

export fn mvaddchnstr(y: c_int, x: c_int, astr: ?[*]const chtype, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, addChnstrCore, .{ astr, n });
}

export fn mvwaddchnstr(handle: ?*WINDOW, y: c_int, x: c_int, astr: ?[*]const chtype, n: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, addChnstrCore, .{ astr, n });
}

export fn waddchstr(handle: ?*WINDOW, astr: ?[*]const chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return addChstrCore(win, astr);
}

export fn addchstr(astr: ?[*]const chtype) callconv(.c) c_int {
    return onStdscr(addChstrCore, .{astr});
}

export fn mvaddchstr(y: c_int, x: c_int, astr: ?[*]const chtype) callconv(.c) c_int {
    return movedOnStdscr(y, x, addChstrCore, .{astr});
}

export fn mvwaddchstr(handle: ?*WINDOW, y: c_int, x: c_int, astr: ?[*]const chtype) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, addChstrCore, .{astr});
}

// ---------------------------------------------------------------------------
// Insert narrow strings: winsnstr / winsstr
// ---------------------------------------------------------------------------

fn insNstrCore(win: *Window, str: ?[*:0]const u8, n: c_int) c_int {
    const text = textOf(str) orelse return ERR;
    ops.winsnstr(win, text, n);
    return OK;
}

fn insStrCore(win: *Window, str: ?[*:0]const u8) c_int {
    return insNstrCore(win, str, -1);
}

export fn winsnstr(handle: ?*WINDOW, str: ?[*:0]const u8, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return insNstrCore(win, str, n);
}

export fn winsstr(handle: ?*WINDOW, str: ?[*:0]const u8) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return insStrCore(win, str);
}

export fn insnstr(str: ?[*:0]const u8, n: c_int) callconv(.c) c_int {
    return onStdscr(insNstrCore, .{ str, n });
}

export fn insstr(str: ?[*:0]const u8) callconv(.c) c_int {
    return onStdscr(insStrCore, .{str});
}

export fn mvinsnstr(y: c_int, x: c_int, str: ?[*:0]const u8, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, insNstrCore, .{ str, n });
}

export fn mvinsstr(y: c_int, x: c_int, str: ?[*:0]const u8) callconv(.c) c_int {
    return movedOnStdscr(y, x, insStrCore, .{str});
}

export fn mvwinsnstr(handle: ?*WINDOW, y: c_int, x: c_int, str: ?[*:0]const u8, n: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, insNstrCore, .{ str, n });
}

export fn mvwinsstr(handle: ?*WINDOW, y: c_int, x: c_int, str: ?[*:0]const u8) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, insStrCore, .{str});
}

// ---------------------------------------------------------------------------
// Narrow reads: winch / winchnstr / winnstr
// ---------------------------------------------------------------------------

/// C winch's cell conversion: the low character byte plus the attribute word
/// (color pair bits included).
fn chtypeOf(ch: cell.NCURSES_CH_T) chtype {
    return (@as(chtype, @bitCast(ch.chars[0])) & attr.A_CHARTEXT) | ch.attr;
}

/// The cell at the cursor as a chtype, or 0 for an illegal position.
fn charAt(win: *const Window) chtype {
    const pos = cursorPos(win) orelse return 0;
    return chtypeOf(win.line[pos.y].text[pos.x]);
}

/// C winchnstr: copy chtype cells from the cursor to the end of the line, at
/// most n of them, then terminate. The cursor does not move.
fn inchNstrCore(win: *Window, out: ?[*]chtype, n: c_int) c_int {
    const dest = out orelse return ERR;
    const pos = cursorPos(win) orelse return ERR;
    const maxx: usize = @intCast(win.maxx);
    var i: usize = 0;
    while ((n < 0 or i < @as(usize, @intCast(n))) and pos.x + i <= maxx) : (i += 1) {
        dest[i] = chtypeOf(win.line[pos.y].text[pos.x + i]);
    }
    dest[i] = 0;
    return @intCast(i);
}

fn inchstrCore(win: *Window, out: ?[*]chtype) c_int {
    return inchNstrCore(win, out, -1);
}

/// C winnstr: encode the cells from the cursor into multibyte bytes, skipping
/// continuation cells, until n bytes are stored or the line ends.
fn innstrCore(win: *Window, out: ?[*]u8, n: c_int) c_int {
    const dest = out orelse return ERR;
    const pos = cursorPos(win) orelse return ERR;
    const maxx: usize = @intCast(win.maxx);
    var col = pos.x;
    const limit: usize = if (n < 0) maxx - col + 1 else @intCast(n);

    var i: usize = 0;
    while (i < limit) {
        const ch = win.line[pos.y].text[col];
        if (!cchar.isWidecExt(ch)) {
            var k: usize = 0;
            encode: while (k < ch.chars.len and ch.chars[k] != 0) : (k += 1) {
                var encoded: [mb.max_bytes]u8 = undefined;
                const len = mb.wctomb(&encoded, ch.chars[k]) catch break :encode;
                if (i + len > limit) {
                    dest[i] = 0;
                    return @intCast(i);
                }
                for (encoded[0..len]) |byte| {
                    dest[i] = byte;
                    i += 1;
                }
            }
        }
        if (col == maxx) break;
        col += 1;
    }
    dest[i] = 0;
    return @intCast(i);
}

fn instrCore(win: *Window, out: ?[*]u8) c_int {
    return innstrCore(win, out, -1);
}

export fn winch(handle: ?*WINDOW) callconv(.c) chtype {
    // C winch returns 0, not ERR, for a null window.
    const win = windowFrom(handle) orelse return 0;
    return charAt(win);
}

export fn inch() callconv(.c) chtype {
    const win = stdscrWindow() orelse return 0;
    return charAt(win);
}

export fn mvinch(y: c_int, x: c_int) callconv(.c) chtype {
    const win = stdscrWindow() orelse return @bitCast(ERR);
    ops.wmove(win, y, x) catch return @bitCast(ERR);
    return charAt(win);
}

export fn mvwinch(handle: ?*WINDOW, y: c_int, x: c_int) callconv(.c) chtype {
    const win = windowFrom(handle) orelse return @bitCast(ERR);
    ops.wmove(win, y, x) catch return @bitCast(ERR);
    return charAt(win);
}

export fn winchnstr(handle: ?*WINDOW, out: ?[*]chtype, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return inchNstrCore(win, out, n);
}

export fn inchnstr(out: ?[*]chtype, n: c_int) callconv(.c) c_int {
    return onStdscr(inchNstrCore, .{ out, n });
}

export fn mvinchnstr(y: c_int, x: c_int, out: ?[*]chtype, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, inchNstrCore, .{ out, n });
}

export fn mvwinchnstr(handle: ?*WINDOW, y: c_int, x: c_int, out: ?[*]chtype, n: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, inchNstrCore, .{ out, n });
}

export fn winchstr(handle: ?*WINDOW, out: ?[*]chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return inchstrCore(win, out);
}

export fn inchstr(out: ?[*]chtype) callconv(.c) c_int {
    return onStdscr(inchstrCore, .{out});
}

export fn mvinchstr(y: c_int, x: c_int, out: ?[*]chtype) callconv(.c) c_int {
    return movedOnStdscr(y, x, inchstrCore, .{out});
}

export fn mvwinchstr(handle: ?*WINDOW, y: c_int, x: c_int, out: ?[*]chtype) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, inchstrCore, .{out});
}

export fn winnstr(handle: ?*WINDOW, out: ?[*]u8, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return innstrCore(win, out, n);
}

export fn innstr(out: ?[*]u8, n: c_int) callconv(.c) c_int {
    return onStdscr(innstrCore, .{ out, n });
}

export fn mvinnstr(y: c_int, x: c_int, out: ?[*]u8, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, innstrCore, .{ out, n });
}

export fn mvwinnstr(handle: ?*WINDOW, y: c_int, x: c_int, out: ?[*]u8, n: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, innstrCore, .{ out, n });
}

export fn winstr(handle: ?*WINDOW, out: ?[*]u8) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return instrCore(win, out);
}

export fn instr(out: ?[*]u8) callconv(.c) c_int {
    return onStdscr(instrCore, .{out});
}

export fn mvinstr(y: c_int, x: c_int, out: ?[*]u8) callconv(.c) c_int {
    return movedOnStdscr(y, x, instrCore, .{out});
}

export fn mvwinstr(handle: ?*WINDOW, y: c_int, x: c_int, out: ?[*]u8) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, instrCore, .{out});
}

// ---------------------------------------------------------------------------
// Wide reads: win_wch / win_wchnstr / winnwstr
// ---------------------------------------------------------------------------

/// C win_wch: the cell at the cursor.
fn winWchCore(win: *Window, out: ?*cchar_t) c_int {
    const dest = out orelse return ERR;
    const pos = cursorPos(win) orelse return ERR;
    dest.* = win.line[pos.y].text[pos.x];
    return OK;
}

/// C win_wchnstr: copy base cells from the cursor, skipping continuation
/// cells, at most n of them, then terminate with a zero cell.
fn winWchnstrCore(win: *Window, out: ?[*]cchar_t, n: c_int) c_int {
    const dest = out orelse return ERR;
    const pos = cursorPos(win) orelse return ERR;
    const maxx: usize = @intCast(win.maxx);

    // C uses maxx - col (not + 1), leaving the last column out.
    const limit = maxx - pos.x;
    const count: usize = if (n < 0) limit else @min(@as(usize, @intCast(n)), limit);

    var j: usize = 0;
    var k: usize = 0;
    while (j < count) : (j += 1) {
        const ch = win.line[pos.y].text[pos.x + j];
        if (j == 0 or !cchar.isWidecExt(ch) or cchar.isWidecBase(ch)) {
            dest[k] = ch;
            k += 1;
        }
    }
    dest[k] = std.mem.zeroes(cchar_t);
    return OK;
}

fn winWchstrCore(win: *Window, out: ?[*]cchar_t) c_int {
    return winWchnstrCore(win, out, -1);
}

/// C winnwstr: collect the wide characters of the cells from the cursor into
/// n slots, skipping continuation cells, and terminate. When the limit is hit
/// mid-cell only complete characters are kept; storing nothing is ERR.
fn winNwstrCore(win: *Window, out: ?[*]wchar_t, n: c_int) c_int {
    const dest = out orelse return ERR;
    const pos = cursorPos(win) orelse return ERR;
    const maxx: usize = @intCast(win.maxx);
    const limit: i64 = n;

    var count: i32 = 0;
    var last: i32 = 0;
    var col = pos.x;
    while (@as(i64, count) < limit) {
        const ch = win.line[pos.y].text[col];
        if (!cchar.isWidecExt(ch)) {
            var inx: usize = 0;
            while (inx < ch.chars.len and ch.chars[inx] != 0) : (inx += 1) {
                if (@as(i64, count) + 1 > limit) {
                    count = if (last == 0) ERR else last;
                    break;
                }
                dest[@intCast(count)] = ch.chars[inx];
                count += 1;
            }
            if (count == ERR) break;
        }
        last = count;
        if (col == maxx) break;
        col += 1;
    }
    if (count > 0) dest[@intCast(count)] = 0;
    return count;
}

/// C winwstr: winnwstr with room for every remaining cell, OK unless ERR.
fn winWstrCore(win: *Window, out: ?[*]wchar_t) c_int {
    const dest = out orelse return ERR;
    if (win.maxy < 0 or win.maxx < 0) return ERR;
    if (win.curx < 0 or win.curx > win.maxx) return ERR;
    const limit: c_int = @as(c_int, @intCast(cell.default_ccharw_max)) *
        (@as(c_int, win.maxx) - win.curx + 1);
    return if (winNwstrCore(win, dest, limit) == ERR) ERR else OK;
}

export fn win_wch(handle: ?*WINDOW, out: ?*cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return winWchCore(win, out);
}

export fn in_wch(out: ?*cchar_t) callconv(.c) c_int {
    return onStdscr(winWchCore, .{out});
}

export fn mvin_wch(y: c_int, x: c_int, out: ?*cchar_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, winWchCore, .{out});
}

export fn mvwin_wch(handle: ?*WINDOW, y: c_int, x: c_int, out: ?*cchar_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, winWchCore, .{out});
}

export fn win_wchnstr(handle: ?*WINDOW, out: ?[*]cchar_t, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return winWchnstrCore(win, out, n);
}

export fn in_wchnstr(out: ?[*]cchar_t, n: c_int) callconv(.c) c_int {
    return onStdscr(winWchnstrCore, .{ out, n });
}

export fn mvin_wchnstr(y: c_int, x: c_int, out: ?[*]cchar_t, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, winWchnstrCore, .{ out, n });
}

export fn mvwin_wchnstr(handle: ?*WINDOW, y: c_int, x: c_int, out: ?[*]cchar_t, n: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, winWchnstrCore, .{ out, n });
}

export fn win_wchstr(handle: ?*WINDOW, out: ?[*]cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return winWchstrCore(win, out);
}

export fn in_wchstr(out: ?[*]cchar_t) callconv(.c) c_int {
    return onStdscr(winWchstrCore, .{out});
}

export fn mvin_wchstr(y: c_int, x: c_int, out: ?[*]cchar_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, winWchstrCore, .{out});
}

export fn mvwin_wchstr(handle: ?*WINDOW, y: c_int, x: c_int, out: ?[*]cchar_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, winWchstrCore, .{out});
}

export fn winnwstr(handle: ?*WINDOW, out: ?[*]wchar_t, n: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return winNwstrCore(win, out, n);
}

export fn innwstr(out: ?[*]wchar_t, n: c_int) callconv(.c) c_int {
    return onStdscr(winNwstrCore, .{ out, n });
}

export fn mvinnwstr(y: c_int, x: c_int, out: ?[*]wchar_t, n: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, winNwstrCore, .{ out, n });
}

export fn mvwinnwstr(handle: ?*WINDOW, y: c_int, x: c_int, out: ?[*]wchar_t, n: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, winNwstrCore, .{ out, n });
}

export fn winwstr(handle: ?*WINDOW, out: ?[*]wchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return winWstrCore(win, out);
}

export fn inwstr(out: ?[*]wchar_t) callconv(.c) c_int {
    return onStdscr(winWstrCore, .{out});
}

export fn mvinwstr(y: c_int, x: c_int, out: ?[*]wchar_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, winWstrCore, .{out});
}

export fn mvwinwstr(handle: ?*WINDOW, y: c_int, x: c_int, out: ?[*]wchar_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, winWstrCore, .{out});
}

// ---------------------------------------------------------------------------
// Wide input: get_wch / unget_wch / get_wstr
// ---------------------------------------------------------------------------

/// The wgetch-backed byte source for one wide read.
const WgetchReader = struct {
    win: *Window,

    fn read(self: WgetchReader) c_int {
        return wgetch(windowHandle(self.win));
    }
};

/// Decode one wide character from the byte stream through mb.mbtowc. A key
/// code passes straight through with KEY_CODE_YES, as C wget_wch does.
fn decodeWch(reader: anytype, result: *wint_t) c_int {
    var buffer: [mb.max_bytes]u8 = undefined;
    var count: usize = 0;
    while (true) {
        const code = reader.read();
        if (code == ERR) return ERR;
        if (code >= tries.KEY_MIN) {
            result.* = @bitCast(code);
            return tries.KEY_CODE_YES;
        }
        buffer[count] = @intCast(code & 0xff);
        count += 1;
        const decoded = mb.mbtowc(buffer[0..count]) catch |err| switch (err) {
            error.Truncated => {
                if (count == buffer.len) return ERR;
                continue;
            },
            error.InvalidUtf8 => return ERR,
        };
        if (decoded) |wc| {
            result.* = @bitCast(wc.value);
            return OK;
        }
        return ERR;
    }
}

/// C wget_wch: decode one wide character from wgetch's byte stream. The
/// merged input context has one meta flag and no getter, so 8-bit
/// transparency is enabled for the read and the default restored after.
fn getWchCore(win: *Window, result: ?*wint_t) c_int {
    const out = result orelse return ERR;
    _ = meta(null, true);
    defer _ = meta(null, false);
    return decodeWch(WgetchReader{ .win = win }, out);
}

/// C getstr limit: 2048 bytes by default, one reserved for the NUL.
fn getstrLimit(n: c_int) usize {
    const limit: usize = 2048 - 1;
    if (n < 0) return limit;
    return @min(@as(usize, @intCast(n)), limit);
}

/// C wgetn_wstr: collect wide characters into the caller's wint_t buffer,
/// stopping at a newline, at a KEY_DOWN/KEY_ENTER code or at the length
/// limit. Backspace and KEY_EOL drop the last character or the whole line.
fn getNWstrCore(win: *Window, str: ?[*]wint_t, maxlen: c_int) c_int {
    const out = str orelse return ERR;
    const limit = getstrLimit(maxlen);
    var length: usize = 0;
    out[0] = 0;
    var last: c_int = OK;
    while (true) {
        var value: wint_t = 0;
        const code = getWchCore(win, &value);
        last = code;
        if (code == ERR) break;
        const ch: wchar_t = @bitCast(value);
        if (code == tries.KEY_CODE_YES) {
            if (ch == tries.KEY_DOWN or ch == tries.KEY_ENTER) break;
            if (ch == tries.KEY_LEFT or ch == tries.KEY_BACKSPACE) {
                if (length > 0) length -= 1;
            } else if (ch == tries.KEY_EOL) {
                length = 0;
            }
            out[length] = 0;
            continue;
        }
        if (ch == '\r' or ch == '\n') break;
        if (length >= limit) continue;
        out[length] = value;
        length += 1;
        out[length] = 0;
    }
    if (last == ERR) {
        if (length == 0) {
            out[0] = @bitCast(@as(c_int, -1));
            out[1] = 0;
        }
        return ERR;
    }
    return OK;
}

fn getWstrCore(win: *Window, str: ?[*]wint_t) c_int {
    return getNWstrCore(win, str, -1);
}

/// C unget_wch: encode the wide character as UTF-8 and push the bytes back in
/// reverse so they replay in order.
fn ungetWchCore(wch: wchar_t) c_int {
    var buffer: [mb.max_bytes]u8 = undefined;
    const len = mb.wctomb(&buffer, wch) catch return ERR;
    var i: usize = len;
    while (i > 0) {
        i -= 1;
        if (ungetch(buffer[i]) == ERR) return ERR;
    }
    return OK;
}

export fn wget_wch(handle: ?*WINDOW, result: ?*wint_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return getWchCore(win, result);
}

export fn get_wch(result: ?*wint_t) callconv(.c) c_int {
    return onStdscr(getWchCore, .{result});
}

export fn mvget_wch(y: c_int, x: c_int, result: ?*wint_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, getWchCore, .{result});
}

export fn mvwget_wch(handle: ?*WINDOW, y: c_int, x: c_int, result: ?*wint_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, getWchCore, .{result});
}

export fn unget_wch(wch: wchar_t) callconv(.c) c_int {
    return ungetWchCore(wch);
}

export fn wgetn_wstr(handle: ?*WINDOW, str: ?[*]wint_t, maxlen: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return getNWstrCore(win, str, maxlen);
}

export fn getn_wstr(str: ?[*]wint_t, maxlen: c_int) callconv(.c) c_int {
    return onStdscr(getNWstrCore, .{ str, maxlen });
}

export fn mvgetn_wstr(y: c_int, x: c_int, str: ?[*]wint_t, maxlen: c_int) callconv(.c) c_int {
    return movedOnStdscr(y, x, getNWstrCore, .{ str, maxlen });
}

export fn mvwgetn_wstr(handle: ?*WINDOW, y: c_int, x: c_int, str: ?[*]wint_t, maxlen: c_int) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, getNWstrCore, .{ str, maxlen });
}

export fn wget_wstr(handle: ?*WINDOW, str: ?[*]wint_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return getWstrCore(win, str);
}

export fn get_wstr(str: ?[*]wint_t) callconv(.c) c_int {
    return onStdscr(getWstrCore, .{str});
}

export fn mvget_wstr(y: c_int, x: c_int, str: ?[*]wint_t) callconv(.c) c_int {
    return movedOnStdscr(y, x, getWstrCore, .{str});
}

export fn mvwget_wstr(handle: ?*WINDOW, y: c_int, x: c_int, str: ?[*]wint_t) callconv(.c) c_int {
    return movedOnWindow(handle, y, x, getWstrCore, .{str});
}

// ---------------------------------------------------------------------------
// Echo: echochar / echo_wchar
// ---------------------------------------------------------------------------

/// C wechochar: add the chtype, then refresh the window when the add worked.
fn wechoCharCore(win: *Window, ch: chtype) c_int {
    if (okOrErr(addch_mod.waddch(win, ch)) == ERR) return ERR;
    return wrefresh(windowHandle(win));
}

/// C wecho_wchar: add the wide cell, then refresh when the add worked.
fn wechoWcharCore(win: *Window, wch: ?*const cchar_t) c_int {
    if (addWchCore(win, wch) == ERR) return ERR;
    return wrefresh(windowHandle(win));
}

export fn wechochar(handle: ?*WINDOW, ch: chtype) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return wechoCharCore(win, ch);
}

export fn echochar(ch: chtype) callconv(.c) c_int {
    return onStdscr(wechoCharCore, .{ch});
}

export fn wecho_wchar(handle: ?*WINDOW, wch: ?*const cchar_t) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return wechoWcharCore(win, wch);
}

export fn echo_wchar(wch: ?*const cchar_t) callconv(.c) c_int {
    return onStdscr(wechoWcharCore, .{wch});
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

test "wide add stores a CJK base with a continuation and appends marks" {
    const win = try window.create(std.testing.allocator, 2, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    win.untouch();

    const text = [_]wchar_t{ 0x6f22, 'e', 0x0301, 0 };
    try std.testing.expectEqual(OK, addNwstrWidth(win, &text, -1, testWidth));

    const base = try win.getCell(0, 0);
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), base.chars[0]);
    try std.testing.expect(cchar.isWidecBase(base));
    try std.testing.expect(cchar.isWidecExt(try win.getCell(0, 1)));

    // The combining mark lands in the second slot of the preceding cell.
    const mark = try win.getCell(0, 2);
    try std.testing.expectEqual(@as(wchar_t, 'e'), mark.chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 0x0301), mark.chars[1]);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);
}

test "wide add respects the n limit and a NUL" {
    const win = try window.create(std.testing.allocator, 1, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    const text = [_]wchar_t{ 'a', 'b', 'c', 0, 'd' };
    try std.testing.expectEqual(OK, addNwstrWidth(win, &text, 2, testWidth));
    try std.testing.expectEqual(@as(wchar_t, 'a'), (try win.getCell(0, 0)).chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'b'), (try win.getCell(0, 1)).chars[0]);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);

    try std.testing.expectEqual(OK, addNwstrWidth(win, &text, -1, testWidth));
    try std.testing.expectEqual(@as(wchar_t, 'a'), (try win.getCell(0, 2)).chars[0]);
    // d after the NUL is never added: a, b, c fill columns 2 to 4.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), win.curx);
}

test "wide string copy skips continuation cells and keeps the cursor" {
    const win = try window.create(std.testing.allocator, 1, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    try ops.wmove(win, 0, 1);

    var source = [_]cchar_t{ std.mem.zeroes(cchar_t), std.mem.zeroes(cchar_t), std.mem.zeroes(cchar_t) };
    source[0].chars = .{ 0x6f22, 0, 0, 0, 0 };
    source[1].chars = .{ 'x', 0, 0, 0, 0 };
    source[2].chars = .{ 'y', 0, 0, 0, 0 };

    try std.testing.expectEqual(OK, addWchnstrWidth(win, &source, -1, testWidth));
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), (try win.getCell(0, 1)).chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 'x'), (try win.getCell(0, 3)).chars[0]);
    // The cursor did not move.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.curx);
}

test "narrow and wide reads walk from the cursor" {
    const win = try window.create(std.testing.allocator, 1, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try addch_mod.waddnstr(win, "ab", -1);
    const wide = [_]wchar_t{ 0x6f22, 0 };
    try std.testing.expectEqual(OK, addNwstrWidth(win, &wide, -1, testWidth));
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.curx);
    try ops.wmove(win, 0, 0);

    var chars: [5]chtype = undefined;
    try std.testing.expectEqual(@as(c_int, 4), inchNstrCore(win, &chars, 4));
    try std.testing.expectEqual(@as(chtype, 'a'), chars[0]);
    try std.testing.expectEqual(@as(chtype, 'b'), chars[1]);
    // The wide character occupies a base cell and a tagged continuation.
    try std.testing.expect(cchar.isWidecBase(win.line[0].text[2]));
    try std.testing.expect(cchar.isWidecExt(win.line[0].text[3]));
    try std.testing.expectEqual(@as(chtype, 0), chars[4]);

    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(@as(c_int, 5), innstrCore(win, &bytes, 5));
    try std.testing.expectEqualStrings("ab\xe6\xbc\xa2", bytes[0..5]);

    var wide_out: [8]wchar_t = undefined;
    try std.testing.expectEqual(@as(c_int, 3), winNwstrCore(win, &wide_out, 3));
    try std.testing.expectEqual(@as(wchar_t, 'a'), wide_out[0]);
    try std.testing.expectEqual(@as(wchar_t, 'b'), wide_out[1]);
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), wide_out[2]);
    try std.testing.expectEqual(@as(wchar_t, 0), wide_out[3]);

    var cells: [4]cchar_t = undefined;
    try std.testing.expectEqual(OK, winWchnstrCore(win, &cells, 3));
    try std.testing.expectEqual(@as(wchar_t, 'a'), cells[0].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), cells[2].chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 0), cells[3].chars[0]);
}

const ScriptReader = struct {
    values: []const c_int,
    pos: usize = 0,

    fn read(self: *ScriptReader) c_int {
        if (self.pos == self.values.len) return ERR;
        const value = self.values[self.pos];
        self.pos += 1;
        return value;
    }
};

test "wide input decodes UTF-8 and passes key codes through" {
    var script = ScriptReader{ .values = &.{ 0xE6, 0xBC, 0xA2 } };
    var out: wint_t = 0;
    try std.testing.expectEqual(OK, decodeWch(&script, &out));
    try std.testing.expectEqual(@as(wint_t, 0x6f22), out);

    var ascii = ScriptReader{ .values = &.{'A'} };
    try std.testing.expectEqual(OK, decodeWch(&ascii, &out));
    try std.testing.expectEqual(@as(wint_t, 'A'), out);

    var key = ScriptReader{ .values = &.{tries.KEY_UP} };
    try std.testing.expectEqual(tries.KEY_CODE_YES, decodeWch(&key, &out));
    try std.testing.expectEqual(@as(wint_t, @intCast(tries.KEY_UP)), out);

    // An invalid sequence is ERR, not a partial character.
    var invalid = ScriptReader{ .values = &.{ 0xE6, 'x' } };
    try std.testing.expectEqual(ERR, decodeWch(&invalid, &out));
}

test "getstr limit reserves the NUL and caps long requests" {
    try std.testing.expectEqual(@as(usize, 2047), getstrLimit(-1));
    try std.testing.expectEqual(@as(usize, 4), getstrLimit(4));
    try std.testing.expectEqual(@as(usize, 0), getstrLimit(0));
    try std.testing.expectEqual(@as(usize, 2047), getstrLimit(100000));
}

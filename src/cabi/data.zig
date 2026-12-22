//! C ABI data symbols: the public variables include/curses.h declares.
//!
//! The staged header is the non-reentrant flavor (`NCURSES_REENTRANT` is 0),
//! so it declares plain data symbols (`extern NCURSES_EXPORT_VAR(WINDOW *)
//! stdscr;`, `extern NCURSES_EXPORT_VAR(int) LINES;`, ...) instead of the
//! wrapped `_nc_*` accessor functions a reentrant build would use. The
//! `NCURSES_SP_FUNCS` declarations are visible, but the header resets
//! `NCURSES_SP_FUNCS` to 0 before any macro reads it, so nothing compiled
//! against it references `_nc_stdscr`-style accessors. This module exports
//! the variables themselves.
//!
//! `publish` refreshes the exports from the current SCREEN: the stdscr,
//! curscr and newscr window pointers, LINES and COLS, TABSIZE, COLORS and
//! COLOR_PAIRS, ttytype and cur_term. src/cabi/lifecycle.zig calls it from
//! initscr, newterm, set_term and delscreen. resizeterm() lives in
//! src/cabi/misc.zig, outside this change, so LINES and COLS are not
//! republished after a resize yet.
//!
//! Data symbols are outside the function stub generator: tools/gen_cabi.py
//! only scans `NCURSES_EXPORT(...) name(` declarations. tools/cabi_implemented.txt
//! is therefore unchanged. tools/symbol_diff.py counts an implemented name
//! only when the manifest entry is also a `T` symbol of the built library,
//! and a data symbol never is. These exports link because
//! src/cabi/lifecycle.zig, already listed in tools/cabi_modules.txt, imports
//! this module.
//!
//! Known gaps against C, all from state that lives outside this module:
//! - ESCDELAY has no per-screen storage in the merged tree, so `publish`
//!   leaves it alone. set_escdelay() keeps a separate private value in
//!   src/cabi/terminfo.zig; direct assignments to the exported ESCDELAY still
//!   work as in C.
//! - TABSIZE mirrors stdscr's per-window tab width, the value addch actually
//!   expands, rather than the global set_tabsize() writes in C.
//! - COLORS and COLOR_PAIRS come from the terminfo entry at screen selection;
//!   C fills them in start_color().
//! - acs_map holds the portable ASCII fallback. The terminfo acs_chars
//!   capability is not consumed because the core has no ACS initialization
//!   yet.
//! - term.h's terminfo name tables (boolnames, strcodes, ...) are not
//!   exported here.

const std = @import("std");
const cabi = @import("../cabi.zig");
const fallback = @import("../gen/fallback.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");

const WINDOW = cabi.WINDOW;
const Screen = screen.Screen;
const Window = window.Window;
const chtype = cabi.chtype;

/// C `stdscr`: the default window of the current screen.
export var stdscr: ?*WINDOW = null;

/// C `curscr`: the window holding what the terminal shows.
export var curscr: ?*WINDOW = null;

/// C `newscr`: the window doupdate builds before writing.
export var newscr: ?*WINDOW = null;

/// C `ttytype`: the terminal's name list, NUL terminated (NAMESIZE bytes).
export var ttytype: [256]u8 = @splat(0);

/// C `COLORS`: the number of colors the terminal supports.
export var COLORS: c_int = 0;

/// C `COLOR_PAIRS`: the number of color pairs the terminal supports.
export var COLOR_PAIRS: c_int = 0;

/// C `COLS`: the current screen's width.
export var COLS: c_int = 0;

/// C `LINES`: the current screen's height.
export var LINES: c_int = 0;

/// C `ESCDELAY`: milliseconds wgetch waits after an ESC.
export var ESCDELAY: c_int = 1000;

/// C `TABSIZE`: the tab stop width addch expands.
export var TABSIZE: c_int = 8;

/// C `cur_term`: term.h's TERMINAL pointer. The merged tree has no TERMINAL
/// type, so this is the current SCREEN cast, enough for the non-null checks
/// C code performs through the opaque header type.
export var cur_term: ?*anyopaque = null;

/// C `acs_map`: the alternate character set table, 128 entries indexed by the
/// ACS_* macros.
export var acs_map: [128]chtype = initAcsMap();

/// Identity table with the portable ASCII glyphs for the ACS_* entries, the
/// same stand-in src/core/box.zig uses before a terminal exists.
fn initAcsMap() [128]chtype {
    var map: [128]chtype = undefined;
    for (&map, 0..) |*entry, index| entry.* = @intCast(index);
    map['l'] = '+'; // ACS_ULCORNER
    map['m'] = '+'; // ACS_LLCORNER
    map['k'] = '+'; // ACS_URCORNER
    map['j'] = '+'; // ACS_LRCORNER
    map['t'] = '+'; // ACS_LTEE
    map['u'] = '+'; // ACS_RTEE
    map['v'] = '+'; // ACS_BTEE
    map['w'] = '+'; // ACS_TTEE
    map['q'] = '-'; // ACS_HLINE
    map['x'] = '|'; // ACS_VLINE
    map['n'] = '+'; // ACS_PLUS
    map['o'] = '-'; // ACS_S1
    map['s'] = '_'; // ACS_S9
    map['`'] = '+'; // ACS_DIAMOND
    map['a'] = ':'; // ACS_CKBOARD
    map['f'] = '\''; // ACS_DEGREE
    map['g'] = '#'; // ACS_PLMINUS
    map['~'] = 'o'; // ACS_BULLET
    map['0'] = '#'; // ACS_BLOCK
    map['h'] = '#'; // ACS_BOARD
    map['i'] = '#'; // ACS_LANTERN
    map[','] = '<'; // ACS_LARROW
    map['+'] = '>'; // ACS_RARROW
    map['.'] = 'v'; // ACS_DARROW
    map['-'] = '^'; // ACS_UARROW
    return map;
}

fn windowHandle(win: ?*Window) ?*WINDOW {
    const handle = win orelse return null;
    return @ptrCast(handle);
}

/// A terminfo numeric capability, clamped to non-negative, or 0.
fn capNumber(sp: *Screen, index: usize) c_int {
    const term = if (sp.termtype) |*value| value else return 0;
    const value = term.numbers[index];
    return if (value > 0) value else 0;
}

/// Copy the screen's terminal name list into ttytype, NUL terminated.
fn setTtytype(sp: *Screen) void {
    const term = if (sp.termtype) |*value| value else {
        ttytype[0] = 0;
        return;
    };
    const length = @min(term.names.len, ttytype.len - 1);
    @memcpy(ttytype[0..length], term.names[0..length]);
    ttytype[length] = 0;
}

/// Refresh the exported variables from `sp`, or clear the screen-owned ones
/// when no screen is current. TABSIZE and ESCDELAY are process globals in C
/// and survive delscreen, so they keep their values.
pub fn publish(sp: ?*Screen) void {
    if (sp) |current| {
        stdscr = windowHandle(current.stdscr);
        curscr = windowHandle(current.curscr);
        newscr = windowHandle(current.newscr);
        LINES = @intCast(current.lines);
        COLS = @intCast(current.columns);
        if (current.stdscr) |win| TABSIZE = @intCast(win.tabsize);
        COLORS = capNumber(current, fallback.caps.numbers.colors);
        COLOR_PAIRS = capNumber(current, fallback.caps.numbers.pairs);
        setTtytype(current);
        cur_term = @ptrCast(current);
        return;
    }
    stdscr = null;
    curscr = null;
    newscr = null;
    LINES = 0;
    COLS = 0;
    COLORS = 0;
    COLOR_PAIRS = 0;
    ttytype[0] = 0;
    cur_term = null;
}

const testing = std.testing;

test "publish mirrors the current screen into the public variables" {
    const lifecycle = @import("../core/lifecycle.zig");
    const setup = @import("../tinfo/setup.zig");
    const env: setup.Env = .{ .pairs = &.{
        .{ .name = "TERM", .value = "xterm" },
    } };

    const sp = try lifecycle.setupScreen(testing.allocator, testing.io, env, .{});
    defer lifecycle.delscreen(sp);

    publish(sp);
    try testing.expectEqual(@as(c_int, 24), LINES);
    try testing.expectEqual(@as(c_int, 80), COLS);
    try testing.expect(stdscr != null);
    try testing.expectEqual(@as(?*WINDOW, @ptrCast(sp.stdscr.?)), stdscr);
    try testing.expectEqual(@as(c_int, 8), TABSIZE);
    try testing.expect(cur_term != null);
    try testing.expect(std.mem.startsWith(u8, &ttytype, "xterm"));

    publish(null);
    try testing.expectEqual(@as(c_int, 0), LINES);
    try testing.expectEqual(@as(c_int, 0), COLS);
    try testing.expectEqual(@as(?*WINDOW, null), stdscr);
    try testing.expectEqual(@as(?*anyopaque, null), cur_term);
    try testing.expectEqual(@as(u8, 0), ttytype[0]);
    // Process globals survive losing the screen, as in C.
    try testing.expectEqual(@as(c_int, 8), TABSIZE);
    try testing.expectEqual(@as(c_int, 1000), ESCDELAY);
}

test "acs_map carries the ASCII fallback for the line-drawing entries" {
    try testing.expectEqual(@as(chtype, '+'), acs_map['l']);
    try testing.expectEqual(@as(chtype, '-'), acs_map['q']);
    try testing.expectEqual(@as(chtype, '|'), acs_map['x']);
    try testing.expectEqual(@as(chtype, 'A'), acs_map['A']);
}

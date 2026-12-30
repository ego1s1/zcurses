const std = @import("std");

pub const WINDOW = opaque {};
pub const chtype = c_uint;
pub const attr_t = c_uint;
pub const pairs_t = c_short;

pub const TRUE: c_int = 1;
pub const FALSE: c_int = 0;

pub const COLOR_BLACK: c_int = 0;
pub const COLOR_RED: c_int = 1;
pub const COLOR_GREEN: c_int = 2;
pub const COLOR_YELLOW: c_int = 3;
pub const COLOR_BLUE: c_int = 4;
pub const COLOR_MAGENTA: c_int = 5;
pub const COLOR_CYAN: c_int = 6;
pub const COLOR_WHITE: c_int = 7;

const shift: u5 = 8;
fn bits(mask: chtype, s: u5) chtype {
    return mask << (s + shift);
}

pub const A_CHARTEXT: chtype = bits(1, 0) - 1;
pub const A_COLOR: chtype = bits((1 << 8) - 1, 0);
pub const A_REVERSE: chtype = bits(1, 10);
pub const A_BOLD: chtype = bits(1, 13);

pub fn COLOR_PAIR(n: c_int) chtype {
    return bits(@as(chtype, @intCast(n)), 0) & A_COLOR;
}

pub const KEY_DOWN: c_int = 0o402;
pub const KEY_UP: c_int = 0o403;

pub extern "c" fn initscr() ?*WINDOW;
pub extern "c" fn endwin() c_int;
pub extern "c" fn has_colors() bool;
pub extern "c" fn start_color() c_int;
pub extern "c" fn init_pair(pair: c_short, fg: c_short, bg: c_short) c_int;
pub extern "c" fn noecho() c_int;
pub extern "c" fn raw() c_int;
pub extern "c" fn keypad(win: ?*WINDOW, bf: bool) c_int;
pub extern "c" fn curs_set(vis: c_int) c_int;
pub extern "c" fn refresh() c_int;
pub extern "c" fn werase(win: ?*WINDOW) c_int;
pub extern "c" fn wmove(win: ?*WINDOW, y: c_int, x: c_int) c_int;
pub extern "c" fn waddnstr(win: ?*WINDOW, str: [*]const u8, n: c_int) c_int;
pub extern "c" fn waddch(win: ?*WINDOW, ch: chtype) c_int;
pub extern "c" fn wattr_on(win: ?*WINDOW, attrs: attr_t, opts: ?*anyopaque) c_int;
pub extern "c" fn wattr_off(win: ?*WINDOW, attrs: attr_t, opts: ?*anyopaque) c_int;
pub extern "c" fn wattrset(win: ?*WINDOW, attrs: c_int) c_int;
pub extern "c" fn wattr_get(win: ?*WINDOW, attrs: ?*attr_t, pair: ?*pairs_t, opts: ?*anyopaque) c_int;
pub extern "c" fn newwin(nlines: c_int, ncols: c_int, begin_y: c_int, begin_x: c_int) ?*WINDOW;
pub extern "c" fn derwin(orig: ?*WINDOW, nlines: c_int, ncols: c_int, begin_y: c_int, begin_x: c_int) ?*WINDOW;
pub extern "c" fn dupwin(orig: ?*WINDOW) ?*WINDOW;
pub extern "c" fn delwin(win: ?*WINDOW) c_int;
pub extern "c" fn box(win: ?*WINDOW, verch: chtype, horch: chtype) c_int;
pub extern "c" fn wrefresh(win: ?*WINDOW) c_int;
pub extern "c" fn wgetch(win: ?*WINDOW) c_int;
pub extern "c" fn wbkgd(win: ?*WINDOW, ch: chtype) c_int;
pub extern "c" fn winch(win: ?*WINDOW) chtype;
pub extern "c" fn getmaxy(win: ?*WINDOW) c_int;
pub extern "c" fn getmaxx(win: ?*WINDOW) c_int;
pub extern "c" fn getbegy(win: ?*WINDOW) c_int;
pub extern "c" fn slk_init(fmt: c_int) c_int;
pub extern "c" fn assume_default_colors(fg: c_int, bg: c_int) c_int;
pub extern "c" fn pair_content(pair: c_short, fg: ?*c_short, bg: ?*c_short) c_int;
pub extern "c" fn reset_color_pairs() c_int;

pub extern var COLORS: c_int;
pub extern var COLOR_PAIRS: c_int;
pub extern var LINES: c_int;
pub extern var COLS: c_int;

pub fn writeOut(bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(1, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) break;
        off += @intCast(n);
    }
}

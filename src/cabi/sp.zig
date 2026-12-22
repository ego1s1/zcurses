//! C ABI shims for the NCURSES_SP_FUNCS family: the `_sp` variants that take
//! an explicit SCREEN instead of reading the global current screen.
//!
//! Every export here carries the screened C signature from the ncurses
//! headers. The vendored 6.4 include/curses.h does not declare several of
//! them, so the system ncurses headers (curses.h, term.h and unctrl.h, where
//! NCURSES_SP_NAME(name) expands to name##_sp) are the ABI contract for those.
//! The SCREEN pointer is cast to the merged Screen, installed as the current
//! screen for the duration of the call, and the previous pointer is restored
//! afterwards; the work itself is the unscreened export from the matching
//! shim module (cabi/lifecycle.zig, cabi/termstate.zig, cabi/input.zig,
//! cabi/color.zig, cabi/extcolor.zig, cabi/slk.zig, cabi/windows.zig,
//! cabi/terminfo.zig, cabi/tinfoquery.zig, cabi/misc.zig, cabi/misc2.zig,
//! cabi/wide.zig and cabi/ripoff.zig).
//!
//! Those unscreened exports are not `pub`, so they are redeclared here as
//! externs, the same way cabi/termstate.zig borrows endwin and set_term.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const lifecycle = @import("../core/lifecycle.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const cell = @import("../core/cell.zig");
const termtype = @import("../tinfo/termtype.zig");
const input = @import("input.zig");

const WINDOW = cabi.WINDOW;
const SCREEN = cabi.SCREEN;
const Screen = screen.Screen;
const TERMINAL = termtype.Termtype;

const MEVENT = input.MEVENT;
const cchar_t = cell.cchar_t;
const wchar_t = cell.wchar_t;
const pair_t = i16;
const color_t = i16;

const ERR = cabi.ERR;

// ---------------------------------------------------------------------------
// Unscreened implementations from the sibling shim modules
// ---------------------------------------------------------------------------

// src/cabi/lifecycle.zig
extern fn baudrate() c_int;
extern fn cbreak() c_int;
extern fn echo() c_int;
extern fn endwin() c_int;
extern fn halfdelay(timeout: c_int) c_int;
extern fn isendwin() bool;
extern fn newterm(term: ?[*:0]const u8, outfd: ?*std.c.FILE, infd: ?*std.c.FILE) ?*SCREEN;
extern fn nl() c_int;
extern fn nocbreak() c_int;
extern fn noecho() c_int;
extern fn nonl() c_int;
extern fn noraw() c_int;
extern fn raw() c_int;

// src/cabi/termstate.zig
extern fn curs_set(visibility: c_int) c_int;
extern fn def_prog_mode() c_int;
extern fn def_shell_mode() c_int;
extern fn erasewchar(wch: ?*wchar_t) c_int;
extern fn filter() void;
extern fn intrflush(win: ?*WINDOW, flag: bool) c_int;
extern fn killwchar(wch: ?*wchar_t) c_int;
extern fn nofilter() void;
extern fn noqiflush() void;
extern fn qiflush() void;
extern fn reset_prog_mode() c_int;
extern fn reset_shell_mode() c_int;
extern fn resetty() c_int;
extern fn savetty() c_int;
extern fn typeahead(fd: c_int) c_int;
extern fn use_env(flag: bool) void;
extern fn use_legacy_coding(level: c_int) c_int;
extern fn use_tioctl(flag: bool) void;

// src/cabi/input.zig
extern fn flushinp() c_int;
extern fn getmouse(event: ?*MEVENT) c_int;
extern fn has_mouse() bool;
extern fn mouseinterval(interval: c_int) c_int;
extern fn mousemask(newmask: cabi.mmask_t, oldmask: ?*cabi.mmask_t) cabi.mmask_t;
extern fn ungetch(ch: c_int) c_int;
extern fn ungetmouse(event: ?*MEVENT) c_int;

// src/cabi/color.zig
extern fn alloc_pair(f: c_int, b: c_int) c_int;
extern fn can_change_color() bool;
extern fn color_content(c: color_t, r: ?*color_t, g: ?*color_t, b: ?*color_t) c_int;
extern fn find_pair(f: c_int, b: c_int) c_int;
extern fn free_pair(pair: c_int) c_int;
extern fn has_colors() bool;
extern fn init_color(c: color_t, r: color_t, g: color_t, b: color_t) c_int;
extern fn init_pair(pair: pair_t, f: color_t, b: color_t) c_int;
extern fn pair_content(pair: pair_t, f: ?*color_t, b: ?*color_t) c_int;
extern fn start_color() c_int;

// src/cabi/extcolor.zig
extern fn assume_default_colors(fg: c_int, bg: c_int) c_int;
extern fn extended_color_content(c: c_int, r: ?*c_int, g: ?*c_int, b: ?*c_int) c_int;
extern fn extended_pair_content(pair: c_int, fg: ?*c_int, bg: ?*c_int) c_int;
extern fn init_extended_color(c: c_int, r: c_int, g: c_int, b: c_int) c_int;
extern fn init_extended_pair(pair: c_int, fg: c_int, bg: c_int) c_int;
extern fn reset_color_pairs() void;
extern fn use_default_colors() c_int;

// src/cabi/slk.zig
extern fn extended_slk_color(pair_arg: c_int) c_int;
extern fn slk_attr() cabi.attr_t;
extern fn slk_attr_set(ch: cabi.attr_t, pair_arg: pair_t, opts: ?*anyopaque) c_int;
extern fn slk_attroff(ch: cabi.chtype) c_int;
extern fn slk_attron(ch: cabi.chtype) c_int;
extern fn slk_attrset(ch: cabi.chtype) c_int;
extern fn slk_clear() c_int;
extern fn slk_color(pair_arg: pair_t) c_int;
extern fn slk_init(format: c_int) c_int;
extern fn slk_label(n: c_int) ?[*:0]u8;
extern fn slk_noutrefresh() c_int;
extern fn slk_refresh() c_int;
extern fn slk_restore() c_int;
extern fn slk_set(index: c_int, str: ?[*:0]const u8, justification: c_int) c_int;
extern fn slk_touch() c_int;

// src/cabi/windows.zig
extern fn doupdate() c_int;
extern fn newwin(nlines: c_int, ncols: c_int, begin_y: c_int, begin_x: c_int) ?*WINDOW;

// src/cabi/terminfo.zig
extern fn beep() c_int;
extern fn define_key(sequence: ?[*:0]const u8, keycode: c_int) c_int;
extern fn delay_output(ms: c_int) c_int;
extern fn erasechar() c_char;
extern fn flash() c_int;
extern fn get_escdelay() c_int;
extern fn has_ic() bool;
extern fn has_il() bool;
extern fn has_key(ch: c_int) c_int;
extern fn key_defined(sequence: ?[*:0]const u8) c_int;
extern fn keybound(keycode: c_int, count: c_int) ?[*:0]u8;
extern fn keyname(code: c_int) ?[*:0]const u8;
extern fn keyok(keycode: c_int, enable: bool) c_int;
extern fn killchar() c_char;
extern fn longname() ?[*:0]u8;
extern fn mvcur(oldrow: c_int, oldcol: c_int, newrow: c_int, newcol: c_int) c_int;
extern fn napms(ms: c_int) c_int;
extern fn putp(str: ?[*:0]const u8) c_int;
extern fn set_escdelay(value: c_int) c_int;
extern fn term_attrs() cabi.attr_t;
extern fn termattrs() cabi.chtype;
extern fn termname() ?[*:0]u8;
extern fn vid_attr(attrs: cabi.attr_t, pair: c_short, opts: ?*anyopaque) c_int;
extern fn vid_puts(
    attrs: cabi.attr_t,
    pair: c_short,
    opts: ?*anyopaque,
    outc: ?Outc,
) c_int;
extern fn vidattr(newmode: cabi.chtype) c_int;
extern fn vidputs(newmode: cabi.chtype, outc: ?Outc) c_int;

// src/cabi/tinfoquery.zig
extern fn del_curterm(term: ?*TERMINAL) c_int;
extern fn is_cbreak() c_int;
extern fn is_echo() c_int;
extern fn is_nl() c_int;
extern fn is_raw() c_int;
extern fn restartterm(termp: ?[*:0]const u8, filenum: c_int, errret: ?*c_int) c_int;
extern fn set_curterm(term: ?*TERMINAL) ?*TERMINAL;
extern fn tgetent(bufp: ?[*]u8, name: ?[*:0]const u8) c_int;
extern fn tgetflag(id: ?[*:0]const u8) c_int;
extern fn tgetnum(id: ?[*:0]const u8) c_int;
extern fn tgetstr(id: ?[*:0]const u8, area: ?*?[*]u8) ?[*:0]u8;
extern fn tigetflag(capname: ?[*:0]const u8) c_int;
extern fn tigetnum(capname: ?[*:0]const u8) c_int;
extern fn tigetstr(capname: ?[*:0]const u8) ?[*:0]u8;
extern fn tputs(string: ?[*:0]const u8, affcnt: c_int, outc: ?Outc) c_int;
extern fn unctrl(ch: cabi.chtype) ?[*:0]const u8;

// src/cabi/misc.zig
extern fn getwin(stream: ?*std.c.FILE) ?*WINDOW;
extern fn is_term_resized(lines: c_int, cols: c_int) bool;
extern fn newpad(nlines: c_int, ncols: c_int) ?*WINDOW;
extern fn resize_term(lines: c_int, cols: c_int) c_int;
extern fn resizeterm(lines: c_int, cols: c_int) c_int;
extern fn scr_init(path: ?[*:0]const u8) c_int;
extern fn scr_restore(path: ?[*:0]const u8) c_int;
extern fn scr_set(path: ?[*:0]const u8) c_int;

// src/cabi/misc2.zig
extern fn mcprint(data: ?[*]u8, len: c_int) c_int;
extern fn set_tabsize(value: c_int) c_int;
extern fn wunctrl(wc: ?*cchar_t) ?[*]wchar_t;

// src/cabi/wide.zig
extern fn unget_wch(wch: wchar_t) c_int;

// src/cabi/ripoff.zig
const RipoffCallback = *const fn (win: ?*WINDOW, miny: c_int) callconv(.c) c_int;
extern fn ripoffline(line: c_int, init: ?RipoffCallback) c_int;

// ---------------------------------------------------------------------------
// Current-screen scoping
// ---------------------------------------------------------------------------

/// C SP_NUM_ARG / SP_PARM: save the current screen, install `handle` when it
/// names one, and return the pointer to restore. A null SCREEN keeps the
/// current screen, matching the unscreened call.
fn switchScreen(handle: ?*SCREEN) ?*Screen {
    const previous = lifecycle.currentScreen();
    if (handle) |opaque_handle| {
        const sp: *Screen = @ptrCast(@alignCast(opaque_handle));
        lifecycle.setCurrentScreen(sp);
    }
    return previous;
}

fn restoreScreen(previous: ?*Screen) void {
    lifecycle.setCurrentScreen(previous);
}

// ---------------------------------------------------------------------------
// Terminal lifecycle and input modes (src/cabi/lifecycle.zig)
// ---------------------------------------------------------------------------

export fn baudrate_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return baudrate();
}

export fn cbreak_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return cbreak();
}

export fn echo_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return echo();
}

export fn endwin_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return endwin();
}

export fn halfdelay_sp(sp: ?*SCREEN, timeout: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return halfdelay(timeout);
}

export fn isendwin_sp(sp: ?*SCREEN) callconv(.c) bool {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return isendwin();
}

/// C newterm_sp: the screened form of newterm. The merged implementation
/// always builds a fresh SCREEN and installs it only when none is current, so
/// the passed screen cannot be reused as the new screen's storage.
export fn newterm_sp(
    sp: ?*SCREEN,
    term: ?[*:0]const u8,
    outfd: ?*std.c.FILE,
    infd: ?*std.c.FILE,
) callconv(.c) ?*SCREEN {
    _ = sp;
    return newterm(term, outfd, infd);
}

export fn nl_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return nl();
}

export fn nocbreak_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return nocbreak();
}

export fn noecho_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return noecho();
}

export fn nonl_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return nonl();
}

export fn noraw_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return noraw();
}

export fn raw_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return raw();
}

// ---------------------------------------------------------------------------
// Terminal state (src/cabi/termstate.zig)
// ---------------------------------------------------------------------------

export fn curs_set_sp(sp: ?*SCREEN, visibility: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return curs_set(visibility);
}

export fn def_prog_mode_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return def_prog_mode();
}

export fn def_shell_mode_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return def_shell_mode();
}

export fn erasewchar_sp(sp: ?*SCREEN, wch: ?*wchar_t) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return erasewchar(wch);
}

export fn filter_sp(sp: ?*SCREEN) callconv(.c) void {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    filter();
}

export fn intrflush_sp(sp: ?*SCREEN, win: ?*WINDOW, flag: bool) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return intrflush(win, flag);
}

export fn killwchar_sp(sp: ?*SCREEN, wch: ?*wchar_t) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return killwchar(wch);
}

export fn nofilter_sp(sp: ?*SCREEN) callconv(.c) void {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    nofilter();
}

export fn noqiflush_sp(sp: ?*SCREEN) callconv(.c) void {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    noqiflush();
}

export fn qiflush_sp(sp: ?*SCREEN) callconv(.c) void {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    qiflush();
}

export fn reset_prog_mode_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return reset_prog_mode();
}

export fn reset_shell_mode_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return reset_shell_mode();
}

export fn resetty_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return resetty();
}

export fn savetty_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return savetty();
}

export fn typeahead_sp(sp: ?*SCREEN, fd: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return typeahead(fd);
}

export fn use_env_sp(sp: ?*SCREEN, flag: bool) callconv(.c) void {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    use_env(flag);
}

export fn use_legacy_coding_sp(sp: ?*SCREEN, level: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return use_legacy_coding(level);
}

export fn use_tioctl_sp(sp: ?*SCREEN, flag: bool) callconv(.c) void {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    use_tioctl(flag);
}

// ---------------------------------------------------------------------------
// Input and mouse (src/cabi/input.zig)
// ---------------------------------------------------------------------------

export fn flushinp_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return flushinp();
}

export fn getmouse_sp(sp: ?*SCREEN, event: ?*MEVENT) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return getmouse(event);
}

export fn has_mouse_sp(sp: ?*SCREEN) callconv(.c) bool {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return has_mouse();
}

export fn mouseinterval_sp(sp: ?*SCREEN, interval: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return mouseinterval(interval);
}

export fn mousemask_sp(
    sp: ?*SCREEN,
    newmask: cabi.mmask_t,
    oldmask: ?*cabi.mmask_t,
) callconv(.c) cabi.mmask_t {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return mousemask(newmask, oldmask);
}

export fn ungetch_sp(sp: ?*SCREEN, ch: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return ungetch(ch);
}

export fn ungetmouse_sp(sp: ?*SCREEN, event: ?*MEVENT) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return ungetmouse(event);
}

// ---------------------------------------------------------------------------
// Color (src/cabi/color.zig)
// ---------------------------------------------------------------------------

export fn alloc_pair_sp(sp: ?*SCREEN, f: c_int, b: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return alloc_pair(f, b);
}

export fn can_change_color_sp(sp: ?*SCREEN) callconv(.c) bool {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return can_change_color();
}

export fn color_content_sp(
    sp: ?*SCREEN,
    c: pair_t,
    r: ?*color_t,
    g: ?*color_t,
    b: ?*color_t,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return color_content(c, r, g, b);
}

export fn find_pair_sp(sp: ?*SCREEN, f: c_int, b: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return find_pair(f, b);
}

export fn free_pair_sp(sp: ?*SCREEN, pair: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return free_pair(pair);
}

export fn has_colors_sp(sp: ?*SCREEN) callconv(.c) bool {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return has_colors();
}

export fn init_color_sp(
    sp: ?*SCREEN,
    c: color_t,
    r: color_t,
    g: color_t,
    b: color_t,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return init_color(c, r, g, b);
}

export fn init_pair_sp(
    sp: ?*SCREEN,
    pair: pair_t,
    f: color_t,
    b: color_t,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return init_pair(pair, f, b);
}

export fn pair_content_sp(
    sp: ?*SCREEN,
    pair: pair_t,
    f: ?*color_t,
    b: ?*color_t,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return pair_content(pair, f, b);
}

export fn start_color_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return start_color();
}

// ---------------------------------------------------------------------------
// Extended color (src/cabi/extcolor.zig)
// ---------------------------------------------------------------------------

export fn assume_default_colors_sp(sp: ?*SCREEN, fg: c_int, bg: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return assume_default_colors(fg, bg);
}

export fn extended_color_content_sp(
    sp: ?*SCREEN,
    c: c_int,
    r: ?*c_int,
    g: ?*c_int,
    b: ?*c_int,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return extended_color_content(c, r, g, b);
}

export fn extended_pair_content_sp(
    sp: ?*SCREEN,
    pair: c_int,
    fg: ?*c_int,
    bg: ?*c_int,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return extended_pair_content(pair, fg, bg);
}

export fn init_extended_color_sp(
    sp: ?*SCREEN,
    c: c_int,
    r: c_int,
    g: c_int,
    b: c_int,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return init_extended_color(c, r, g, b);
}

export fn init_extended_pair_sp(
    sp: ?*SCREEN,
    pair: c_int,
    fg: c_int,
    bg: c_int,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return init_extended_pair(pair, fg, bg);
}

export fn reset_color_pairs_sp(sp: ?*SCREEN) callconv(.c) void {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    reset_color_pairs();
}

export fn use_default_colors_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return use_default_colors();
}

// ---------------------------------------------------------------------------
// Soft label keys (src/cabi/slk.zig)
// ---------------------------------------------------------------------------

export fn extended_slk_color_sp(sp: ?*SCREEN, pair: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return extended_slk_color(pair);
}

export fn slk_attr_sp(sp: ?*SCREEN) callconv(.c) cabi.attr_t {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_attr();
}

export fn slk_attr_set_sp(
    sp: ?*SCREEN,
    ch: cabi.attr_t,
    pair: pair_t,
    opts: ?*anyopaque,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_attr_set(ch, pair, opts);
}

export fn slk_attroff_sp(sp: ?*SCREEN, ch: cabi.chtype) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_attroff(ch);
}

export fn slk_attron_sp(sp: ?*SCREEN, ch: cabi.chtype) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_attron(ch);
}

export fn slk_attrset_sp(sp: ?*SCREEN, ch: cabi.chtype) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_attrset(ch);
}

export fn slk_clear_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_clear();
}

export fn slk_color_sp(sp: ?*SCREEN, pair: pair_t) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_color(pair);
}

export fn slk_init_sp(sp: ?*SCREEN, format: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_init(format);
}

export fn slk_label_sp(sp: ?*SCREEN, n: c_int) callconv(.c) ?[*:0]u8 {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_label(n);
}

export fn slk_noutrefresh_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_noutrefresh();
}

export fn slk_refresh_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_refresh();
}

export fn slk_restore_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_restore();
}

export fn slk_set_sp(
    sp: ?*SCREEN,
    index: c_int,
    str: ?[*:0]const u8,
    justification: c_int,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_set(index, str, justification);
}

export fn slk_touch_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return slk_touch();
}

// ---------------------------------------------------------------------------
// Windows (src/cabi/windows.zig)
// ---------------------------------------------------------------------------

export fn doupdate_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return doupdate();
}

export fn newwin_sp(
    sp: ?*SCREEN,
    nlines: c_int,
    ncols: c_int,
    begin_y: c_int,
    begin_x: c_int,
) callconv(.c) ?*WINDOW {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return newwin(nlines, ncols, begin_y, begin_x);
}

// ---------------------------------------------------------------------------
// Terminal capabilities and output (src/cabi/terminfo.zig)
// ---------------------------------------------------------------------------

export fn beep_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return beep();
}

export fn define_key_sp(
    sp: ?*SCREEN,
    sequence: ?[*:0]const u8,
    keycode: c_int,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return define_key(sequence, keycode);
}

export fn delay_output_sp(sp: ?*SCREEN, ms: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return delay_output(ms);
}

export fn erasechar_sp(sp: ?*SCREEN) callconv(.c) c_char {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return erasechar();
}

export fn flash_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return flash();
}

export fn get_escdelay_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return get_escdelay();
}

export fn has_ic_sp(sp: ?*SCREEN) callconv(.c) bool {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return has_ic();
}

export fn has_il_sp(sp: ?*SCREEN) callconv(.c) bool {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return has_il();
}

export fn has_key_sp(sp: ?*SCREEN, ch: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return has_key(ch);
}

export fn key_defined_sp(sp: ?*SCREEN, sequence: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return key_defined(sequence);
}

export fn keybound_sp(sp: ?*SCREEN, keycode: c_int, count: c_int) callconv(.c) ?[*:0]u8 {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return keybound(keycode, count);
}

export fn keyname_sp(sp: ?*SCREEN, code: c_int) callconv(.c) ?[*:0]const u8 {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return keyname(code);
}

export fn keyok_sp(sp: ?*SCREEN, keycode: c_int, enable: bool) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return keyok(keycode, enable);
}

export fn killchar_sp(sp: ?*SCREEN) callconv(.c) c_char {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return killchar();
}

export fn longname_sp(sp: ?*SCREEN) callconv(.c) ?[*:0]u8 {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return longname();
}

export fn mvcur_sp(
    sp: ?*SCREEN,
    oldrow: c_int,
    oldcol: c_int,
    newrow: c_int,
    newcol: c_int,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return mvcur(oldrow, oldcol, newrow, newcol);
}

export fn napms_sp(sp: ?*SCREEN, ms: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return napms(ms);
}

export fn putp_sp(sp: ?*SCREEN, str: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return putp(str);
}

export fn set_escdelay_sp(sp: ?*SCREEN, value: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return set_escdelay(value);
}

export fn term_attrs_sp(sp: ?*SCREEN) callconv(.c) cabi.attr_t {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return term_attrs();
}

export fn termattrs_sp(sp: ?*SCREEN) callconv(.c) cabi.chtype {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return termattrs();
}

export fn termname_sp(sp: ?*SCREEN) callconv(.c) ?[*:0]u8 {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return termname();
}

export fn vid_attr_sp(
    sp: ?*SCREEN,
    attrs: cabi.attr_t,
    pair: c_short,
    opts: ?*anyopaque,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return vid_attr(attrs, pair, opts);
}

export fn vidattr_sp(sp: ?*SCREEN, newmode: cabi.chtype) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return vidattr(newmode);
}

// The screened output callback takes the SCREEN first: int (*)(SCREEN*, int).
const Outc = *const fn (ch: c_int) callconv(.c) c_int;
const SPOutc = *const fn (sp: ?*SCREEN, ch: c_int) callconv(.c) c_int;

var sp_outc: ?SPOutc = null;
var sp_outc_screen: ?*SCREEN = null;

fn spOutcTrampoline(ch: c_int) callconv(.c) c_int {
    const callback = sp_outc orelse return ERR;
    return callback(sp_outc_screen, ch);
}

/// Install the screened callback around one screened-output call (vidputs,
/// vid_puts or tputs) and hand the unscreened implementation a trampoline with
/// the matching signature.
fn withScreenedOutc(sp: ?*SCREEN, outc: ?SPOutc) ?Outc {
    sp_outc = outc;
    sp_outc_screen = sp;
    return if (outc == null) null else &spOutcTrampoline;
}

export fn vid_puts_sp(
    sp: ?*SCREEN,
    attrs: cabi.attr_t,
    pair: c_short,
    opts: ?*anyopaque,
    outc: ?SPOutc,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    const saved_callback = sp_outc;
    const saved_screen = sp_outc_screen;
    defer {
        sp_outc = saved_callback;
        sp_outc_screen = saved_screen;
    }
    return vid_puts(attrs, pair, opts, withScreenedOutc(sp, outc));
}

export fn vidputs_sp(
    sp: ?*SCREEN,
    newmode: cabi.chtype,
    outc: ?SPOutc,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    const saved_callback = sp_outc;
    const saved_screen = sp_outc_screen;
    defer {
        sp_outc = saved_callback;
        sp_outc_screen = saved_screen;
    }
    return vidputs(newmode, withScreenedOutc(sp, outc));
}

// ---------------------------------------------------------------------------
// Terminfo queries and output (src/cabi/tinfoquery.zig)
// ---------------------------------------------------------------------------
//
// The screened forms of the terminfo/termcap query entry points. Their
// prototypes live in the system term.h, curses.h and unctrl.h behind
// NCURSES_SP_NAME; the vendored 6.4 header does not declare them.

export fn del_curterm_sp(sp: ?*SCREEN, term: ?*TERMINAL) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return del_curterm(term);
}

export fn is_cbreak_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return is_cbreak();
}

export fn is_echo_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return is_echo();
}

export fn is_nl_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return is_nl();
}

export fn is_raw_sp(sp: ?*SCREEN) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return is_raw();
}

export fn restartterm_sp(
    sp: ?*SCREEN,
    termp: ?[*:0]const u8,
    filenum: c_int,
    errret: ?*c_int,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return restartterm(termp, filenum, errret);
}

export fn set_curterm_sp(sp: ?*SCREEN, term: ?*TERMINAL) callconv(.c) ?*TERMINAL {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return set_curterm(term);
}

export fn tgetent_sp(sp: ?*SCREEN, bufp: ?[*]u8, name: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return tgetent(bufp, name);
}

export fn tgetflag_sp(sp: ?*SCREEN, id: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return tgetflag(id);
}

export fn tgetnum_sp(sp: ?*SCREEN, id: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return tgetnum(id);
}

export fn tgetstr_sp(
    sp: ?*SCREEN,
    id: ?[*:0]const u8,
    area: ?*?[*]u8,
) callconv(.c) ?[*:0]u8 {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return tgetstr(id, area);
}

export fn tigetflag_sp(sp: ?*SCREEN, capname: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return tigetflag(capname);
}

export fn tigetnum_sp(sp: ?*SCREEN, capname: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return tigetnum(capname);
}

export fn tigetstr_sp(sp: ?*SCREEN, capname: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return tigetstr(capname);
}

export fn tputs_sp(
    sp: ?*SCREEN,
    string: ?[*:0]const u8,
    affcnt: c_int,
    outc: ?SPOutc,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    const saved_callback = sp_outc;
    const saved_screen = sp_outc_screen;
    defer {
        sp_outc = saved_callback;
        sp_outc_screen = saved_screen;
    }
    return tputs(string, affcnt, withScreenedOutc(sp, outc));
}

export fn unctrl_sp(sp: ?*SCREEN, ch: cabi.chtype) callconv(.c) ?[*:0]const u8 {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return unctrl(ch);
}

// ---------------------------------------------------------------------------
// Screen utilities (src/cabi/misc.zig)
// ---------------------------------------------------------------------------

export fn getwin_sp(sp: ?*SCREEN, stream: ?*std.c.FILE) callconv(.c) ?*WINDOW {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return getwin(stream);
}

export fn is_term_resized_sp(sp: ?*SCREEN, lines: c_int, cols: c_int) callconv(.c) bool {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return is_term_resized(lines, cols);
}

export fn newpad_sp(sp: ?*SCREEN, nlines: c_int, ncols: c_int) callconv(.c) ?*WINDOW {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return newpad(nlines, ncols);
}

export fn resize_term_sp(sp: ?*SCREEN, lines: c_int, cols: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return resize_term(lines, cols);
}

export fn resizeterm_sp(sp: ?*SCREEN, lines: c_int, cols: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return resizeterm(lines, cols);
}

export fn scr_init_sp(sp: ?*SCREEN, path: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return scr_init(path);
}

export fn scr_restore_sp(sp: ?*SCREEN, path: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return scr_restore(path);
}

export fn scr_set_sp(sp: ?*SCREEN, path: ?[*:0]const u8) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return scr_set(path);
}

// ---------------------------------------------------------------------------
// Miscellaneous (src/cabi/misc2.zig)
// ---------------------------------------------------------------------------

export fn mcprint_sp(sp: ?*SCREEN, data: ?[*]u8, len: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return mcprint(data, len);
}

export fn set_tabsize_sp(sp: ?*SCREEN, value: c_int) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return set_tabsize(value);
}

export fn wunctrl_sp(sp: ?*SCREEN, wc: ?*cchar_t) callconv(.c) ?[*]wchar_t {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return wunctrl(wc);
}

// ---------------------------------------------------------------------------
// Wide input (src/cabi/wide.zig)
// ---------------------------------------------------------------------------

export fn unget_wch_sp(sp: ?*SCREEN, wch: wchar_t) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return unget_wch(wch);
}

// ---------------------------------------------------------------------------
// Ripoff lines (src/cabi/ripoff.zig)
// ---------------------------------------------------------------------------

export fn ripoffline_sp(
    sp: ?*SCREEN,
    line: c_int,
    init: ?RipoffCallback,
) callconv(.c) c_int {
    const previous = switchScreen(sp);
    defer restoreScreen(previous);
    return ripoffline(line, init);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "screened wrappers switch the current screen and restore it" {
    const sp = try screen.newterm(std.heap.c_allocator, 6, 10);
    defer lifecycle.delscreen(sp);
    const other = try screen.newterm(std.heap.c_allocator, 4, 8);
    defer lifecycle.delscreen(other);

    lifecycle.setCurrentScreen(other);
    defer lifecycle.setCurrentScreen(null);

    const sp_handle: *SCREEN = @ptrCast(sp);
    const other_handle: *SCREEN = @ptrCast(other);
    const win_handle = newwin_sp(sp_handle, 2, 3, 1, 1) orelse return error.Unexpected;
    const win: *window.Window = @ptrCast(@alignCast(win_handle));

    // The window joined the explicit screen's registry, not the current one's.
    var found = false;
    var entry = sp.windows;
    while (entry) |candidate| : (entry = candidate.next) {
        if (candidate == win) found = true;
    }
    try testing.expect(found);
    var in_other = false;
    entry = other.windows;
    while (entry) |candidate| : (entry = candidate.next) {
        if (candidate == win) in_other = true;
    }
    try testing.expect(!in_other);

    // The previous current screen is back after the call.
    try testing.expectEqual(other, lifecycle.currentScreen().?);

    // A screened query reads the explicit screen, not the current one.
    sp.exited = true;
    try testing.expect(isendwin_sp(sp_handle));
    try testing.expect(!isendwin_sp(other_handle));

    // A null SCREEN keeps the current screen, like the unscreened call.
    try testing.expect(!isendwin_sp(null));

    try sp.delwin(win);
}

//! C ABI shims for terminal state: program and shell modes, savetty/resetty,
//! the filter and environment flags, flush control, typeahead, cursor
//! visibility, scroll regions and the wide erase/kill characters.
//!
//! Every export carries the full C signature from include/curses.h. The
//! termios family works on the current SCREEN's input descriptor through
//! src/tty/termios.zig: def_prog_mode, def_shell_mode and savetty capture the
//! descriptor's current modes, reset_prog_mode, reset_shell_mode and resetty
//! write a captured set back, and intrflush, qiflush and noqiflush toggle
//! NOFLSH. filter, use_env and use_tioctl record C's pre-screen settings in
//! src/core/lifecycle.zig, which copies them onto each SCREEN it creates.
//! curs_set writes civis, cnorm or cvvis from the SCREEN's terminfo entry to
//! its output descriptor. setscrreg, wsetscrreg and wgetscrreg read and write
//! the WINDOW scroll region fields, and erasewchar/killwchar return the
//! ERASE and KILL control characters the merged terminfo shims report.
//!
//! Known gaps against the C library, all from merged state this module
//! cannot reach:
//! - cabi/lifecycle.zig keeps its own working termios copy for raw/cbreak, so
//!   a NOFLSH change written by intrflush/qiflush is dropped when a later
//!   raw/cbreak re-applies that copy, and reset_prog_mode cannot see mode
//!   changes the merged lifecycle made after the last save.
//! - typeahead records the descriptor on the SCREEN, but the merged input
//!   loop does not poll it yet.
//! - use_env and use_tioctl are recorded and copied onto new screens, but the
//!   merged screenSize does not read LINES/COLUMNS yet.
//! - use_legacy_coding records the level; the merged output path does not
//!   consult it.
//! - use_extended_names records the flag; the merged terminfo parser always
//!   accepts extended names.
//! - curs_set writes the capability bytes without tputs padding.
//!
//! ripoffline stays a stub in the generated shim: the merged tree has no
//! ripped-off line support.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const lifecycle = @import("../core/lifecycle.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const parse = @import("../tinfo/parse.zig");
const termtype = @import("../tinfo/termtype.zig");
const termios = @import("../tty/termios.zig");

const WINDOW = cabi.WINDOW;
const SCREEN = cabi.SCREEN;
const Screen = screen.Screen;
const Window = window.Window;
const Termtype = termtype.Termtype;
const ERR = cabi.ERR;
const OK = cabi.OK;

const allocator = std.heap.c_allocator;

// Sibling shim exports called the way C code would, so the state they own
// stays in one place: endwin is cabi/lifecycle.zig, set_term switches the
// current screen, erasechar/killchar read the saved termios in
// cabi/terminfo.zig, and delscreen tears a screen down.
extern fn endwin() c_int;
extern fn set_term(?*SCREEN) ?*SCREEN;
extern fn erasechar() c_char;
extern fn killchar() c_char;
extern fn delscreen(?*SCREEN) void;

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

fn screenHandle(sp: *Screen) *SCREEN {
    return @ptrCast(sp);
}

// ---------------------------------------------------------------------------
// Program and shell modes, savetty/resetty
// ---------------------------------------------------------------------------

// C's terminal state lives on the SCREEN here: saved_termios is
// TERMINAL.Ottyb (shell), prog_tty is an Nttyb snapshot, and saved_tty is
// SCREEN._saved_tty. The merged lifecycle keeps its own working copy for
// raw/cbreak, so prog_tty only holds what this module saved or captured.

fn capture(sp: *Screen) ?std.c.termios {
    const state = termios.save(sp.input_fd) catch return null;
    return state.original;
}

fn applyMode(sp: *Screen, mode: std.c.termios) c_int {
    termios.apply(sp.input_fd, mode) catch return ERR;
    return OK;
}

/// C def_prog_mode: save the terminal's current modes as the program mode.
export fn def_prog_mode() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    sp.prog_tty = capture(sp) orelse return ERR;
    return OK;
}

/// C reset_prog_mode: put the terminal back into the saved program mode.
export fn reset_prog_mode() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const mode = sp.prog_tty orelse capture(sp) orelse return ERR;
    return applyMode(sp, mode);
}

/// C def_shell_mode: save the terminal's current modes as the shell mode,
/// overwriting the Ottyb captured at setup as C does.
export fn def_shell_mode() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    sp.saved_termios = capture(sp) orelse return ERR;
    return OK;
}

/// C reset_shell_mode: put the terminal back into the shell mode.
export fn reset_shell_mode() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    // C leaves Nttyb alone across a shell-mode switch; remember the program
    // mode first so reset_prog_mode can come back to it.
    if (sp.prog_tty == null) sp.prog_tty = capture(sp);
    const mode = sp.saved_termios orelse return ERR;
    return applyMode(sp, mode);
}

/// C savetty: snapshot the terminal's current modes for resetty.
export fn savetty() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    sp.saved_tty = capture(sp) orelse return ERR;
    return OK;
}

/// C resetty: write back the snapshot savetty took.
export fn resetty() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const mode = sp.saved_tty orelse return ERR;
    return applyMode(sp, mode);
}

// ---------------------------------------------------------------------------
// Flush control
// ---------------------------------------------------------------------------

/// C qiflush/noqiflush and the flag argument of intrflush: NOFLSH decides
/// whether queued input is discarded when a signal character arrives.
fn setNoflush(noflush: bool) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    var state = termios.save(sp.input_fd) catch return ERR;
    state.current.lflag.NOFLSH = noflush;
    termios.apply(sp.input_fd, state.current) catch return ERR;
    return OK;
}

/// C intrflush: a true `flag` discards queued input on interrupt (NOFLSH
/// off). The window argument is ignored, as in C.
export fn intrflush(win: ?*WINDOW, flag: bool) callconv(.c) c_int {
    _ = win;
    return setNoflush(!flag);
}

/// C qiflush: discard queued input when a signal character arrives.
export fn qiflush() callconv(.c) void {
    _ = setNoflush(false);
}

/// C noqiflush: keep queued input when a signal character arrives.
export fn noqiflush() callconv(.c) void {
    _ = setNoflush(true);
}

// ---------------------------------------------------------------------------
// Pre-screen flags
// ---------------------------------------------------------------------------

/// C filter: request a one-line terminal. Recorded on the pre-screen settings
/// and on the current screen, as the SP form does for a pre-screen.
export fn filter() callconv(.c) void {
    lifecycle.prescreen().filter_mode = true;
    if (lifecycle.currentScreen()) |sp| sp.filtered = true;
}

/// C nofilter: undo filter for the next screen.
export fn nofilter() callconv(.c) void {
    lifecycle.prescreen().filter_mode = false;
    if (lifecycle.currentScreen()) |sp| sp.filtered = false;
}

/// C use_env: honor LINES and COLUMNS from the environment.
export fn use_env(flag: bool) callconv(.c) void {
    lifecycle.prescreen().use_env = flag;
    if (lifecycle.currentScreen()) |sp| sp.use_env = flag;
}

/// C use_tioctl: prefer the kernel's window size over the environment.
export fn use_tioctl(flag: bool) callconv(.c) void {
    lifecycle.prescreen().use_tioctl = flag;
    if (lifecycle.currentScreen()) |sp| sp.use_tioctl = flag;
}

/// C use_legacy_coding: record how unctrl and friends render characters.
/// Level must be 0 to 2 and a screen must be current, as in C.
export fn use_legacy_coding(level: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    if (level < 0 or level > 2) return ERR;
    const previous = sp.legacy_coding;
    sp.legacy_coding = level;
    return previous;
}

/// C _nc_user_definable: whether the parser accepts user-defined extended
/// capability names. The merged parser always does, so this only records it.
var user_definable: bool = true;

/// C use_extended_names: set the flag and return its previous value.
export fn use_extended_names(flag: bool) callconv(.c) c_int {
    const previous = user_definable;
    user_definable = flag;
    return if (previous) cabi.TRUE else cabi.FALSE;
}

/// C typeahead: record the descriptor to check for pending input.
export fn typeahead(fd: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    sp.checkfd = fd;
    return OK;
}

// ---------------------------------------------------------------------------
// Screens
// ---------------------------------------------------------------------------

/// C use_screen: switch to `handle`, run `func`, then switch back. The switch
/// goes through the exported set_term so the screen's tty state is adopted
/// exactly as a direct call would.
export fn use_screen(
    handle: ?*SCREEN,
    func: ?*const fn (?*SCREEN, ?*anyopaque) callconv(.c) c_int,
    data: ?*anyopaque,
) callconv(.c) c_int {
    const callback = func orelse return ERR;
    const previous = set_term(handle);
    const result = callback(handle, data);
    _ = set_term(previous);
    return result;
}

/// C new_prescr: a SCREEN that exists before a terminal is set up, carrying
/// the pre-screen settings. The merged tree has no separate pre-screen type,
/// so this is a minimal 1x1 SCREEN initialized from those settings; set_term,
/// use_screen and delscreen accept it like any other SCREEN.
export fn new_prescr() callconv(.c) ?*SCREEN {
    const sp = screen.newterm(allocator, 1, 1) catch return null;
    const pre = lifecycle.prescreen();
    sp.filtered = pre.filter_mode;
    sp.use_env = pre.use_env;
    sp.use_tioctl = pre.use_tioctl;
    return screenHandle(sp);
}

/// C exit_curses: leave curses mode and terminate.
export fn exit_curses(code: c_int) callconv(.c) noreturn {
    _ = endwin();
    std.process.exit(@truncate(@as(c_uint, @bitCast(code))));
}

// ---------------------------------------------------------------------------
// Cursor visibility
// ---------------------------------------------------------------------------

/// Standard string capability by name, resolved through the generated table.
fn stringCap(term: *const Termtype, comptime name: []const u8) ?[]const u8 {
    const cap = comptime parse.lookupCap(name) orelse return null;
    if (cap.kind != .string) return null;
    return term.stringBytes(cap.index);
}

/// Write capability bytes to the screen's output descriptor.
fn writeCap(sp: *Screen, text: []const u8) c_int {
    var buffer: [1024]u8 = undefined;
    const file = std.Io.File{ .handle = sp.output_fd, .flags = .{ .nonblocking = false } };
    var file_writer = file.writerStreaming(processIo(), &buffer);
    file_writer.interface.writeAll(text) catch return ERR;
    file_writer.interface.flush() catch return ERR;
    return OK;
}

/// C curs_set: emit the capability for a cursor visibility (0 invisible,
/// 1 normal, 2 very visible) and return the previous visibility, 1 when it
/// was unknown.
export fn curs_set(visibility: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    if (visibility < 0 or visibility > 2) return ERR;
    const previous = sp.cursor;
    if (visibility == previous) return previous;
    const term = if (sp.termtype) |*value| value else return ERR;
    const cap = (switch (visibility) {
        0 => stringCap(term, "civis"),
        1 => stringCap(term, "cnorm"),
        else => stringCap(term, "cvvis"),
    }) orelse return ERR;
    if (writeCap(sp, cap) == ERR) return ERR;
    sp.cursor = visibility;
    return if (previous == -1) 1 else previous;
}

// ---------------------------------------------------------------------------
// Scroll regions
// ---------------------------------------------------------------------------

/// C wsetscrreg's validation: a region inside the window, bottom above top.
fn setRegion(win: *Window, top: c_int, bottom: c_int) c_int {
    if (top < 0 or bottom < 0) return ERR;
    const last: c_int = win.maxy;
    if (top > last or bottom > last or bottom <= top) return ERR;
    win.regtop = @intCast(top);
    win.regbottom = @intCast(bottom);
    return OK;
}

/// C setscrreg: set stdscr's scrolling region.
export fn setscrreg(top: c_int, bottom: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const win = sp.stdscr orelse return ERR;
    return setRegion(win, top, bottom);
}

/// C wsetscrreg: set a window's scrolling region.
export fn wsetscrreg(handle: ?*WINDOW, top: c_int, bottom: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return setRegion(win, top, bottom);
}

/// C wgetscrreg: read a window's scrolling region.
export fn wgetscrreg(handle: ?*const WINDOW, top: ?*c_int, bottom: ?*c_int) callconv(.c) c_int {
    const win = windowFromConst(handle) orelse return ERR;
    const top_out = top orelse return ERR;
    const bottom_out = bottom orelse return ERR;
    top_out.* = win.regtop;
    bottom_out.* = win.regbottom;
    return OK;
}

// ---------------------------------------------------------------------------
// Wide erase and kill characters
// ---------------------------------------------------------------------------

/// The ERASE control character the merged erasechar reports.
export fn erasewchar(wch: ?*std.c.wchar_t) callconv(.c) c_int {
    const target = wch orelse return ERR;
    const value: u8 = @bitCast(erasechar());
    target.* = @intCast(value);
    return OK;
}

/// The KILL control character the merged killchar reports.
export fn killwchar(wch: ?*std.c.wchar_t) callconv(.c) c_int {
    const target = wch orelse return ERR;
    const value: u8 = @bitCast(killchar());
    target.* = @intCast(value);
    return OK;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testScreen() !*Screen {
    const sp = try screen.newterm(testing.allocator, 4, 6);
    sp.termtype = .{ .names = "termstate|terminal state test" };
    lifecycle.setCurrentScreen(sp);
    return sp;
}

fn releaseTestScreen(sp: *Screen) void {
    lifecycle.setCurrentScreen(null);
    screen.delscreen(sp);
}

test "scroll regions round trip through the WINDOW fields" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);
    const win = sp.stdscr.?;

    // A new window spans the whole screen.
    var top: c_int = -1;
    var bottom: c_int = -1;
    try testing.expectEqual(OK, wgetscrreg(windowHandle(win), &top, &bottom));
    try testing.expectEqual(@as(c_int, 0), top);
    try testing.expectEqual(@as(c_int, 3), bottom);

    try testing.expectEqual(OK, setscrreg(1, 2));
    try testing.expectEqual(OK, wgetscrreg(windowHandle(win), &top, &bottom));
    try testing.expectEqual(@as(c_int, 1), top);
    try testing.expectEqual(@as(c_int, 2), bottom);

    // C rejects inverted, negative and past-the-edge regions.
    try testing.expectEqual(ERR, wsetscrreg(windowHandle(win), 2, 1));
    try testing.expectEqual(ERR, wsetscrreg(windowHandle(win), -1, 2));
    try testing.expectEqual(ERR, wsetscrreg(windowHandle(win), 0, 4));
    try testing.expectEqual(ERR, wsetscrreg(null, 0, 1));
    try testing.expectEqual(ERR, wgetscrreg(null, &top, &bottom));
    try testing.expectEqual(ERR, wgetscrreg(windowHandle(win), null, &bottom));
    // A rejected region leaves the previous one in place.
    try testing.expectEqual(OK, wgetscrreg(windowHandle(win), &top, &bottom));
    try testing.expectEqual(@as(c_int, 1), top);
    try testing.expectEqual(@as(c_int, 2), bottom);
}

test "curs_set writes the visibility caps and returns the previous value" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);
    const term = &sp.termtype.?;
    const hide = comptime parse.lookupCap("civis").?;
    const show = comptime parse.lookupCap("cnorm").?;
    term.strings[hide.index] = .{ .value = "<HIDE>" };
    term.strings[show.index] = .{ .value = "<SHOW>" };

    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    sp.output_fd = fds[1];

    // The first call reports C's default previous value, 1.
    try testing.expectEqual(@as(c_int, 1), curs_set(0));
    try testing.expectEqual(@as(c_int, 0), curs_set(1));
    // Repeating a visibility changes nothing and returns it.
    try testing.expectEqual(@as(c_int, 1), curs_set(1));
    try testing.expectEqual(ERR, curs_set(3));

    var output: [16]u8 = undefined;
    const count = try std.posix.read(fds[0], &output);
    try testing.expectEqualStrings("<HIDE><SHOW>", output[0..count]);
}

test "use_legacy_coding validates the level and returns the previous one" {
    lifecycle.setCurrentScreen(null);
    // C needs a screen and a level from 0 to 2.
    try testing.expectEqual(ERR, use_legacy_coding(1));

    const sp = try testScreen();
    defer releaseTestScreen(sp);
    try testing.expectEqual(@as(c_int, 0), use_legacy_coding(2));
    try testing.expectEqual(@as(i32, 2), sp.legacy_coding);
    try testing.expectEqual(@as(c_int, 2), use_legacy_coding(1));
    try testing.expectEqual(@as(i32, 1), sp.legacy_coding);
    try testing.expectEqual(ERR, use_legacy_coding(3));
    try testing.expectEqual(ERR, use_legacy_coding(-1));
    try testing.expectEqual(@as(i32, 1), sp.legacy_coding);
}

test "use_extended_names returns the previous flag" {
    const first = use_extended_names(false);
    defer _ = use_extended_names(first != cabi.FALSE);
    try testing.expectEqual(cabi.TRUE, first);
    try testing.expectEqual(cabi.FALSE, use_extended_names(false));
}

test "typeahead records the descriptor on the screen" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);
    try testing.expectEqual(@as(std.posix.fd_t, -1), sp.checkfd);
    try testing.expectEqual(OK, typeahead(7));
    try testing.expectEqual(@as(std.posix.fd_t, 7), sp.checkfd);
}

test "filter and environment flags land on the pre-screen and current screen" {
    const pre = lifecycle.prescreen();
    const saved = pre.*;
    defer pre.* = saved;
    lifecycle.setCurrentScreen(null);

    try testing.expect(!pre.filter_mode);
    filter();
    try testing.expect(pre.filter_mode);
    nofilter();
    try testing.expect(!pre.filter_mode);

    use_env(false);
    try testing.expect(!pre.use_env);
    use_tioctl(true);
    try testing.expect(pre.use_tioctl);

    const sp = try screen.newterm(testing.allocator, 2, 2);
    defer screen.delscreen(sp);
    lifecycle.setCurrentScreen(sp);
    defer lifecycle.setCurrentScreen(null);
    // The exports update a screen that is already current.
    try testing.expect(sp.use_env);
    try testing.expect(!sp.use_tioctl);
    use_env(false);
    try testing.expect(!sp.use_env);
    use_tioctl(true);
    try testing.expect(sp.use_tioctl);

    // setupScreen copies the pre-screen flags onto a new screen.
    const fresh = try lifecycle.setupScreen(
        testing.allocator,
        testing.io,
        .{ .pairs = &.{.{ .name = "TERM", .value = "xterm" }} },
        .{},
    );
    defer screen.delscreen(fresh);
    try testing.expect(!fresh.use_env);
    try testing.expect(fresh.use_tioctl);
}

extern "c" fn openpty(
    amaster: *c_int,
    aslave: *c_int,
    name: ?[*]u8,
    termp: ?*const std.c.termios,
    winp: ?*const std.c.winsize,
) c_int;

test "savetty captures and resetty restores the terminal modes" {
    if (@import("builtin").os.tag == .linux) return error.SkipZigTest;

    var master: c_int = -1;
    var slave: c_int = -1;
    try testing.expectEqual(@as(c_int, 0), openpty(&master, &slave, null, null, null));
    defer _ = std.c.close(master);
    defer _ = std.c.close(slave);

    const sp = try screen.newterm(testing.allocator, 2, 4);
    defer screen.delscreen(sp);
    sp.input_fd = slave;
    lifecycle.setCurrentScreen(sp);
    defer lifecycle.setCurrentScreen(null);

    try testing.expectEqual(OK, savetty());

    var changed: std.c.termios = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.tcgetattr(slave, &changed));
    changed.lflag.ECHO = false;
    try testing.expectEqual(@as(c_int, 0), std.c.tcsetattr(slave, .NOW, &changed));

    var current: std.c.termios = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.tcgetattr(slave, &current));
    try testing.expect(!current.lflag.ECHO);

    try testing.expectEqual(OK, resetty());
    try testing.expectEqual(@as(c_int, 0), std.c.tcgetattr(slave, &current));
    try testing.expect(current.lflag.ECHO);

    // The flush controls toggle NOFLSH on the descriptor.
    noqiflush();
    try testing.expectEqual(@as(c_int, 0), std.c.tcgetattr(slave, &current));
    try testing.expect(current.lflag.NOFLSH);
    qiflush();
    try testing.expectEqual(@as(c_int, 0), std.c.tcgetattr(slave, &current));
    try testing.expect(!current.lflag.NOFLSH);
    try testing.expectEqual(OK, intrflush(null, false));
    try testing.expectEqual(@as(c_int, 0), std.c.tcgetattr(slave, &current));
    try testing.expect(current.lflag.NOFLSH);
    try testing.expectEqual(OK, intrflush(null, true));
    try testing.expectEqual(@as(c_int, 0), std.c.tcgetattr(slave, &current));
    try testing.expect(!current.lflag.NOFLSH);
}

test "erasewchar and killwchar return the saved control characters" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);

    var tty = std.mem.zeroes(std.c.termios);
    tty.cc[@backingInt(std.c.V.ERASE)] = 'X';
    tty.cc[@backingInt(std.c.V.KILL)] = 'Y';
    sp.saved_termios = tty;

    var wide: std.c.wchar_t = 0;
    try testing.expectEqual(OK, erasewchar(&wide));
    try testing.expectEqual(@as(std.c.wchar_t, 'X'), wide);
    try testing.expectEqual(OK, killwchar(&wide));
    try testing.expectEqual(@as(std.c.wchar_t, 'Y'), wide);
    try testing.expectEqual(ERR, erasewchar(null));
    try testing.expectEqual(ERR, killwchar(null));
}

const UseScreenContext = struct {
    seen: ?*SCREEN = null,
    calls: usize = 0,
};

fn useScreenCallback(handle: ?*SCREEN, data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *UseScreenContext = @ptrCast(@alignCast(data.?));
    ctx.seen = handle;
    ctx.calls += 1;
    return 42;
}

test "use_screen runs the callback on the given screen and restores the current one" {
    const first = try screen.newterm(testing.allocator, 2, 2);
    const second = try screen.newterm(testing.allocator, 2, 2);
    lifecycle.setCurrentScreen(first);
    defer lifecycle.setCurrentScreen(null);

    var ctx: UseScreenContext = .{};
    const handle = screenHandle(second);
    try testing.expectEqual(@as(c_int, 42), use_screen(handle, useScreenCallback, &ctx));
    try testing.expectEqual(@as(usize, 1), ctx.calls);
    try testing.expectEqual(@as(?*SCREEN, handle), ctx.seen);
    try testing.expectEqual(first, lifecycle.currentScreen().?);

    // Free through the C ABI so the tty binding set_term adopted is dropped.
    delscreen(screenHandle(first));
    delscreen(handle);
}

test "new_prescr returns a screen carrying the pre-screen flags" {
    const pre = lifecycle.prescreen();
    const saved = pre.*;
    defer pre.* = saved;
    pre.filter_mode = true;
    pre.use_env = false;

    const handle = new_prescr() orelse return error.OutOfMemory;
    const sp: *Screen = @ptrCast(@alignCast(handle));
    try testing.expect(sp.filtered);
    try testing.expect(!sp.use_env);
    delscreen(handle);
}

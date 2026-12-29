//! C ABI shims for the terminal lifecycle: initscr, endwin, newterm,
//! delscreen, set_term, isendwin, the input-mode switches and baudrate.
//!
//! Every export here carries the full C signature from include/curses.h and
//! delegates to the merged lifecycle over the current SCREEN
//! (src/core/lifecycle.zig). WINDOW and SCREEN are opaque to C; the pointers
//! are cast to and from the merged structs at this boundary. Allocation uses
//! the C allocator, the environment is read through libc getenv, and input and
//! output default to descriptors 0 and 1, as in the C library.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const data = @import("data.zig");
const lifecycle = @import("../core/lifecycle.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const db = @import("../tinfo/db.zig");
const fallback = @import("../gen/fallback.zig");
const termios = @import("../tty/termios.zig");
const tty_screen = @import("../tty/screen.zig");
const sigwinch = @import("../tty/sigwinch.zig");

const WINDOW = cabi.WINDOW;
const SCREEN = cabi.SCREEN;
const Screen = screen.Screen;
const Window = window.Window;
const ERR = cabi.ERR;
const OK = cabi.OK;

const allocator = std.heap.c_allocator;
const input_fd: std.posix.fd_t = std.posix.STDIN_FILENO;
const output_fd: std.posix.fd_t = std.posix.STDOUT_FILENO;

/// FILE* helpers the header declares but Zig's std.c does not wrap.
extern "c" fn fileno(stream: *std.c.FILE) c_int;
extern "c" fn cfgetospeed(termios_p: *const std.c.termios) std.c.speed_t;

/// The terminal session's working termios, mirroring SCREEN's Nttyb. C keeps
/// one per TERMINAL; this single-screen shim keeps one for the current screen.
var tty_state: ?termios.SavedTermios = null;
var tty_state_screen: ?*Screen = null;

/// Storage for the environment pairs handed to setup. The values borrow
/// getenv's process-lifetime strings.
var env_pairs: [6]db.Var = undefined;

fn processIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The variables the terminfo search list reads, through libc getenv.
fn environment() db.Env {
    const names = [_][*:0]const u8{ "TERM", "TERMINFO", "TERMINFO_DIRS", "HOME", "LINES", "COLUMNS" };
    var count: usize = 0;
    for (names) |name| {
        const value = std.c.getenv(name) orelse continue;
        env_pairs[count] = .{
            .name = std.mem.span(name),
            .value = std.mem.span(value),
        };
        count += 1;
    }
    return .{ .pairs = env_pairs[0..count] };
}

fn windowHandle(win: *Window) *WINDOW {
    return @ptrCast(win);
}

fn screenHandle(sp: *Screen) *SCREEN {
    return @ptrCast(sp);
}

fn windowFrom(handle: ?*WINDOW) ?*Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn screenFrom(handle: ?*SCREEN) ?*Screen {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

/// Alternate-screen capabilities resolved from the screen's terminfo entry.
fn capsFor(sp: *Screen) tty_screen.Caps {
    const term = if (sp.termtype) |*value| value else return .{};
    return .{
        .enter_ca_mode = term.stringBytes(fallback.caps.strings.smcup),
        .exit_ca_mode = term.stringBytes(fallback.caps.strings.rmcup),
    };
}

/// The working termios for `sp`, captured from the screen's saved original or
/// from the descriptor itself when the screen has none.
fn ensureTty(sp: *Screen) ?*termios.SavedTermios {
    if (tty_state_screen != sp) {
        tty_state = if (sp.saved_termios) |original|
            termios.SavedTermios.init(original)
        else
            termios.save(sp.input_fd) catch null;
        tty_state_screen = sp;
    }
    if (tty_state) |*state| return state;
    return null;
}

/// NOFLSH is owned by the flush-control entry points (cabi/termstate.zig),
/// which write the descriptor directly. Re-read it before applying the
/// cached working copy so a mode change cannot silently drop it.
fn syncNoflushFromFd(sp: *Screen) void {
    var current: std.c.termios = undefined;
    if (std.c.tcgetattr(sp.input_fd, &current) != 0) return;
    if (tty_state) |*state| {
        state.current.lflag.NOFLSH = current.lflag.NOFLSH;
    }
}

/// Make `sp` the owner of the working termios and apply its current mode.
fn adoptScreen(sp: *Screen) void {
    const state = ensureTty(sp) orelse return;
    syncNoflushFromFd(sp);
    if (sp.raw) {
        state.raw();
    } else if (sp.cbreak) {
        state.cbreak();
    }
    if (sp.raw or sp.cbreak) state.current.lflag.ECHO = false;
    termios.apply(sp.input_fd, state.current) catch {};
}

fn enterCbreak(sp: *Screen) c_int {
    const state = ensureTty(sp) orelse {
        setErrno(error.NotATerminal);
        return ERR;
    };
    state.cbreak();
    // The tty driver's own echo must stay off in cbreak/raw: wgetch echoes
    // manually from the SCREEN echo flag, so leaving ECHO set echoes every
    // key twice (and echoes at all under noecho()).
    state.current.lflag.ECHO = false;
    syncNoflushFromFd(sp);
    termios.apply(sp.input_fd, state.current) catch |err| {
        setErrno(err);
        return ERR;
    };
    sp.cbreak = true;
    sp.raw = false;
    return OK;
}

fn setErrno(err: anyerror) void {
    const value: c_int = switch (err) {
        error.OutOfMemory => @backingInt(std.c.E.NOMEM),
        error.TermNotSet, error.NotFound => @backingInt(std.c.E.NOENT),
        error.InvalidName,
        error.NameTooLong,
        error.InvalidArgument,
        error.InvalidDimensions,
        error.InvalidOrigin,
        => @backingInt(std.c.E.INVAL),
        error.NoScreen => @backingInt(std.c.E.NODEV),
        error.NotATerminal => @backingInt(std.c.E.NOTTY),
        else => @backingInt(std.c.E.IO),
    };
    std.c._errno().* = value;
}

fn speedValue(speed: std.c.speed_t) c_int {
    return switch (@typeInfo(std.c.speed_t)) {
        .@"enum" => @intCast(@backingInt(speed)),
        else => @intCast(speed),
    };
}

export fn initscr() callconv(.c) ?*WINDOW {
    const stdscr = lifecycle.initscr(allocator, processIo(), environment()) catch |err| {
        setErrno(err);
        // C initscr with an unusable TERM prints its diagnostic and exits;
        // it does not hand the caller a null screen to check.
        switch (err) {
            error.TermNotSet, error.InvalidName, error.NameTooLong, error.NotFound => {
                const shown: []const u8 = blk: {
                    const value = std.c.getenv("TERM") orelse break :blk "unknown";
                    const text = std.mem.span(value);
                    break :blk if (text.len == 0) "unknown" else text;
                };
                std.debug.print("ncurses: cannot initialize terminal type ($TERM=\"{s}\"); exiting\n", .{shown});
                std.process.exit(1);
            },
            else => return null,
        }
    };
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return null;
    };
    adoptScreen(sp);
    // C's setupscreen installs the SIGWINCH handler (CatchIfDefault, no
    // SA_RESTART) so a blocking wgetch wakes with KEY_RESIZE. Done at the
    // C ABI layer, not in core setupScreen, so unit tests that build
    // screens never touch the process signal disposition.
    _ = sigwinch.install();
    // C initscr leaves the terminal in cbreak mode; a call after endwin
    // resumes the screen instead of returning an exited one.
    _ = enterCbreak(sp);
    sp.exited = false;
    data.publish(sp);

    var buffer: [1024]u8 = undefined;
    const file = std.Io.File{ .handle = sp.output_fd, .flags = .{ .nonblocking = false } };
    var file_writer = file.writerStreaming(processIo(), &buffer);
    lifecycle.enterAltScreen(sp, &file_writer.interface, capsFor(sp)) catch |err| setErrno(err);
    file_writer.interface.flush() catch |err| setErrno(err);
    return windowHandle(stdscr);
}

export fn endwin() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    var buffer: [1024]u8 = undefined;
    const file = std.Io.File{ .handle = sp.output_fd, .flags = .{ .nonblocking = false } };
    var file_writer = file.writerStreaming(processIo(), &buffer);
    // Leave keypad mode before the alternate screen, as C's endwin does.
    if (sp.termtype) |*term| {
        if (term.stringBytes(fallback.caps.strings.rmkx)) |rmkx| {
            file_writer.interface.writeAll(rmkx) catch {};
        }
    }
    lifecycle.endwin(&file_writer.interface, capsFor(sp)) catch |err| {
        setErrno(err);
        return ERR;
    };
    file_writer.interface.flush() catch |err| {
        setErrno(err);
        return ERR;
    };
    tty_state = null;
    tty_state_screen = null;
    return OK;
}

export fn newterm(
    term: ?[*:0]const u8,
    outfd: ?*std.c.FILE,
    infd: ?*std.c.FILE,
) callconv(.c) ?*SCREEN {
    const output = if (outfd) |stream| fileno(stream) else output_fd;
    const input = if (infd) |stream| fileno(stream) else input_fd;
    const name: ?[]const u8 = if (term) |text| std.mem.span(text) else null;
    const sp = lifecycle.newTerm(allocator, processIo(), environment(), .{
        .term = name,
        .input_fd = input,
        .output_fd = output,
    }) catch |err| {
        setErrno(err);
        return null;
    };
    // Like C, install the first screen; a later one waits for set_term.
    if (lifecycle.currentScreen() == null) {
        lifecycle.setCurrentScreen(sp);
        _ = sigwinch.install();
        adoptScreen(sp);
        _ = enterCbreak(sp);
        data.publish(sp);
    }
    return screenHandle(sp);
}

export fn delscreen(handle: ?*SCREEN) callconv(.c) void {
    const sp = screenFrom(handle) orelse return;
    if (tty_state_screen == sp) {
        tty_state = null;
        tty_state_screen = null;
    }
    lifecycle.delscreen(sp);
    // Refresh after a deletion: when `sp` was current this clears the
    // exported pointers instead of leaving them dangling on freed windows.
    data.publish(lifecycle.currentScreen());
}

export fn set_term(new_screen: ?*SCREEN) callconv(.c) ?*SCREEN {
    const old = lifecycle.currentScreen();
    if (screenFrom(new_screen)) |sp| {
        lifecycle.setCurrentScreen(sp);
        adoptScreen(sp);
        data.publish(sp);
    }
    return if (old) |sp| screenHandle(sp) else null;
}

export fn isendwin() callconv(.c) bool {
    const sp = lifecycle.currentScreen() orelse return false;
    return sp.exited;
}

export fn cbreak() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    return enterCbreak(sp);
}

export fn nocbreak() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    const state = ensureTty(sp) orelse {
        setErrno(error.NotATerminal);
        return ERR;
    };
    state.cooked();
    syncNoflushFromFd(sp);
    termios.apply(sp.input_fd, state.current) catch |err| {
        setErrno(err);
        return ERR;
    };
    sp.cbreak = false;
    return OK;
}

export fn raw() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    const state = ensureTty(sp) orelse {
        setErrno(error.NotATerminal);
        return ERR;
    };
    state.raw();
    state.current.lflag.ECHO = false;
    syncNoflushFromFd(sp);
    termios.apply(sp.input_fd, state.current) catch |err| {
        setErrno(err);
        return ERR;
    };
    sp.raw = true;
    sp.cbreak = true;
    return OK;
}

export fn noraw() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    const state = ensureTty(sp) orelse {
        setErrno(error.NotATerminal);
        return ERR;
    };
    state.cooked();
    syncNoflushFromFd(sp);
    termios.apply(sp.input_fd, state.current) catch |err| {
        setErrno(err);
        return ERR;
    };
    sp.raw = false;
    sp.cbreak = false;
    return OK;
}

export fn echo() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    termios.echo(sp, true);
    return OK;
}

export fn noecho() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    termios.echo(sp, false);
    return OK;
}

export fn nl() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    termios.nl(sp, true);
    return OK;
}

export fn nonl() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    termios.nl(sp, false);
    return OK;
}

export fn halfdelay(timeout: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        setErrno(error.NoScreen);
        return ERR;
    };
    if (timeout < 1 or timeout > 255) {
        setErrno(error.InvalidArgument);
        return ERR;
    }
    const state = ensureTty(sp) orelse {
        setErrno(error.NotATerminal);
        return ERR;
    };
    state.cbreak();
    state.current.cc[@backingInt(std.c.V.MIN)] = 0;
    state.current.cc[@backingInt(std.c.V.TIME)] = @intCast(timeout);
    syncNoflushFromFd(sp);
    termios.apply(sp.input_fd, state.current) catch |err| {
        setErrno(err);
        return ERR;
    };
    sp.cbreak = true;
    sp.raw = false;
    return OK;
}

export fn baudrate() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const original = sp.saved_termios orelse return ERR;
    return speedValue(cfgetospeed(&original));
}

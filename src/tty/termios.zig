//! Termios modes for ncurses: raw, cbreak and cooked input plus the echo and
//! nl screen flags. Ports lib_raw.c, lib_echo.c and lib_nl.c from ncurses 6.4.
//!
//! ncurses keeps two termios values per terminal: the original captured at
//! setup (TERMINAL.Ottyb) and the working copy (TERMINAL.Nttyb) that mode
//! changes mutate. SavedTermios mirrors that pair. raw() and cbreak() mutate
//! the working copy, noraw() and nocbreak() push it back toward canonical
//! input, and endwin() restores the original byte for byte.
//!
//! echo()/noecho() and nl()/nonl() only toggle SCREEN flags; they never call
//! tcsetattr, so those flags live on core.Screen and not in this file.

const std = @import("std");
const screen = @import("../core/screen.zig");
const Screen = screen.Screen;

pub const Termios = std.c.termios;

/// The failures ncurses distinguishes on a tty: a descriptor that is not a
/// terminal (ENOTTY, which sets SCREEN._notty) and any other tcgetattr or
/// tcsetattr error.
pub const TermiosError = error{ NotATerminal, TermiosFailed };

/// The original and working termios values ncurses keeps per terminal.
pub const SavedTermios = struct {
    /// TERMINAL.Ottyb: captured once and written back on endwin.
    original: Termios,
    /// TERMINAL.Nttyb: the value mode changes read and update.
    current: Termios,

    pub fn init(original: Termios) SavedTermios {
        return .{ .original = original, .current = original };
    }

    pub fn raw(self: *SavedTermios) void {
        self.current = rawTransform(self.current);
    }

    pub fn cbreak(self: *SavedTermios) void {
        self.current = cbTransform(self.current);
    }

    pub fn cooked(self: *SavedTermios) void {
        self.current = cookedTransform(self.current, self.original);
    }
};

fn setMinTime(buf: *Termios, min: std.c.cc_t, time: std.c.cc_t) void {
    buf.cc[@backingInt(std.c.V.MIN)] = min;
    buf.cc[@backingInt(std.c.V.TIME)] = time;
}

/// C raw(): clear canonical input, signals, extended input and the input
/// translations that post-process bytes, then read one byte at a time.
/// ECHO is deliberately not part of the set; C raw() leaves it alone.
pub fn rawTransform(tty: Termios) Termios {
    var buf = tty;
    buf.lflag.ICANON = false;
    buf.lflag.ISIG = false;
    buf.lflag.IEXTEN = false;
    buf.iflag.IXON = false;
    buf.iflag.BRKINT = false;
    buf.iflag.PARMRK = false;
    setMinTime(&buf, 1, 0);
    return buf;
}

/// C cbreak(): keep signals on but read without waiting for a line, and stop
/// mapping CR to NL on input.
pub fn cbTransform(tty: Termios) Termios {
    var buf = tty;
    buf.lflag.ICANON = false;
    buf.lflag.ISIG = true;
    buf.iflag.ICRNL = false;
    setMinTime(&buf, 1, 0);
    return buf;
}

/// C noraw() followed by nocbreak(): restore canonical input and the
/// translations they force on. IEXTEN comes back from the saved original,
/// matching noraw()'s `Ottyb.c_lflag & IEXTEN`. ECHO and VMIN/VTIME are not
/// restored because C does not restore them here; use restore() for that.
pub fn cookedTransform(tty: Termios, original: Termios) Termios {
    var buf = tty;
    buf.lflag.ISIG = true;
    buf.lflag.ICANON = true;
    buf.lflag.IEXTEN = original.lflag.IEXTEN;
    buf.iflag.IXON = true;
    buf.iflag.BRKINT = true;
    buf.iflag.PARMRK = true;
    buf.iflag.ICRNL = true;
    return buf;
}

/// C echo()/noecho(): only the SCREEN flag changes, never the tty.
pub fn echo(sp: *Screen, on: bool) void {
    sp.echo = on;
}

/// C nl()/nonl(): only the SCREEN flag changes, never the tty.
pub fn nl(sp: *Screen, on: bool) void {
    sp.nl = on;
}

fn check(rc: c_int) TermiosError!void {
    return switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        // Linux reports ENOTTY for a non-tty; macOS reports ENODEV for
        // /dev/null. Both mean the descriptor has no line discipline.
        .NOTTY, .NODEV => error.NotATerminal,
        else => error.TermiosFailed,
    };
}

/// tcgetattr: capture the current tty settings into a SavedTermios.
pub fn save(fd: std.posix.fd_t) TermiosError!SavedTermios {
    var tty: Termios = undefined;
    try check(std.c.tcgetattr(fd, &tty));
    return SavedTermios.init(tty);
}

/// tcsetattr with TCSADRAIN, the action ncurses uses in SET_TTY.
pub fn apply(fd: std.posix.fd_t, tty: Termios) TermiosError!void {
    try check(std.c.tcsetattr(fd, .DRAIN, &tty));
}

/// Put the terminal back exactly as save() found it.
pub fn restore(fd: std.posix.fd_t, saved: *const SavedTermios) TermiosError!void {
    try apply(fd, saved.original);
}

fn cookedBase() Termios {
    var tty = std.mem.zeroes(Termios);
    tty.iflag.IGNBRK = true;
    tty.iflag.BRKINT = true;
    tty.iflag.PARMRK = true;
    tty.iflag.ICRNL = true;
    tty.iflag.IXON = true;
    tty.oflag.OPOST = true;
    tty.lflag.ECHO = true;
    tty.lflag.ICANON = true;
    tty.lflag.ISIG = true;
    tty.lflag.IEXTEN = true;
    tty.cc[@backingInt(std.c.V.MIN)] = 1;
    tty.cc[@backingInt(std.c.V.TIME)] = 0;
    return tty;
}

fn expectSameBytes(expected: Termios, actual: Termios) !void {
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
}

fn FlagBits(comptime F: type) type {
    return @Int(.unsigned, @bitSizeOf(F));
}

fn bits(flags: anytype) FlagBits(@TypeOf(flags)) {
    return @bitCast(flags);
}

test "rawTransform clears exactly the C raw flag set and sets VMIN and VTIME" {
    const base = cookedBase();
    const tty = rawTransform(base);

    var expected = base;
    expected.lflag = @bitCast(bits(base.lflag) & ~bits(@as(std.c.tc_lflag_t, .{
        .ICANON = true,
        .ISIG = true,
        .IEXTEN = true,
    })));
    expected.iflag = @bitCast(bits(base.iflag) & ~bits(@as(std.c.tc_iflag_t, .{
        .IXON = true,
        .BRKINT = true,
        .PARMRK = true,
    })));
    expected.cc[@backingInt(std.c.V.MIN)] = 1;
    expected.cc[@backingInt(std.c.V.TIME)] = 0;

    try expectSameBytes(expected, tty);
    // ECHO is not in the C raw set.
    try std.testing.expect(tty.lflag.ECHO);
}

test "cbTransform clears ICANON and ICRNL and sets ISIG" {
    const base = cookedBase();
    const tty = cbTransform(base);

    var expected = base;
    expected.lflag.ICANON = false;
    expected.lflag.ISIG = true;
    expected.iflag.ICRNL = false;
    expected.cc[@backingInt(std.c.V.MIN)] = 1;
    expected.cc[@backingInt(std.c.V.TIME)] = 0;

    try expectSameBytes(expected, tty);
}

test "cooked restore returns the saved value byte for byte" {
    const base = cookedBase();

    try expectSameBytes(base, cookedTransform(rawTransform(base), base));
    try expectSameBytes(base, cookedTransform(cbTransform(base), base));

    var saved = SavedTermios.init(base);
    saved.raw();
    saved.cooked();
    try expectSameBytes(base, saved.current);
    try expectSameBytes(base, saved.original);
}

test "echo and nl only flip screen flags" {
    const sp = try screen.newterm(std.testing.allocator, 2, 2);
    defer screen.delscreen(sp);

    // _nc_setupscreen defaults.
    try std.testing.expect(sp.echo);
    try std.testing.expect(sp.nl);

    echo(sp, false);
    nl(sp, false);
    try std.testing.expect(!sp.echo);
    try std.testing.expect(!sp.nl);

    echo(sp, true);
    nl(sp, true);
    try std.testing.expect(sp.echo);
    try std.testing.expect(sp.nl);
}

test "cookedTransform restores IEXTEN from the saved original" {
    var base = cookedBase();
    base.lflag.IEXTEN = false;

    const tty = cookedTransform(rawTransform(base), base);
    try std.testing.expect(!tty.lflag.IEXTEN);
}

test "fd wrappers reject a non-tty with a typed error" {
    const fd = std.c.open("/dev/null", .{});
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);

    try std.testing.expectError(error.NotATerminal, save(fd));
    try std.testing.expectError(error.NotATerminal, apply(fd, cookedBase()));
}

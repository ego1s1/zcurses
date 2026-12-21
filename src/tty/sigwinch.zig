//! SIGWINCH flag handling for terminal resizes.
//! Ports the flag-only part of ncurses/tty/lib_tstp.c: handle_SIGWINCH stores
//! one pending flag and _nc_handle_sigwinch clears it from ordinary code. The
//! handler allocates nothing, takes no locks and calls no ncurses code, so it
//! is async-signal safe; the deferred resize runs later from wgetch.
//!
//! install() mirrors CatchIfDefault(SIGWINCH, handle_SIGWINCH): it leaves an
//! application's own handler alone, and it never sets SA_RESTART so a blocking
//! read returns EINTR and wgetch can turn that into KEY_RESIZE.

const std = @import("std");

/// C SIGWINCH: the terminal size changed.
pub const signal = std.posix.SIG.WINCH;

/// C _nc_globals.have_sigwinch: the pending resize flag. One per process,
/// atomic because the signal handler stores it asynchronously.
var pending = std.atomic.Value(bool).init(false);

/// C handle_SIGWINCH: only set the flag. The resize itself is deferred.
fn handle(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    pending.store(true, .monotonic);
}

/// C _nc_handle_sigwinch: clear the flag and report whether a resize was
/// pending. The caller does the resize work outside the handler.
pub fn takePending() bool {
    return pending.swap(false, .monotonic);
}

/// Whether a resize is pending, without clearing it.
pub fn isPending() bool {
    return pending.load(.monotonic);
}

/// Record a resize without raising a signal, for tests and for callers that
/// detect the size change themselves.
pub fn markPending() void {
    pending.store(true, .monotonic);
}

/// C CatchIfDefault(SIGWINCH, handle_SIGWINCH): install the handler only when
/// SIGWINCH is default, ignored or already ours, and never with SA_RESTART.
/// Returns whether the handler is installed.
pub fn install() bool {
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(signal, null, &old);
    if (!(old.handler.handler == std.posix.SIG.DFL or
        old.handler.handler == &handle or
        old.handler.handler == std.posix.SIG.IGN))
    {
        return false;
    }

    const act = std.posix.Sigaction{
        .handler = .{ .handler = &handle },
        .mask = std.posix.sigemptyset(),
        // CatchIfDefault sets SA_RESTART for every signal except SIGWINCH:
        // the interrupted read is how wgetch learns about the resize.
        .flags = 0,
    };
    std.posix.sigaction(signal, &act, null);
    return true;
}

test "the handler sets the flag and takePending clears it" {
    // No TTY is needed: the signal is raised at this process.
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(signal, null, &old);
    defer std.posix.sigaction(signal, &old, null);

    if (!install()) return error.SkipZigTest;
    _ = takePending();
    try std.testing.expect(!isPending());

    try std.posix.raise(signal);
    try std.testing.expect(isPending());
    try std.testing.expect(takePending());
    try std.testing.expect(!takePending());
}

test "install leaves SA_RESTART off" {
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(signal, null, &old);
    defer std.posix.sigaction(signal, &old, null);

    if (!install()) return error.SkipZigTest;
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(signal, null, &current);
    try std.testing.expectEqual(
        @as(usize, 0),
        @as(usize, current.flags) & @as(usize, std.c.SA.RESTART),
    );
    try std.testing.expectEqual(&handle, current.handler.handler.?);
}

fn customHandler(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
}

test "install does not replace an application handler" {
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(signal, null, &old);
    defer std.posix.sigaction(signal, &old, null);

    const act = std.posix.Sigaction{
        .handler = .{ .handler = &customHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(signal, &act, null);
    try std.testing.expect(!install());

    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(signal, null, &current);
    try std.testing.expectEqual(&customHandler, current.handler.handler.?);
}

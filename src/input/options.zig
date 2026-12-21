//! Delay state for wgetch: nodelay, wtimeout, halfdelay and notimeout.
//! Ports the WINDOW `_delay` and `_notimeout` fields and the SCREEN `_cbreak`
//! half-delay tick from ncurses tinfo/lib_options.c, plus the delay
//! computation in base/lib_getch.c.
//!
//! `_delay` is a signed millisecond count: 0 polls once (nodelay), a negative
//! value blocks and a positive value waits that long. halfdelay(t) turns on
//! cbreak and sets a t * 100 ms tick. The merged SCREEN only carries a cbreak
//! flag, so HalfDelay keeps the tick in caller state beside it.

const std = @import("std");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");

/// C OK and ERR.
pub const OK: c_int = 0;
pub const ERR: c_int = -1;

/// C `_delay` value for a blocking read, and the fresh-window default.
pub const BLOCKING: i32 = -1;

/// C nodelay(win, flag): true polls once, false blocks again.
pub fn nodelay(win: *window.Window, flag: bool) void {
    win.delay = if (flag) 0 else BLOCKING;
}

/// C wtimeout(win, delay): set the millisecond wait. Zero polls once and a
/// negative value blocks.
pub fn wtimeout(win: *window.Window, delay: i32) void {
    win.delay = delay;
}

/// C notimeout(win, f): disable the timeout on function-key sequences. It is
/// independent of the `_delay` value.
pub fn notimeout(win: *window.Window, flag: bool) void {
    win.notimeout = flag;
}

/// C is_nodelay(win).
pub fn isNodelay(win: *const window.Window) bool {
    return win.delay == 0;
}

/// C is_notimeout(win).
pub fn isNotimeout(win: *const window.Window) bool {
    return win.notimeout;
}

/// C wgetdelay(win).
pub fn wgetdelay(win: *const window.Window) i32 {
    return win.delay;
}

/// The half-delay tick C keeps in SCREEN._cbreak. The merged SCREEN only has
/// the cbreak flag, so the tick lives in the caller state.
pub const HalfDelay = struct {
    /// C sp->_cbreak: 0 off, 1 for plain cbreak and t + 1 while
    /// halfdelay(t) is active.
    cbreak: u16 = 0,
};

/// C halfdelay(t): turn on cbreak and set a t * 100 ms tick. Only 1 to 255
/// are valid; anything else is C ERR and changes nothing.
pub fn halfdelay(sp: *screen.Screen, state: *HalfDelay, t: i32) c_int {
    if (t < 1 or t > 255) return ERR;
    sp.cbreak = true;
    state.cbreak = @intCast(t + 1);
    return OK;
}

/// The wait before reading in wgetch.
pub const Wait = union(enum) {
    /// No timed branch: the read blocks in the source.
    none,
    /// Wait indefinitely (notimeout with no finite delay).
    forever,
    /// Wait up to this many milliseconds, then time out.
    millis: i32,
};

/// The C delay computation:
/// `if (win->_notimeout || (win->_delay >= 0) || (sp->_cbreak > 1))`.
/// A half-delay tick wins over the window delay, and notimeout with no finite
/// delay waits forever.
pub fn waitFor(win: *const window.Window, sp: *const screen.Screen, half: HalfDelay) Wait {
    // nocbreak() and noraw() reset C's _cbreak to 0; the merged termios
    // module only flips SCREEN flags, so a stale tick is ignored here.
    const tick: u16 = if (sp.cbreak or sp.raw) half.cbreak else 0;
    if (!(win.notimeout or win.delay >= 0 or tick > 1)) return .none;
    if (tick > 1) return .{ .millis = (@as(i32, tick) - 1) * 100 };
    if (win.delay >= 0) return .{ .millis = win.delay };
    return .forever;
}

fn testWindow() !*window.Window {
    return window.create(std.testing.allocator, 4, 8, 0, 0, 0);
}

test "a fresh window blocks and has notimeout off" {
    const win = try testWindow();
    defer window.destroy(win, std.testing.allocator);

    try std.testing.expectEqual(BLOCKING, wgetdelay(win));
    try std.testing.expect(!isNodelay(win));
    try std.testing.expect(!isNotimeout(win));
}

test "nodelay toggles only the delay" {
    const win = try testWindow();
    defer window.destroy(win, std.testing.allocator);

    nodelay(win, true);
    try std.testing.expectEqual(@as(i32, 0), wgetdelay(win));
    try std.testing.expect(isNodelay(win));

    nodelay(win, false);
    try std.testing.expectEqual(BLOCKING, wgetdelay(win));
    try std.testing.expect(!isNodelay(win));
}

test "wtimeout sets milliseconds and notimeout stays separate" {
    const win = try testWindow();
    defer window.destroy(win, std.testing.allocator);

    wtimeout(win, 100);
    try std.testing.expectEqual(@as(i32, 100), wgetdelay(win));

    notimeout(win, true);
    try std.testing.expect(isNotimeout(win));
    try std.testing.expectEqual(@as(i32, 100), wgetdelay(win));

    wtimeout(win, BLOCKING);
    try std.testing.expect(isNotimeout(win));
}

test "halfdelay accepts 1 to 255 and ticks 100 ms per unit" {
    const sp = try screen.newterm(std.testing.allocator, 2, 2);
    defer screen.delscreen(sp);
    var state = HalfDelay{};

    try std.testing.expectEqual(ERR, halfdelay(sp, &state, 0));
    try std.testing.expectEqual(ERR, halfdelay(sp, &state, 256));
    try std.testing.expectEqual(@as(u16, 0), state.cbreak);
    try std.testing.expect(!sp.cbreak);

    try std.testing.expectEqual(OK, halfdelay(sp, &state, 1));
    try std.testing.expect(sp.cbreak);
    try std.testing.expectEqual(@as(u16, 2), state.cbreak);

    try std.testing.expectEqual(OK, halfdelay(sp, &state, 255));
    try std.testing.expectEqual(@as(u16, 256), state.cbreak);
}

test "waitFor follows the C delay precedence" {
    const sp = try screen.newterm(std.testing.allocator, 2, 2);
    defer screen.delscreen(sp);
    const win = try testWindow();
    defer window.destroy(win, std.testing.allocator);
    var state = HalfDelay{};

    // Nothing set: no timed branch.
    try std.testing.expectEqual(Wait.none, waitFor(win, sp, state));

    // nodelay is a zero millisecond wait.
    nodelay(win, true);
    try std.testing.expectEqual(Wait{ .millis = 0 }, waitFor(win, sp, state));
    nodelay(win, false);

    // A window delay is the wait.
    wtimeout(win, 100);
    try std.testing.expectEqual(Wait{ .millis = 100 }, waitFor(win, sp, state));

    // notimeout alone waits forever...
    wtimeout(win, BLOCKING);
    notimeout(win, true);
    try std.testing.expectEqual(Wait.forever, waitFor(win, sp, state));

    // ...but a half-delay tick still wins over it.
    try std.testing.expectEqual(OK, halfdelay(sp, &state, 2));
    try std.testing.expectEqual(Wait{ .millis = 200 }, waitFor(win, sp, state));

    // With cbreak off the stale tick is ignored.
    sp.cbreak = false;
    try std.testing.expectEqual(Wait.forever, waitFor(win, sp, state));
}

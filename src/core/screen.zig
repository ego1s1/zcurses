//! SCREEN registry for ncurses: owns a per-screen allocator, an intrusive
//! list of WINDOWs and the curscr, newscr and stdscr slots.
//! Mirrors the SCREEN window list and teardown in curses.priv.h and
//! lib_set_term.c / lib_newterm.c. No globals: every entry point takes an
//! explicit allocator.

const std = @import("std");
const attr = @import("attr.zig");
const line = @import("line.zig");
const window = @import("window.zig");

pub const Screen = struct {
    allocator: std.mem.Allocator,
    lines: usize,
    columns: usize,
    /// Head of the intrusive WINDOW list; links live on Window.next/prev.
    windows: ?*window.Window = null,
    curscr: ?*window.Window = null,
    newscr: ?*window.Window = null,
    stdscr: ?*window.Window = null,

    /// Allocate a blank window on this screen and link it into the registry.
    pub fn newWindow(
        self: *Screen,
        height: usize,
        width: usize,
        begy: line.NCURSES_SIZE_T,
        begx: line.NCURSES_SIZE_T,
    ) !*window.Window {
        const limit = @as(usize, @intCast(std.math.maxInt(line.NCURSES_SIZE_T)));
        if (height == 0 or width == 0 or height > limit or width > limit) {
            return error.InvalidDimensions;
        }
        if (begy < 0 or begx < 0) return error.InvalidOrigin;
        const flags = window.computeFlags(height, width, begy, begx, self.lines, self.columns);
        const win = try window.create(self.allocator, height, width, begy, begx, flags);
        self.linkWindow(win);
        return win;
    }

    fn linkWindow(self: *Screen, win: *window.Window) void {
        win.prev = null;
        win.next = self.windows;
        if (self.windows) |head| head.prev = win;
        self.windows = win;
    }

    /// Remove a window from the intrusive list without freeing it.
    pub fn unlinkWindow(self: *Screen, win: *window.Window) void {
        if (win.prev) |prev| {
            prev.next = win.next;
        } else if (self.windows == win) {
            self.windows = win.next;
        }
        if (win.next) |next| next.prev = win.prev;
        win.prev = null;
        win.next = null;
    }

    fn isParentOfRemaining(self: *const Screen, target: *const window.Window) bool {
        var it = self.windows;
        while (it) |w| : (it = w.next) {
            if (w != target and w.parent == target) return true;
        }
        return false;
    }
};

/// Create a screen with newscr, curscr and stdscr full-screen blank windows
/// in the same order as _nc_setupscreen (newscr, curscr, then stdscr).
pub fn newterm(allocator: std.mem.Allocator, lines: usize, columns: usize) !*Screen {
    const limit = @as(usize, @intCast(std.math.maxInt(line.NCURSES_SIZE_T)));
    if (lines == 0 or columns == 0 or lines > limit or columns > limit) {
        return error.InvalidDimensions;
    }

    const sp = try allocator.create(Screen);
    sp.* = .{
        .allocator = allocator,
        .lines = lines,
        .columns = columns,
        .windows = null,
        .curscr = null,
        .newscr = null,
        .stdscr = null,
    };
    errdefer delscreen(sp);

    sp.newscr = try sp.newWindow(lines, columns, 0, 0);
    sp.curscr = try sp.newWindow(lines, columns, 0, 0);
    sp.stdscr = try sp.newWindow(lines, columns, 0, 0);
    return sp;
}

/// Tear down a screen leaf first: repeatedly free a window that is not the
/// parent of any remaining window, then free the screen itself.
pub fn delscreen(sp: *Screen) void {
    while (sp.windows) |head| {
        var victim: ?*window.Window = null;
        var it: ?*window.Window = head;
        while (it) |w| : (it = w.next) {
            if (!sp.isParentOfRemaining(w)) {
                victim = w;
                break;
            }
        }
        // Only reachable if parent links form a cycle; still free every window.
        const target = victim orelse head;

        sp.unlinkWindow(target);
        if (sp.curscr == target) sp.curscr = null;
        if (sp.newscr == target) sp.newscr = null;
        if (sp.stdscr == target) sp.stdscr = null;
        window.destroy(target, sp.allocator);
    }
    sp.allocator.destroy(sp);
}

test "80 by 24 blank init via newterm" {
    const sp = try newterm(std.testing.allocator, 24, 80);
    defer delscreen(sp);

    try std.testing.expectEqual(@as(usize, 24), sp.lines);
    try std.testing.expectEqual(@as(usize, 80), sp.columns);
    try std.testing.expect(sp.newscr != null);
    try std.testing.expect(sp.curscr != null);
    try std.testing.expect(sp.stdscr != null);
    try std.testing.expect(sp.newscr != sp.curscr);
    try std.testing.expect(sp.curscr != sp.stdscr);

    const stdscr = sp.stdscr.?;
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 23), stdscr.maxy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 79), stdscr.maxx);
    try std.testing.expectEqual(
        window.ENDLINE | window.FULLWIN | window.SCROLLWIN,
        stdscr.flags,
    );
    for (0..24) |y| {
        for (0..80) |x| {
            try std.testing.expectEqual(line.blankCell(), try stdscr.getCell(y, x));
        }
    }

    // Three full-screen windows are linked into the registry.
    var count: usize = 0;
    var it = sp.windows;
    while (it) |w| : (it = w.next) count += 1;
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "two independent screens do not share state" {
    const first = try newterm(std.testing.allocator, 24, 80);
    defer delscreen(first);
    const second = try newterm(std.testing.allocator, 24, 80);
    defer delscreen(second);

    try std.testing.expect(first.windows != second.windows);
    try std.testing.expect(first.stdscr.? != second.stdscr.?);

    var glyph = line.blankCell();
    glyph.chars[0] = 'A';
    glyph.attr = attr.A_BOLD;
    try first.stdscr.?.setCell(5, 7, glyph);

    try std.testing.expectEqual(glyph, try first.stdscr.?.getCell(5, 7));
    try std.testing.expectEqual(line.blankCell(), try second.stdscr.?.getCell(5, 7));
    try std.testing.expectEqual(line.blankCell(), try first.newscr.?.getCell(5, 7));
    try std.testing.expectEqual(line.blankCell(), try first.curscr.?.getCell(5, 7));

    // Extra windows live only on the screen that created them.
    const extra = try first.newWindow(3, 5, 1, 1);
    try extra.setCell(0, 0, glyph);
    try std.testing.expectEqual(glyph, try extra.getCell(0, 0));
    var second_count: usize = 0;
    var it = second.windows;
    while (it) |w| : (it = w.next) second_count += 1;
    try std.testing.expectEqual(@as(usize, 3), second_count);
}

test "delscreen frees all windows leaf first with zero leaks" {
    const sp = try newterm(std.testing.allocator, 24, 80);

    const parent = try sp.newWindow(10, 10, 2, 2);
    const child = try sp.newWindow(4, 4, 3, 3);
    child.parent = parent;
    _ = try sp.newWindow(2, 2, 0, 0);

    var count: usize = 0;
    var it = sp.windows;
    while (it) |w| : (it = w.next) count += 1;
    try std.testing.expectEqual(@as(usize, 6), count);

    // testing.allocator fails this test if any row, cell buffer or window leaks.
    delscreen(sp);
}

test "newterm rejects invalid screen dimensions" {
    try std.testing.expectError(
        error.InvalidDimensions,
        newterm(std.testing.allocator, 0, 80),
    );
    try std.testing.expectError(
        error.InvalidDimensions,
        newterm(std.testing.allocator, 24, 0),
    );
}

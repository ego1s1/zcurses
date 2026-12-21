//! SCREEN registry for ncurses: owns a per-screen allocator, an intrusive
//! list of WINDOWs, the curscr, newscr and stdscr slots, and the terminal
//! session state the lifecycle layer fills in.
//! Mirrors the SCREEN window list and teardown in curses.priv.h and
//! lib_set_term.c / lib_newterm.c. No globals: every entry point takes an
//! explicit allocator.

const std = @import("std");
const attr = @import("attr.zig");
const cell = @import("cell.zig");
const line = @import("line.zig");
const window = @import("window.zig");
const termtype = @import("../tinfo/termtype.zig");

/// C delwin failures: the window is not registered on this screen, or it is
/// still the parent of a live subwindow.
pub const DelwinError = error{ NotInWindowList, HasSubwindows };

pub const Screen = struct {
    allocator: std.mem.Allocator,
    lines: usize,
    columns: usize,
    /// Head of the intrusive WINDOW list; links live on Window.next/prev.
    windows: ?*window.Window = null,
    curscr: ?*window.Window = null,
    newscr: ?*window.Window = null,
    stdscr: ?*window.Window = null,

    /// Input mode flags from SCREEN: raw()/noraw() and cbreak()/nocbreak()
    /// set raw and cbreak, echo()/noecho() set echo, nl()/nonl() set nl.
    /// Defaults match the _nc_setupscreen macro (nl and echo on).
    raw: bool = false,
    cbreak: bool = false,
    echo: bool = true,
    nl: bool = true,

    /// Compiled terminfo entry bytes the `termtype` borrows from. Owned by
    /// `allocator`; empty when the screen has no terminal.
    terminfo_bytes: []const u8 = &.{},
    /// Parsed terminal capabilities, borrowing from `terminfo_bytes` or from
    /// static fallback data.
    termtype: ?termtype.Termtype = null,
    /// Descriptors the session reads input from and writes output to.
    input_fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    output_fd: std.posix.fd_t = std.posix.STDOUT_FILENO,
    /// Terminal modes captured at setup; endwin writes them back.
    saved_termios: ?std.c.termios = null,
    /// The alternate screen was entered and has not been left yet.
    alt_screen_active: bool = false,
    /// endwin has detached the screen from the terminal.
    exited: bool = false,

    /// C _filtered: filter() asked for a one-line terminal. Copied from the
    /// pre-screen settings when the screen is created.
    filtered: bool = false,
    /// C _use_env: honor LINES and COLUMNS from the environment.
    use_env: bool = true,
    /// C use_tioctl: prefer the kernel's window size over the environment.
    use_tioctl: bool = false,
    /// C _legacy_coding: the level recorded by use_legacy_coding().
    legacy_coding: i32 = 0,
    /// C _cursor: -1 unknown, otherwise the visibility curs_set() last set.
    cursor: i32 = -1,
    /// C _checkfd: the descriptor typeahead() watches for pending input.
    checkfd: std.posix.fd_t = -1,
    /// C TERMINAL.Nttyb snapshot kept for reset_prog_mode.
    prog_tty: ?std.c.termios = null,
    /// C _saved_tty: the modes savetty() captured for resetty().
    saved_tty: ?std.c.termios = null,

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

    /// Finish a freshly created subwindow: add screen-relative flags that
    /// _nc_makenew computes, then link it into the registry.
    fn adoptSubwindow(self: *Screen, win: *window.Window) void {
        win.flags |= window.computeFlags(
            win.height(),
            win.width(),
            win.begy,
            win.begx,
            self.lines,
            self.columns,
        );
        self.linkWindow(win);
    }

    /// Allocate a subwindow of `parent` at offsets inside the parent and link
    /// it into this screen's registry (C derwin through _nc_makenew).
    pub fn newDerwin(
        self: *Screen,
        parent: *window.Window,
        num_lines: usize,
        num_columns: usize,
        begy: i32,
        begx: i32,
    ) !*window.Window {
        const win = try window.derwin(parent, self.allocator, num_lines, num_columns, begy, begx);
        self.adoptSubwindow(win);
        return win;
    }

    /// Allocate a subwindow at absolute screen coordinates (C subwin) and
    /// link it into this screen's registry.
    pub fn newSubwin(
        self: *Screen,
        parent: *window.Window,
        num_lines: usize,
        num_columns: usize,
        begy: i32,
        begx: i32,
    ) !*window.Window {
        const win = try window.subwin(parent, self.allocator, num_lines, num_columns, begy, begx);
        self.adoptSubwindow(win);
        return win;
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

    /// C delwin: free a registered window. Fails like C ERR when the window is
    /// not on this screen or still has live subwindows. Deleting a subwindow
    /// touches its parent; the borrowed rows are never freed.
    pub fn delwin(self: *Screen, win: *window.Window) DelwinError!void {
        var found = false;
        var has_child = false;
        var it = self.windows;
        while (it) |w| : (it = w.next) {
            if (w == win) {
                found = true;
            } else if (w.isSubwindow() and w.parentWindow() == win) {
                has_child = true;
            }
        }
        if (!found) return error.NotInWindowList;
        if (has_child) return error.HasSubwindows;

        if (win.isSubwindow()) {
            if (win.parentWindow()) |parent| parent.touch();
        } else if (self.curscr) |curscr| {
            curscr.touch();
        }

        self.unlinkWindow(win);
        if (self.curscr == win) self.curscr = null;
        if (self.newscr == win) self.newscr = null;
        if (self.stdscr == win) self.stdscr = null;
        window.destroy(win, self.allocator);
    }

    /// C mvwin: reposition a window on this screen and mark it changed.
    /// Windows must fit entirely on the screen.
    pub fn moveWindow(self: *Screen, win: *window.Window, by: i32, bx: i32) !void {
        if (win.flags & window.ISPAD != 0) return error.InvalidWindow;
        if (by < 0 or bx < 0) return error.OutOfBounds;
        const y: usize = @intCast(by);
        const x: usize = @intCast(bx);
        if (y + win.height() > self.lines or x + win.width() > self.columns) {
            return error.OutOfBounds;
        }
        win.begy = @intCast(y);
        win.begx = @intCast(x);
        win.touch();
    }

    fn isParentOfRemaining(self: *const Screen, target: *const window.Window) bool {
        var it = self.windows;
        while (it) |w| : (it = w.next) {
            if (w != target and w.parentWindow() == target) return true;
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
/// parent of any remaining window, then free the screen itself. The terminfo
/// entry is dropped before its bytes so no slice outlives the storage.
pub fn delscreen(sp: *Screen) void {
    sp.termtype = null;
    if (sp.terminfo_bytes.len != 0) {
        sp.allocator.free(sp.terminfo_bytes);
        sp.terminfo_bytes = &.{};
    }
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
    _ = try sp.newSubwin(parent, 4, 4, 3, 3);
    _ = try sp.newWindow(2, 2, 0, 0);

    var count: usize = 0;
    var it = sp.windows;
    while (it) |w| : (it = w.next) count += 1;
    try std.testing.expectEqual(@as(usize, 6), count);

    // testing.allocator fails this test if any row, cell buffer or window leaks.
    delscreen(sp);
}

test "delscreen frees the terminfo entry it owns" {
    const sp = try newterm(std.testing.allocator, 2, 2);
    sp.terminfo_bytes = try std.testing.allocator.dupe(u8, "compiled entry");
    sp.termtype = .{ .names = sp.terminfo_bytes };
    // The testing allocator fails this test if the entry bytes leak.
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

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

test "delwin refuses a parent with a live subwindow" {
    const sp = try newterm(std.testing.allocator, 24, 80);
    defer delscreen(sp);

    const parent = try sp.newWindow(10, 20, 2, 2);
    const child = try sp.newSubwin(parent, 4, 6, 3, 3);
    try std.testing.expect(child.isSubwindow());
    try std.testing.expectEqual(parent, child.parentWindow().?);
    // subwin at (3,3) on a parent at (2,2) is offset (1,1) inside it.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), child.subwindow().?.pary);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), child.subwindow().?.parx);

    try std.testing.expectError(error.HasSubwindows, sp.delwin(parent));
    // The refused parent is still registered and usable.
    try parent.setCell(0, 0, charCell('A'));
    try std.testing.expectEqual(charCell('A'), try parent.getCell(0, 0));

    // A child write lands in the parent storage.
    try child.setCell(2, 4, charCell('X'));
    try std.testing.expectEqual(charCell('X'), try parent.getCell(3, 5));

    // Deleting the child touches the parent and leaves its rows intact.
    parent.untouch();
    try std.testing.expect(!parent.isTouched());
    try sp.delwin(child);
    try std.testing.expect(parent.isTouched());
    try std.testing.expectEqual(charCell('X'), try parent.getCell(3, 5));

    // With the child gone the parent can be deleted.
    try sp.delwin(parent);
    var count: usize = 0;
    var it = sp.windows;
    while (it) |w| : (it = w.next) count += 1;
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "delwin clears stdscr curscr and newscr slots" {
    const sp = try newterm(std.testing.allocator, 24, 80);
    defer delscreen(sp);

    try sp.delwin(sp.stdscr.?);
    try std.testing.expectEqual(@as(?*window.Window, null), sp.stdscr);
    try std.testing.expect(sp.curscr != null);
    try std.testing.expect(sp.newscr != null);

    try sp.delwin(sp.curscr.?);
    try std.testing.expectEqual(@as(?*window.Window, null), sp.curscr);

    try sp.delwin(sp.newscr.?);
    try std.testing.expectEqual(@as(?*window.Window, null), sp.newscr);
    try std.testing.expectEqual(@as(?*window.Window, null), sp.windows);
}

test "delwin rejects a window that is not registered" {
    const sp = try newterm(std.testing.allocator, 24, 80);
    defer delscreen(sp);

    const loose = try window.create(std.testing.allocator, 2, 2, 0, 0, 0);
    defer window.destroy(loose, std.testing.allocator);
    try std.testing.expectError(error.NotInWindowList, sp.delwin(loose));
}

test "failed newDerwin leaves the registry unchanged" {
    const sp = try newterm(std.testing.allocator, 24, 80);
    defer delscreen(sp);

    const parent = try sp.newWindow(4, 4, 0, 0);
    try std.testing.expectError(error.InvalidArgument, sp.newDerwin(parent, 5, 5, 0, 0));

    var count: usize = 0;
    var it = sp.windows;
    while (it) |w| : (it = w.next) count += 1;
    try std.testing.expectEqual(@as(usize, 4), count);
}

test "moveWindow repositions and touches, rejecting off screen moves" {
    const sp = try newterm(std.testing.allocator, 24, 80);
    defer delscreen(sp);

    const win = try sp.newWindow(5, 10, 1, 1);
    win.untouch();
    try std.testing.expect(!win.isTouched());

    try sp.moveWindow(win, 3, 4);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.begy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.begx);
    try std.testing.expect(win.isTouched());

    try std.testing.expectError(error.OutOfBounds, sp.moveWindow(win, 20, 0));
    try std.testing.expectError(error.OutOfBounds, sp.moveWindow(win, 0, 71));
    try std.testing.expectError(error.OutOfBounds, sp.moveWindow(win, -1, 0));
    // Rejected moves leave the position alone.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.begy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.begx);
}

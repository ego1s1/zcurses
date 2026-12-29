//! Virtual-screen line operations: wmove, wclear, werase, wclrtoeol,
//! wclrtobot, wdelch, winsch and winsnstr.
//! Mirrors ncurses/base/lib_move.c, lib_clear.c, lib_erase.c, lib_clreol.c,
//! lib_clrbot.c, lib_delch.c, lib_insch.c and lib_insnstr.c.
//!
//! These are pure buffer edits on the merged WINDOW: cells change in the ldat
//! rows and the dirty range is recorded through the line model. Nothing is
//! sent to the terminal here.

const std = @import("std");
const attr = @import("../core/attr.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");
const addch = @import("addch.zig");

pub const chtype = cell.chtype;

/// Window flag bit standing in for C `_clear`. The merged WINDOW does not
/// carry the C `_clear` field yet, so wclear records it in the first unused
/// flag bit; the integration pass maps it onto the real field. The refresh
/// path (PR-023) consumes it.
pub const CLEAR: u16 = 0x80;

/// Whether wclear marked this window for a full repaint (C `win->_clear`).
pub fn isCleared(win: *const window.Window) bool {
    return win.flags & CLEAR != 0;
}

fn positionLegal(win: *const window.Window) bool {
    return win.maxy >= 0 and win.maxx >= 0 and
        win.cury >= 0 and win.curx >= 0 and
        win.cury <= win.maxy and win.curx <= win.maxx;
}

/// C wmove: move the cursor inside the window, clearing _WRAPPED and setting
/// _HASMOVED. Out-of-range positions are C's ERR.
pub fn wmove(win: *window.Window, y: i32, x: i32) error{OutOfBounds}!void {
    if (win.maxy < 0 or win.maxx < 0) return error.OutOfBounds;
    if (y < 0 or x < 0 or y > @as(i32, win.maxy) or x > @as(i32, win.maxx)) {
        return error.OutOfBounds;
    }
    win.curx = @intCast(x);
    win.cury = @intCast(y);
    win.flags &= ~window.WRAPPED;
    win.flags |= window.HASMOVED;
}

/// C _nc_bkgd: the cell fills are written with — the window background
/// re-rendered through the window's current attributes and pair.
fn fillCell(win: *window.Window) cell.NCURSES_CH_T {
    return addch.render(win, win.background);
}

/// C werase: fill every row with the background, mark each row
/// fully changed (firstchar 0, lastchar maxx), home the cursor and clear
/// _WRAPPED. Does not touch the _clear flag.
pub fn werase(win: *window.Window) void {
    if (win.maxy < 0 or win.maxx < 0) return;
    const maxy: usize = @intCast(win.maxy);
    const maxx: usize = @intCast(win.maxx);
    const blank = fillCell(win);

    for (win.line[0 .. maxy + 1]) |*row| {
        for (row.text[0 .. maxx + 1]) |*slot| slot.* = blank;
        row.firstchar = 0;
        row.lastchar = win.maxx;
    }
    win.curx = 0;
    win.cury = 0;
    win.flags &= ~window.WRAPPED;
}

/// C wclear: werase, then request a full repaint (C `_clear = TRUE`).
pub fn wclear(win: *window.Window) void {
    werase(win);
    win.flags |= CLEAR;
}

/// C wclrtoeol: clear from the cursor to the end of the line and dirty that
/// range. A cursor just wrapped on a non-bottom row clears the new line; a
/// wrapped cursor on the bottom row, or an illegal position, is C's ERR.
pub fn wclrtoeol(win: *window.Window) error{OutOfBounds}!void {
    if (win.flags & window.WRAPPED != 0 and win.cury < win.maxy) {
        win.flags &= ~window.WRAPPED;
    }
    if (win.flags & window.WRAPPED != 0 or !positionLegal(win)) {
        return error.OutOfBounds;
    }

    const y: usize = @intCast(win.cury);
    const x: usize = @intCast(win.curx);
    const row = &win.line[y];

    addch.changedToEol(row, win.curx, win.maxx);
    for (row.text[x..]) |*slot| slot.* = fillCell(win);
}

/// C wclrtobot: clear from the cursor to the end of the window, dirtying each
/// row from its start column to maxx.
pub fn wclrtobot(win: *window.Window) error{OutOfBounds}!void {
    if (!positionLegal(win)) return error.OutOfBounds;

    const blank = fillCell(win);
    var startx: usize = @intCast(win.curx);
    var y: usize = @intCast(win.cury);
    const maxy: usize = @intCast(win.maxy);
    while (y <= maxy) : (y += 1) {
        const row = &win.line[y];
        addch.changedToEol(row, @intCast(startx), win.maxx);
        for (row.text[startx..]) |*slot| slot.* = blank;
        startx = 0;
    }
}

/// C wdelch: shift the rest of the line one cell left, blank the last cell and
/// dirty from the cursor to the end of the line.
pub fn wdelch(win: *window.Window) error{OutOfBounds}!void {
    if (!positionLegal(win)) return error.OutOfBounds;

    const y: usize = @intCast(win.cury);
    const x: usize = @intCast(win.curx);
    const maxx: usize = @intCast(win.maxx);
    const row = &win.line[y];

    addch.changedToEol(row, win.curx, win.maxx);
    var i = x;
    while (i < maxx) : (i += 1) row.text[i] = row.text[i + 1];
    row.text[maxx] = fillCell(win);
}

/// C _nc_insert_ch's narrow path: insert one cell at the cursor, shifting the
/// rest of the line right, then advance the cursor by one.
fn insertCh(win: *window.Window, ch: chtype) addch.AddError!void {
    const ch8 = attr.CharOf(ch);

    // C switches on the whole chtype, so only a bare control matches.
    switch (ch) {
        '\t' => {
            const x: usize = @intCast(win.curx);
            var count = addch.tabsize - (x % addch.tabsize);
            while (count > 0) : (count -= 1) {
                try insertCh(win, ' ');
            }
        },
        '\n', '\r', '\x08' => {
            // C ignores the result of _nc_waddch_nosync here.
            addch.waddchNosync(win, addch.cellFromCh(ch)) catch {};
        },
        else => {
            if (std.ascii.isPrint(ch8) or (attr.AttrOf(ch) & attr.A_ALTCHARSET) != 0) {
                if (positionLegal(win)) {
                    const y: usize = @intCast(win.cury);
                    const x: usize = @intCast(win.curx);
                    const maxx: usize = @intCast(win.maxx);
                    const row = &win.line[y];

                    addch.changedToEol(row, win.curx, win.maxx);
                    var i = maxx;
                    while (i > x) : (i -= 1) row.text[i] = row.text[i - 1];
                    row.text[x] = addch.render(win, addch.cellFromCh(ch));
                    win.curx += 1;
                }
            } else if (std.ascii.isControl(ch8)) {
                const expanded = addch.unctrl(ch8);
                for (expanded.slice()) |byte| {
                    try insertCh(win, attr.AttrOf(ch) | byte);
                }
            }
            // Anything else needs the wide path, which lands in PR-012/035.
        },
    }
}

/// C winsch: insert a character and leave the cursor where it was.
pub fn winsch(win: *window.Window, ch: chtype) addch.AddError!void {
    const oy = win.cury;
    const ox = win.curx;
    defer {
        win.curx = ox;
        win.cury = oy;
    }
    try insertCh(win, ch);
}

/// C winsnstr: insert at most `n` bytes (all when n <= 0), ignoring per-byte
/// failures exactly as the C narrow loop does, and restore the cursor.
pub fn winsnstr(win: *window.Window, str: []const u8, n: i32) void {
    const oy = win.cury;
    const ox = win.curx;
    defer {
        win.curx = ox;
        win.cury = oy;
    }

    const count: usize = if (n <= 0) str.len else @min(@as(usize, @intCast(n)), str.len);
    for (str[0..count]) |byte| {
        if (byte == 0) break;
        insertCh(win, byte) catch {};
    }
}

/// C winsstr: winsnstr with no limit.
pub fn winsstr(win: *window.Window, str: []const u8) void {
    winsnstr(win, str, -1);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectCell(win: *window.Window, y: usize, x: usize, ch: u8) !void {
    try std.testing.expectEqual(@as(cell.wchar_t, ch), (try win.getCell(y, x)).chars[0]);
}

fn expectRow(win: *window.Window, y: usize, expected: []const u8) !void {
    for (expected, 0..) |ch, x| try expectCell(win, y, x, ch);
}

test "wmove sets the cursor and flags, rejecting illegal positions" {
    const win = try window.create(std.testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    win.flags |= window.WRAPPED;
    try wmove(win, 2, 3);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);
    try std.testing.expect(win.flags & window.WRAPPED == 0);
    try std.testing.expect(win.flags & window.HASMOVED != 0);

    try std.testing.expectError(error.OutOfBounds, wmove(win, -1, 0));
    try std.testing.expectError(error.OutOfBounds, wmove(win, 0, -1));
    try std.testing.expectError(error.OutOfBounds, wmove(win, 3, 0));
    try std.testing.expectError(error.OutOfBounds, wmove(win, 0, 4));
    // A rejected move leaves the cursor alone.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);
}

test "werase fills every row and dirties 0 to maxx" {
    const win = try window.create(std.testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try addch.waddnstr(win, "ABCDEFGHIJ", -1);
    try wmove(win, 2, 2);
    win.flags |= window.WRAPPED;
    win.untouch();

    werase(win);

    for (win.line) |row| {
        for (row.text) |slot| try std.testing.expectEqual(line.blankCell(), slot);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), row.firstchar);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), row.lastchar);
    }
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);
    try std.testing.expect(win.flags & window.WRAPPED == 0);
    // werase alone does not request a full repaint.
    try std.testing.expect(!isCleared(win));
}

test "wclear erases and sets the clear flag" {
    const win = try window.create(std.testing.allocator, 2, 3, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try addch.waddnstr(win, "abc", -1);
    try wmove(win, 1, 1);
    try std.testing.expect(!isCleared(win));

    wclear(win);
    try std.testing.expect(isCleared(win));
    try std.testing.expectEqual(@as(u16, CLEAR), win.flags & CLEAR);
    for (win.line) |row| {
        for (row.text) |slot| try std.testing.expectEqual(line.blankCell(), slot);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), row.firstchar);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), row.lastchar);
    }
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);
}

test "wclrtoeol clears from the cursor and dirties the range" {
    const win = try window.create(std.testing.allocator, 2, 5, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try addch.waddnstr(win, "abcde", -1);
    try addch.waddnstr(win, "fghi", -1);
    try wmove(win, 1, 2);
    win.untouch();

    try wclrtoeol(win);
    try expectRow(win, 1, "fg   ");
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.line[1].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.line[1].lastchar);
    // Only the cursor row changed.
    try std.testing.expect(!win.isLineTouched(0));

    // A wrapped cursor on a non-bottom row clears on the new row.
    try wmove(win, 0, 4);
    win.flags |= window.WRAPPED;
    try wclrtoeol(win);
    try std.testing.expect(win.flags & window.WRAPPED == 0);
    try expectRow(win, 0, "abcd ");
}

test "wclrtoeol rejects a wrapped cursor on the bottom row" {
    const win = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    try wmove(win, 1, 3);
    win.flags |= window.WRAPPED;
    try std.testing.expectError(error.OutOfBounds, wclrtoeol(win));
}

test "wclrtobot clears from the cursor to the last row" {
    const win = try window.create(std.testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try addch.waddnstr(win, "abcdefghij", -1);
    try wmove(win, 1, 2);
    win.untouch();

    try wclrtobot(win);
    try expectRow(win, 0, "abcd");
    try expectRow(win, 1, "ef  ");
    try expectRow(win, 2, "    ");
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.line[1].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.line[1].lastchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.line[2].firstchar);
    try std.testing.expect(!win.isLineTouched(0));
}

test "wdelch shifts the line left and blanks the last cell" {
    const win = try window.create(std.testing.allocator, 1, 6, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try addch.waddnstr(win, "ABCDE", -1);
    try wmove(win, 0, 1);
    win.untouch();

    try wdelch(win);
    try expectRow(win, 0, "ACDE  ");
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.line[0].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), win.line[0].lastchar);

    // Deleting the first cell is legal too.
    try wmove(win, 0, 0);
    try wdelch(win);
    try expectRow(win, 0, "CDE   ");
}

test "winsch shifts the line right and restores the cursor" {
    const win = try window.create(std.testing.allocator, 1, 6, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try addch.waddnstr(win, "ABCDE", -1);
    try wmove(win, 0, 2);
    win.untouch();

    try winsch(win, 'X');
    try expectRow(win, 0, "ABXCDE");
    // The cursor is where it started, as C winsch restores it.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.line[0].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), win.line[0].lastchar);

    // Inserting in the last column replaces the corner cell.
    try wmove(win, 0, 5);
    try winsch(win, 'Z');
    try expectRow(win, 0, "ABXCDZ");
}

test "winsnstr inserts at most n bytes and restores the cursor" {
    const win = try window.create(std.testing.allocator, 1, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try addch.waddnstr(win, "abc", -1);
    try wmove(win, 0, 1);
    winsnstr(win, "XYZ", 2);
    try expectRow(win, 0, "aXYbc   ");
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.curx);

    // n <= 0 means the whole string, stopping at a NUL.
    winsstr(win, "Q");
    try expectRow(win, 0, "aQXYbc  ");
    winsstr(win, "R\x00S");
    try expectRow(win, 0, "aRQXYbc ");
}

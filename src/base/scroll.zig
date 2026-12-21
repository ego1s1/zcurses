//! Virtual scrolling for ncurses windows.
//! Ports _nc_scroll_window and wscrl from ncurses/base/lib_scroll.c and
//! winsdelln from ncurses/base/lib_insdel.c. Scrolling copies the cells of
//! rows inside a region, carries each moved row's oldindex along, fills the
//! vacated rows with the blank cell and marks them _NEWINDEX, then touches
//! the region so the renderer repaints it.

const std = @import("std");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");

/// wscrl fails like C ERR when the window's scroll flag is off (scrollok).
pub const ScrollError = error{ScrollDisabled};

/// C _nc_scroll_window(win, n, top, bottom, blank): move rows inside
/// [top, bottom] by `n`. Positive `n` scrolls up (rows move toward row 0),
/// negative `n` scrolls down. Rows shifted in are filled with `blank` and
/// marked NEWINDEX; moved rows keep the oldindex of their source row. The
/// whole region is touched afterwards. An out-of-range region is ignored,
/// like the C early return.
pub fn scrollWindow(
    win: *window.Window,
    n: i32,
    top: i32,
    bottom: i32,
    blank: cell.NCURSES_CH_T,
) void {
    const maxy: i32 = win.maxy;
    if (top < 0 or bottom < top or bottom > maxy) return;

    const rows = win.line;

    // C compares loop indices against `int limit`; i64 keeps top - n and
    // bottom - n exact when n is at the edge of the int range.
    if (n < 0) {
        // Shift rows down: row `l` receives row `l + n`.
        const limit: i64 = @as(i64, top) - @as(i64, n);
        var l: i64 = bottom;
        // C: line >= limit && line >= 0 && line >= top. limit >= top here.
        while (l >= limit) : (l -= 1) {
            const to: usize = @intCast(l);
            const from: usize = @intCast(l + n);
            @memcpy(rows[to].text, rows[from].text);
            rows[to].oldindex = rows[from].oldindex;
        }
        var f: i64 = top;
        // C: line < limit && line <= maxy && line <= bottom.
        while (f < limit and f <= maxy and f <= bottom) : (f += 1) {
            const row: usize = @intCast(f);
            @memset(rows[row].text, blank);
            rows[row].oldindex = line.NEWINDEX;
        }
    } else if (n > 0) {
        // Shift rows up: row `l` receives row `l + n`.
        const limit: i64 = @as(i64, bottom) - @as(i64, n);
        var l: i64 = top;
        // C: line <= limit && line <= maxy && line <= bottom. limit <= bottom.
        while (l <= limit) : (l += 1) {
            const to: usize = @intCast(l);
            const from: usize = @intCast(l + n);
            @memcpy(rows[to].text, rows[from].text);
            rows[to].oldindex = rows[from].oldindex;
        }
        var f: i64 = bottom;
        // C: line > limit && line >= 0 && line >= top.
        while (f > limit and f >= 0 and f >= top) : (f -= 1) {
            const row: usize = @intCast(f);
            @memset(rows[row].text, blank);
            rows[row].oldindex = line.NEWINDEX;
        }
    }

    win.touchLine(@intCast(top), @intCast(bottom - top + 1)) catch unreachable;
}

/// C wscrl(win, n): scroll the window by `n` when the window's scroll flag is
/// on. Scroll regions (wsetscrreg) are not ported yet, so the region is the
/// whole window. C fills with the window background (_nc_bkgd), which the
/// merged WINDOW does not carry yet, so the blank cell is used.
pub fn wscrl(win: *window.Window, n: i32) ScrollError!void {
    if (!win.isScrollok()) return error.ScrollDisabled;
    if (n != 0) {
        scrollWindow(win, n, 0, win.maxy, line.blankCell());
    }
}

/// C winsdelln(win, n): n > 0 inserts n lines above the cursor, n < 0 deletes
/// n lines from the cursor down, by scrolling by -n from _cury to _maxy.
/// Like C it does not check the scroll flag.
pub fn winsdelln(win: *window.Window, n: i32) void {
    if (n != 0) {
        // C negates n in int (undefined at INT_MIN); wrapping matches the
        // two's complement result.
        scrollWindow(win, -%n, win.cury, win.maxy, line.blankCell());
    }
}

const testing = std.testing;

/// A cell that encodes the source row it came from: 'A' + row in the first
/// character slot and the row in ext_color.
fn markerCell(marker: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = marker;
    c.ext_color = @as(c_int, marker) - @as(c_int, 'A');
    return c;
}

/// Reset every row to its marker, its own oldindex and no touch state, so a
/// later scroll's moves and touchline show up as changes.
fn fillMarked(win: *window.Window) void {
    for (0..win.height()) |y| {
        for (0..win.width()) |x| {
            win.setCell(y, x, markerCell(@intCast('A' + y))) catch unreachable;
        }
        win.line[y].oldindex = @intCast(y);
    }
    win.untouch();
}

fn expectRow(win: *window.Window, y: usize, marker: ?u8) !void {
    for (0..win.width()) |x| {
        const actual = try win.getCell(y, x);
        if (marker) |m| {
            try testing.expectEqual(markerCell(m), actual);
        } else {
            try testing.expectEqual(line.blankCell(), actual);
        }
    }
}

fn expectGrid(win: *window.Window, expected: []const ?u8) !void {
    try testing.expectEqual(win.height(), expected.len);
    for (expected, 0..) |marker, y| try expectRow(win, y, marker);
}

fn expectOldindex(win: *window.Window, expected: []const line.NCURSES_SIZE_T) !void {
    try testing.expectEqual(win.height(), expected.len);
    for (expected, 0..) |index, y| {
        try testing.expectEqual(index, win.line[y].oldindex);
    }
}

test "scroll up by one matches the C row moves" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 6, 5, 0, 0, 0);
    defer window.destroy(win, allocator);
    fillMarked(win);

    scrollWindow(win, 1, 0, win.maxy, line.blankCell());

    // C: limit = bottom - n; row y takes row y + n for y <= limit, then the
    // last n rows are blanked and marked _NEWINDEX.
    try expectGrid(win, &[_]?u8{ 'B', 'C', 'D', 'E', 'F', null });
    try expectOldindex(win, &[_]line.NCURSES_SIZE_T{ 1, 2, 3, 4, 5, line.NEWINDEX });
}

test "scroll up by two matches the C row moves" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 6, 5, 0, 0, 0);
    defer window.destroy(win, allocator);
    fillMarked(win);

    scrollWindow(win, 2, 0, win.maxy, line.blankCell());

    try expectGrid(win, &[_]?u8{ 'C', 'D', 'E', 'F', null, null });
    try expectOldindex(win, &[_]line.NCURSES_SIZE_T{
        2, 3, 4, 5, line.NEWINDEX, line.NEWINDEX,
    });
}

test "scroll down by one matches the C row moves" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 6, 5, 0, 0, 0);
    defer window.destroy(win, allocator);
    fillMarked(win);

    scrollWindow(win, -1, 0, win.maxy, line.blankCell());

    // C: row y takes row y + n (n negative) walking down from bottom, then
    // the first |n| rows are blanked and marked _NEWINDEX.
    try expectGrid(win, &[_]?u8{ null, 'A', 'B', 'C', 'D', 'E' });
    try expectOldindex(win, &[_]line.NCURSES_SIZE_T{
        line.NEWINDEX, 0, 1, 2, 3, 4,
    });
}

test "scroll region moves only rows inside it and touches only them" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 6, 5, 0, 0, 0);
    defer window.destroy(win, allocator);
    fillMarked(win);

    // top 1 bottom 4 scroll up by 1: limit = 3, row 4 is blanked.
    scrollWindow(win, 1, 1, 4, line.blankCell());
    try expectGrid(win, &[_]?u8{ 'A', 'C', 'D', 'E', null, 'F' });
    try expectOldindex(win, &[_]line.NCURSES_SIZE_T{ 0, 2, 3, 4, line.NEWINDEX, 5 });
    for (0..6) |y| {
        try testing.expectEqual(y >= 1 and y <= 4, win.isLineTouched(y));
    }

    // A shift larger than the region blanks every row in it.
    scrollWindow(win, -100, 1, 3, line.blankCell());
    try expectGrid(win, &[_]?u8{ 'A', null, null, null, null, 'F' });
    try expectOldindex(win, &[_]line.NCURSES_SIZE_T{
        0, line.NEWINDEX, line.NEWINDEX, line.NEWINDEX, line.NEWINDEX, 5,
    });

    // An out-of-range region is ignored, like C.
    scrollWindow(win, 1, -1, 5, line.blankCell());
    scrollWindow(win, 1, 3, 2, line.blankCell());
    scrollWindow(win, 1, 0, 6, line.blankCell());
    try expectGrid(win, &[_]?u8{ 'A', null, null, null, null, 'F' });
}

test "wscrl is rejected unless scrollok is set" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 4, 3, 0, 0, 0);
    defer window.destroy(win, allocator);
    fillMarked(win);

    try testing.expect(!win.isScrollok());
    try testing.expectError(error.ScrollDisabled, wscrl(win, 1));
    // A refused scroll leaves the grid alone.
    try expectRow(win, 0, 'A');
    try expectRow(win, 3, 'D');

    win.scrollok(true);
    try testing.expect(win.isScrollok());
    try wscrl(win, 1);
    try expectGrid(win, &[_]?u8{ 'B', 'C', 'D', null });

    // n == 0 is a no-op that still succeeds while scrolling is enabled.
    try wscrl(win, 0);
    try expectGrid(win, &[_]?u8{ 'B', 'C', 'D', null });
}

test "winsdelln delegates to scroll by minus n from the cursor" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 6, 5, 0, 0, 0);
    defer window.destroy(win, allocator);
    fillMarked(win);
    win.cury = 2;

    // Insert 2 lines above the cursor: scroll down by 2 in [2, maxy].
    winsdelln(win, 2);
    try expectGrid(win, &[_]?u8{ 'A', 'B', null, null, 'C', 'D' });
    try expectOldindex(win, &[_]line.NCURSES_SIZE_T{
        0, 1, line.NEWINDEX, line.NEWINDEX, 2, 3,
    });

    // Reset and delete 2 lines from the cursor: scroll up by 2 in [2, maxy].
    fillMarked(win);
    win.cury = 2;
    // Like C, winsdelln does not require the scroll flag.
    try testing.expect(!win.isScrollok());
    winsdelln(win, -2);
    try expectGrid(win, &[_]?u8{ 'A', 'B', 'E', 'F', null, null });
    try expectOldindex(win, &[_]line.NCURSES_SIZE_T{
        0, 1, 4, 5, line.NEWINDEX, line.NEWINDEX,
    });

    // n == 0 leaves the grid untouched.
    winsdelln(win, 0);
    try expectGrid(win, &[_]?u8{ 'A', 'B', 'E', 'F', null, null });
}

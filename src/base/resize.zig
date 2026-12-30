//! Window and screen resizing.
//! Ports ncurses/base/wresize.c and the screen-window part of
//! ncurses/base/resizeterm.c, plus the TIOCGWINSZ size query from
//! ncurses/tinfo/lib_setup.c.
//!
//! wresize builds a complete replacement row array before touching the
//! window, so an allocation failure leaves the window exactly as it was.
//! Surviving cells keep their contents: shrinking truncates, growing fills
//! with blanks. Subwindows borrow their rows from the parent, so they may only
//! resize inside it.

const std = @import("std");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const ops = @import("ops.zig");

/// C ERR cases of wresize plus the allocator failure.
pub const ResizeError = std.mem.Allocator.Error || error{
    InvalidDimensions,
    SubwindowTooLarge,
};

/// The terminal's line and column count.
pub const Size = struct {
    lines: usize,
    columns: usize,
};

/// C wresize(win, ToLines, ToCols): rebuild `win` at the new size.
///
/// A subwindow may only grow or shrink inside its parent. Owned windows keep
/// their cell buffers when only the height changes; otherwise each surviving
/// row gets a new buffer with the overlapping cells copied and the rest
/// blanked. New rows are blank. The cursor clamps to the new last row and
/// column. The parent's row storage is never touched.
///
/// C also repairs subwindows of `win` here through the global window list;
/// call repairSubwindows afterwards for that, since this port has no globals.
pub fn wresize(
    allocator: std.mem.Allocator,
    win: *window.Window,
    new_lines: usize,
    new_columns: usize,
) ResizeError!void {
    const limit = @as(usize, @intCast(std.math.maxInt(line.NCURSES_SIZE_T)));
    if (new_lines == 0 or new_columns == 0 or new_lines > limit or new_columns > limit) {
        return error.InvalidDimensions;
    }
    const new_maxy: line.NCURSES_SIZE_T = @intCast(new_lines - 1);
    const new_maxx: line.NCURSES_SIZE_T = @intCast(new_columns - 1);
    if (new_maxy == win.maxy and new_maxx == win.maxx) return;

    const old_height = win.height();
    const old_width = win.width();
    const old = win.line;
    const sub = win.subwindow();

    if (sub) |s| {
        // C: pary + new maxy must stay within the parent's last index.
        if (@as(i32, s.pary) + @as(i32, new_maxy) > s.parent.maxy or
            @as(i32, s.parx) + @as(i32, new_maxx) > s.parent.maxx)
        {
            return error.SubwindowTooLarge;
        }
    }

    const rows = try allocator.alloc(line.Ldat, new_lines);
    var built: usize = 0;
    errdefer {
        // Free only cell buffers allocated here. With the width unchanged,
        // rows before the old height reuse the window's existing text and
        // must survive the failure untouched.
        const first_fresh = if (new_columns != old_width) 0 else old_height;
        var i = first_fresh;
        while (i < built) : (i += 1) rows[i].deinit(allocator);
        allocator.free(rows);
    }

    var row: usize = 0;
    while (row < new_lines) : (row += 1) {
        if (sub) |s| {
            const parent_row = @as(usize, @intCast(s.pary)) + row;
            const offset = @as(usize, @intCast(s.parx));
            rows[row] = .{
                .text = s.parent.line[parent_row].text[offset..][0..new_columns],
                .firstchar = 0,
                .lastchar = 0,
                .oldindex = @intCast(row),
                .storage = .borrowed,
            };
        } else if (row < old_height) {
            if (new_columns == old_width) {
                // Same width: keep the cell buffer, only its row entry moves.
                rows[row] = old[row];
                rows[row].oldindex = @intCast(row);
            } else {
                const text = try allocator.alloc(cell.NCURSES_CH_T, new_columns);
                const copy = @min(old_width, new_columns);
                @memcpy(text[0..copy], old[row].text[0..copy]);
                for (text[copy..]) |*slot| slot.* = line.blankCell();
                rows[row] = .{
                    .text = text,
                    .firstchar = old[row].firstchar,
                    .lastchar = old[row].lastchar,
                    .oldindex = @intCast(row),
                    .storage = .owned,
                };
            }
        } else {
            rows[row] = try line.Ldat.initBlank(allocator, new_columns, @intCast(row));
        }

        // C's touch-range fixup: surviving rows keep their range, then it is
        // widened to the new cells when growing or reset when shrinking.
        if (row < old_height) {
            rows[row].firstchar = old[row].firstchar;
            rows[row].lastchar = old[row].lastchar;
        } else {
            rows[row].firstchar = 0;
            rows[row].lastchar = new_maxx;
        }
        if (new_columns != old_width or row >= old_height) {
            const begin: i32 = if (row < old_height) @intCast(old_width) else 0;
            if (@as(i32, new_maxx) >= begin) {
                if (@as(i32, rows[row].firstchar) < begin) {
                    rows[row].firstchar = @intCast(begin);
                }
            } else {
                rows[row].firstchar = 0;
            }
            rows[row].lastchar = new_maxx;
        }
        built = row + 1;
    }

    // Dispose of the old cell buffers: rows past the new height when the
    // width is unchanged (the rest were kept), otherwise every old row.
    if (sub == null) {
        if (new_columns == old_width) {
            var r = new_lines;
            while (r < old_height) : (r += 1) old[r].deinit(allocator);
        } else {
            for (old) |*old_row| old_row.deinit(allocator);
        }
    }
    allocator.free(old);

    win.line = rows;
    win.maxy = new_maxy;
    win.maxx = new_maxx;
    // C also clamps _regtop and _regbottom; the merged WINDOW has no scroll
    // region fields yet.
    if (win.curx > win.maxx) win.curx = win.maxx;
    if (win.cury > win.maxy) win.cury = win.maxy;
}

/// C repair_subwindows: after `cmp`'s row storage changed, clamp every direct
/// subwindow into it and re-point the borrowed rows, recursively. Needs the
/// screen's window registry, which wresize itself does not carry.
pub fn repairSubwindows(sp: *screen.Screen, cmp: *window.Window) void {
    var it = sp.windows;
    while (it) |win| : (it = win.next) {
        const sub = win.subwindow() orelse continue;
        if (sub.parent != cmp) continue;

        var pary = sub.pary;
        var parx = sub.parx;
        // REPAIR1: an offset past the parent's last index clamps to it.
        if (pary > cmp.maxy) pary = cmp.maxy;
        if (parx > cmp.maxx) parx = cmp.maxx;

        // REPAIR2: the subwindow must end inside the parent.
        if (@as(i32, win.maxy) + @as(i32, pary) > cmp.maxy) {
            win.maxy = cmp.maxy - pary;
        }
        if (@as(i32, win.maxx) + @as(i32, parx) > cmp.maxx) {
            win.maxx = cmp.maxx - parx;
        }

        // REPAIR3: cursor and scroll region stay inside the subwindow.
        if (win.cury > win.maxy) win.cury = win.maxy;
        if (win.curx > win.maxx) win.curx = win.maxx;

        win.ownership = .{ .subwindow = .{
            .parent = cmp,
            .pary = pary,
            .parx = parx,
        } };
        for (0..win.height()) |row| {
            const parent_row = @as(usize, @intCast(pary)) + row;
            const offset = @as(usize, @intCast(parx));
            win.line[row].text = cmp.line[parent_row].text[offset..][0..win.width()];
        }
        repairSubwindows(sp, win);
    }
}

/// C resizeterm for the merged SCREEN: resize curscr, newscr and stdscr to
/// the new terminal size, repair their subwindows and record the size on the
/// screen. C also walks every other window; the merged SCREEN only tracks
/// these three slots plus the registry. A zero size is C ERR.
pub fn resizeterm(sp: *screen.Screen, new_lines: usize, new_columns: usize) ResizeError!void {
    if (new_lines == 0 or new_columns == 0) return error.InvalidDimensions;
    const slots = [_]*?*window.Window{ &sp.curscr, &sp.newscr, &sp.stdscr };
    for (slots) |slot| {
        const win = slot.* orelse continue;
        try wresize(sp.allocator, win, new_lines, new_columns);
        repairSubwindows(sp, win);
    }
    sp.lines = new_lines;
    sp.columns = new_columns;
    // The physical terminal rearranged its grid without asking us (rows
    // cropped or padded at its own anchor), so curscr no longer mirrors
    // it cell for cell. Force the next doupdate down the clear-and-
    // repaint path, as C's resizeterm leaves curscr->_clear set.
    if (sp.curscr) |curscr| curscr.flags |= ops.CLEAR;
}

/// C _nc_get_screensize: read the kernel's window size for `fd` through
/// TIOCGWINSZ. The descriptor is injected so callers pick the terminal; null
/// means not a tty (or an unusable zero size) and the caller keeps its
/// configured dimensions.
pub fn terminalSize(fd: std.posix.fd_t) ?Size {
    var ws: std.c.winsize = std.mem.zeroes(std.c.winsize);
    const request: c_int = @intCast(std.c.T.IOCGWINSZ);
    if (std.c.ioctl(fd, request, &ws) != 0) return null;
    return sizeFromWinsize(ws);
}

/// Convert a kernel winsize to a Size, rejecting a zero dimension.
pub fn sizeFromWinsize(ws: std.c.winsize) ?Size {
    if (ws.row == 0 or ws.col == 0) return null;
    return .{ .lines = ws.row, .columns = ws.col };
}

const testing = std.testing;

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

test "wresize grows a window keeping cells and blanking new space" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 2, 3, 0, 0, 0);
    defer window.destroy(win, allocator);

    try win.setCell(0, 0, charCell('A'));
    try win.setCell(1, 2, charCell('Z'));
    win.cury = 1;
    win.curx = 2;

    try wresize(allocator, win, 4, 5);

    try testing.expectEqual(@as(usize, 4), win.height());
    try testing.expectEqual(@as(usize, 5), win.width());
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.maxy);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.maxx);
    try testing.expectEqual(charCell('A'), try win.getCell(0, 0));
    try testing.expectEqual(charCell('Z'), try win.getCell(1, 2));
    try testing.expectEqual(line.blankCell(), try win.getCell(1, 3));
    try testing.expectEqual(line.blankCell(), try win.getCell(3, 4));
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);
}

test "wresize shrinks a window and clamps the cursor" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 4, 6, 0, 0, 0);
    defer window.destroy(win, allocator);

    for (0..4) |y| {
        for (0..6) |x| {
            try win.setCell(y, x, charCell(@intCast('A' + y * 6 + x)));
        }
    }
    win.cury = 3;
    win.curx = 5;

    try wresize(allocator, win, 2, 4);

    try testing.expectEqual(@as(usize, 2), win.height());
    try testing.expectEqual(@as(usize, 4), win.width());
    try testing.expectEqual(charCell('A'), try win.getCell(0, 0));
    try testing.expectEqual(charCell('D'), try win.getCell(0, 3));
    try testing.expectEqual(charCell('G'), try win.getCell(1, 0));
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);
}

test "wresize keeps cell buffers when only the height changes" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 3, 4, 0, 0, 0);
    defer window.destroy(win, allocator);

    try win.setCell(0, 0, charCell('Q'));
    const kept = win.line[0].text.ptr;
    try wresize(allocator, win, 5, 4);
    try testing.expectEqual(kept, win.line[0].text.ptr);
    try testing.expectEqual(charCell('Q'), try win.getCell(0, 0));

    try wresize(allocator, win, 2, 4);
    try testing.expectEqual(kept, win.line[0].text.ptr);
    try testing.expectEqual(@as(usize, 2), win.height());
}

test "a failed wresize leaves the window untouched" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 3, 3, 0, 0, 0);
    defer window.destroy(win, allocator);

    for (0..3) |y| {
        for (0..3) |x| {
            try win.setCell(y, x, charCell(@intCast('a' + y * 3 + x)));
        }
    }
    win.cury = 2;
    win.curx = 2;

    // Fail on the second new cell buffer: the row array and one row have
    // already been allocated when wresize gives up.
    var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = 2 });
    try testing.expectError(error.OutOfMemory, wresize(failing.allocator(), win, 5, 4));

    try testing.expectEqual(@as(usize, 3), win.height());
    try testing.expectEqual(@as(usize, 3), win.width());
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);
    for (0..3) |y| {
        for (0..3) |x| {
            try testing.expectEqual(charCell(@intCast('a' + y * 3 + x)), try win.getCell(y, x));
        }
    }
}

test "wresize rejects a subwindow that does not fit its parent" {
    const allocator = testing.allocator;
    const parent = try window.create(allocator, 4, 5, 0, 0, 0);
    defer window.destroy(parent, allocator);
    const child = try window.derwin(parent, allocator, 2, 3, 1, 1);
    defer window.destroy(child, allocator);

    // parx 1 + new maxx 4 overflows the parent's maxx 4.
    try testing.expectError(error.SubwindowTooLarge, wresize(allocator, child, 2, 5));
    // pary 1 + new maxy 3 overflows the parent's maxy 3.
    try testing.expectError(error.SubwindowTooLarge, wresize(allocator, child, 4, 3));
    // A rejected resize changed nothing.
    try testing.expectEqual(@as(usize, 2), child.height());
    try testing.expectEqual(@as(usize, 3), child.width());

    try child.setCell(0, 0, charCell('X'));
    try wresize(allocator, child, 3, 4);
    try testing.expectEqual(@as(usize, 3), child.height());
    try testing.expectEqual(@as(usize, 4), child.width());
    // Rows still alias the parent and writes stay shared.
    try testing.expectEqual(charCell('X'), try parent.getCell(1, 1));
    try testing.expectEqual(parent.line[3].text[1..5].ptr, child.line[2].text.ptr);
    try child.setCell(2, 3, charCell('Y'));
    try testing.expectEqual(charCell('Y'), try parent.getCell(3, 4));
}

test "resizeterm resizes the screen windows and repairs subwindows" {
    const sp = try screen.newterm(testing.allocator, 24, 80);
    defer screen.delscreen(sp);

    const curscr = sp.curscr.?;
    const newscr = sp.newscr.?;
    const stdscr = sp.stdscr.?;
    try curscr.setCell(2, 2, charCell('C'));
    try newscr.setCell(1, 1, charCell('N'));
    try stdscr.setCell(0, 0, charCell('S'));
    stdscr.cury = 20;
    stdscr.curx = 70;

    const sub = try sp.newSubwin(stdscr, 5, 5, 15, 70);

    try resizeterm(sp, 10, 20);

    try testing.expectEqual(@as(usize, 10), sp.lines);
    try testing.expectEqual(@as(usize, 20), sp.columns);
    for ([_]*window.Window{ curscr, newscr, stdscr }) |win| {
        try testing.expectEqual(@as(usize, 10), win.height());
        try testing.expectEqual(@as(usize, 20), win.width());
    }
    try testing.expectEqual(charCell('C'), try curscr.getCell(2, 2));
    try testing.expectEqual(charCell('N'), try newscr.getCell(1, 1));
    try testing.expectEqual(charCell('S'), try stdscr.getCell(0, 0));
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 9), stdscr.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 19), stdscr.curx);

    // The subwindow was clamped into the smaller screen and re-pointed.
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), sub.height());
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), sub.width());
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 9), sub.subwindow().?.pary);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 19), sub.subwindow().?.parx);
    try testing.expectEqual(stdscr.line[9].text[19..20].ptr, sub.line[0].text.ptr);

    // Growing back re-points the borrowed row at the new parent storage.
    try resizeterm(sp, 12, 25);
    try testing.expectEqual(@as(usize, 12), sp.lines);
    try testing.expectEqual(@as(usize, 25), sp.columns);
    try testing.expectEqual(stdscr.line[9].text[19..20].ptr, sub.line[0].text.ptr);

    try testing.expectError(error.InvalidDimensions, resizeterm(sp, 0, 20));
    try testing.expectEqual(@as(usize, 12), sp.lines);
}

test "terminalSize reports nothing for a non-tty descriptor" {
    const fd = std.c.open("/dev/null", .{});
    try testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try testing.expectEqual(@as(?Size, null), terminalSize(fd));
}

test "sizeFromWinsize rejects zero dimensions" {
    try testing.expectEqual(@as(?Size, null), sizeFromWinsize(.{
        .row = 0,
        .col = 80,
        .xpixel = 0,
        .ypixel = 0,
    }));
    try testing.expectEqual(@as(?Size, null), sizeFromWinsize(.{
        .row = 24,
        .col = 0,
        .xpixel = 0,
        .ypixel = 0,
    }));
    try testing.expectEqual(Size{ .lines = 24, .columns = 80 }, sizeFromWinsize(.{
        .row = 24,
        .col = 80,
        .xpixel = 0,
        .ypixel = 0,
    }).?);
}

extern "c" fn openpty(
    amaster: *c_int,
    aslave: *c_int,
    name: ?[*]u8,
    termp: ?*const std.c.termios,
    winp: ?*const std.c.winsize,
) c_int;

test "terminalSize reads TIOCGWINSZ from a pty" {
    if (@import("builtin").os.tag == .linux) {
        // openpty lives in libutil, which this test root does not link.
        return error.SkipZigTest;
    } else {
        var master: c_int = -1;
        var slave: c_int = -1;
        var want = std.c.winsize{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        try testing.expectEqual(@as(c_int, 0), openpty(&master, &slave, null, null, &want));
        defer _ = std.c.close(master);
        defer _ = std.c.close(slave);

        const size = terminalSize(slave) orelse return error.Unexpected;
        try testing.expectEqual(@as(usize, 24), size.lines);
        try testing.expectEqual(@as(usize, 80), size.columns);
    }
}

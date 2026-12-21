//! Pads and pad refreshes: newpad, subpad, pnoutrefresh, prefresh and
//! pechochar.
//! Mirrors ncurses/base/lib_pad.c; subpad aliases rows through the merged
//! derwin.
//!
//! A pad is an ordinary WINDOW carrying the pad flag: it may be larger than
//! the screen, is never addressed directly, and only a rectangle of it is
//! copied into newscr by pnoutrefresh. The merged WINDOW already has the pad
//! bit (`window.ISPAD`), so no local flag is defined here.
//!
//! The merged WINDOW does not carry C's `_pad` viewport cache, `_leaveok`,
//! `_yoffset` or `_clear` fields. `_clear` rides on the shared `ops.CLEAR`
//! flag bit, `_yoffset` is taken as zero and leaveok is not propagated here
//! (update.Options carries it for doupdate). pechochar therefore takes the
//! viewport that C would have read from `_pad`.

const std = @import("std");
const addch = @import("addch.zig");
const ops = @import("ops.zig");
const cchar = @import("../core/cchar.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const putchar = @import("../tty/putchar.zig");
const update = @import("../tty/update.zig");

/// Failures of the pad operations proper. `NotAPad` is C's ERR from the
/// IS_PAD checks, `OutOfBounds` its ERR for a viewport outside the target.
pub const PadError = error{ NotAPad, OutOfBounds };

/// Failures of the refreshing entry points: the pad checks plus everything
/// doupdate can report.
pub const Error = PadError || update.Error;

pub const chtype = cell.chtype;

/// C IS_PAD: the window carries the _ISPAD flag.
pub fn isPad(win: *const window.Window) bool {
    return win.flags & window.ISPAD != 0;
}

/// C newpad(l, c): allocate a pad of `lines` by `columns` cells. A pad is an
/// owned window with exactly the _ISPAD flag; it is never positioned on the
/// screen until a refresh copies part of it out.
pub fn newpad(allocator: std.mem.Allocator, lines: usize, columns: usize) !*window.Window {
    return window.create(allocator, lines, columns, 0, 0, window.ISPAD);
}

/// C subpad(orig, l, c, begy, begx): a subwindow of a pad. The parent must be
/// a pad; rows alias the parent exactly like derwin.
pub fn subpad(
    allocator: std.mem.Allocator,
    orig: *window.Window,
    lines: usize,
    columns: usize,
    begy: i32,
    begx: i32,
) !*window.Window {
    if (!isPad(orig)) return error.NotAPad;
    return window.derwin(orig, allocator, lines, columns, begy, begx);
}

/// C pnoutrefresh(win, pminrow, pmincol, sminrow, smincol, smaxrow, smaxcol):
/// copy the pad viewport [pminrow..pmaxrow] x [pmincol..pmaxcol] into
/// `target` (normally the screen's newscr) at [sminrow..smaxrow] x
/// [smincol..smaxcol], both corners inclusive.
///
/// Negative origins are read as zero and the viewport is trimmed back to the
/// pad's limits, exactly like C. Copied pad rows are marked unchanged for the
/// next refresh; target cells that differ are marked changed for doupdate.
pub fn pnoutrefresh(
    pad: *window.Window,
    target: *window.Window,
    pminrow_in: i32,
    pmincol_in: i32,
    sminrow_in: i32,
    smincol_in: i32,
    smaxrow_in: i32,
    smaxcol_in: i32,
) PadError!void {
    if (!isPad(pad)) return error.NotAPad;

    // Negative values are interpreted as zero, like C.
    const pminrow: i32 = @max(pminrow_in, 0);
    const pmincol: i32 = @max(pmincol_in, 0);
    const sminrow: i32 = @max(sminrow_in, 0);
    const smincol: i32 = @max(smincol_in, 0);

    // Trim the caller's screen rectangle back to the pad's limits. C does
    // this in int arithmetic; i64 keeps the intermediate sums exact.
    var smaxrow: i64 = smaxrow_in;
    var smaxcol: i64 = smaxcol_in;
    var pmaxrow: i64 = @as(i64, pminrow) + smaxrow - sminrow;
    var pmaxcol: i64 = @as(i64, pmincol) + smaxcol - smincol;

    if (pmaxrow > pad.maxy) {
        smaxrow -= pmaxrow - pad.maxy;
        pmaxrow = @as(i64, pminrow) + smaxrow - sminrow;
    }
    if (pmaxcol > pad.maxx) {
        smaxcol -= pmaxcol - pad.maxx;
        pmaxcol = @as(i64, pmincol) + smaxcol - smincol;
    }

    if (smaxrow >= @as(i64, @intCast(target.height())) or
        smaxcol >= @as(i64, @intCast(target.width())) or
        sminrow > smaxrow or smincol > smaxcol)
    {
        return error.OutOfBounds;
    }

    const last_row: usize = @intCast(pmaxrow);
    const last_col: usize = @intCast(pmaxcol);
    const target_last_row: usize = @intCast(target.maxy);
    const first_col: usize = @intCast(pmincol);

    var i: usize = @intCast(pminrow);
    var m: usize = @intCast(sminrow);
    while (i <= last_row and m <= target_last_row) : ({
        i += 1;
        m += 1;
    }) {
        const oline = &pad.line[i];
        const nline = &target.line[m];
        var j: usize = first_col;
        var n: usize = @intCast(smincol);
        while (j <= last_col) : ({
            j += 1;
            n += 1;
        }) {
            var ch = oline.text[j];
            // Special case for the leftmost character of the displayed
            // area: only half of a double-width character may be visible,
            // so show a blank carrying its base cell's attributes.
            if (j == first_col and j > 0 and cchar.isWidecExt(ch)) {
                const base = oline.text[j - 1];
                ch = line.blankCell();
                ch.attr = base.attr;
                ch.ext_color = base.ext_color;
            }
            if (!putchar.charEqual(ch, nline.text[n])) {
                nline.text[n] = ch;
                addch.changedCell(nline, @intCast(n));
            }
        }
        oline.firstchar = line.NOCHANGE;
        oline.lastchar = line.NOCHANGE;
        oline.oldindex = @intCast(i);
    }

    // Reset scroll-hint debris outside the displayed rows, so a later call
    // does not mistake a stale index for a displayed row (C's cleanup loops).
    var above: i32 = pminrow - 1;
    while (above >= 0 and pad.line[@intCast(above)].oldindex >= 0) : (above -= 1) {
        pad.line[@intCast(above)].oldindex = line.NEWINDEX;
    }
    var below: i32 = @intCast(pmaxrow + 1);
    while (below <= pad.maxy and pad.line[@intCast(below)].oldindex >= 0) : (below += 1) {
        pad.line[@intCast(below)].oldindex = line.NEWINDEX;
    }

    pad.begy = @intCast(sminrow);
    pad.begx = @intCast(smincol);

    if (ops.isCleared(pad)) {
        pad.flags &= ~ops.CLEAR;
        target.flags |= ops.CLEAR;
    }

    // Use the pad's cursor when it is visible in the viewport. C also checks
    // leaveok, which is not on the merged WINDOW yet.
    if (pad.cury >= pminrow and pad.curx >= pmincol and
        pad.cury <= pmaxrow and pad.curx <= pmaxcol)
    {
        target.cury = @intCast(@as(i32, pad.cury) - pminrow + sminrow);
        target.curx = @intCast(@as(i32, pad.curx) - pmincol + smincol);
    }
    pad.flags &= ~window.HASMOVED;
}

/// C prefresh(win, ...): show a pad viewport and flush the resulting screen
/// changes through doupdate over the screen's curscr and newscr.
pub fn prefresh(
    writer: *std.Io.Writer,
    sp: *screen.Screen,
    pad: *window.Window,
    pminrow: i32,
    pmincol: i32,
    sminrow: i32,
    smincol: i32,
    smaxrow: i32,
    smaxcol: i32,
    caps: update.Caps,
    options: update.Options,
    state: *update.State,
) Error!void {
    const target = sp.newscr orelse return error.NoScreen;
    try pnoutrefresh(
        pad,
        target,
        pminrow,
        pmincol,
        sminrow,
        smincol,
        smaxrow,
        smaxcol,
    );
    try update.doupdate(writer, sp, caps, options, state);
}

/// C pechochar(pad, ch): add one cell to the pad and refresh its viewport.
/// C reuses the viewport cached in `_pad` by the previous refresh; the merged
/// WINDOW has no such cache, so the viewport is passed in. Like C, the add
/// result is ignored and the refresh still runs. C falls back to wechochar for
/// a non-pad; that path needs wrefresh, so a non-pad is rejected with NotAPad.
pub fn pechochar(
    writer: *std.Io.Writer,
    sp: *screen.Screen,
    pad: *window.Window,
    ch: chtype,
    pminrow: i32,
    pmincol: i32,
    sminrow: i32,
    smincol: i32,
    smaxrow: i32,
    smaxcol: i32,
    caps: update.Caps,
    options: update.Options,
    state: *update.State,
) Error!void {
    if (!isPad(pad)) return error.NotAPad;
    addch.waddch(pad, ch) catch {};
    try prefresh(
        writer,
        sp,
        pad,
        pminrow,
        pmincol,
        sminrow,
        smincol,
        smaxrow,
        smaxcol,
        caps,
        options,
        state,
    );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A cell that encodes its source coordinates: row letter in the first wide
/// slot and column in ext_color.
fn markerCell(row: usize, col: usize) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = @intCast('A' + row % 26);
    c.ext_color = @intCast(col);
    return c;
}

fn fillMarked(win: *window.Window) void {
    for (0..win.height()) |y| {
        for (0..win.width()) |x| {
            win.setCell(y, x, markerCell(y, x)) catch unreachable;
        }
    }
}

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

fn testCaps() update.Caps {
    return .{
        .move_caps = .{ .cup = "\x1b[%i%p1%d;%p2%dH" },
        .move_costs = .{ .cup = 8 },
    };
}

test "newpad and subpad create a pad and an aliasing subwindow" {
    const allocator = testing.allocator;
    const pad = try newpad(allocator, 6, 8);
    defer window.destroy(pad, allocator);

    try testing.expect(isPad(pad));
    // A pad carries exactly _ISPAD, never the screen-edge flags.
    try testing.expectEqual(window.ISPAD, pad.flags);
    try testing.expect(!pad.isSubwindow());
    try testing.expectEqual(@as(usize, 6), pad.height());
    try testing.expectEqual(@as(usize, 8), pad.width());
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), pad.begy);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), pad.begx);
    for (pad.line) |row| try testing.expectEqual(line.Storage.owned, row.storage);

    const sub = try subpad(allocator, pad, 3, 4, 1, 2);
    defer window.destroy(sub, allocator);

    try testing.expect(isPad(sub));
    try testing.expectEqual(window.ISPAD | window.SUBWIN, sub.flags);
    try testing.expect(sub.isSubwindow());
    try testing.expectEqual(pad, sub.parentWindow().?);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), sub.subwindow().?.pary);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), sub.subwindow().?.parx);
    try testing.expectEqual(@as(usize, 3), sub.height());
    try testing.expectEqual(@as(usize, 4), sub.width());
    for (0..3) |y| {
        try testing.expectEqual(pad.line[1 + y].text[2..6].ptr, sub.line[y].text.ptr);
        try testing.expectEqual(line.Storage.borrowed, sub.line[y].storage);
    }

    // A write through the subpad lands in the pad's storage.
    try sub.setCell(1, 1, charCell('X'));
    try testing.expectEqual(charCell('X'), try pad.getCell(2, 3));
}

test "subpad requires a pad parent" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 4, 4, 0, 0, 0);
    defer window.destroy(win, allocator);

    try testing.expectError(error.NotAPad, subpad(allocator, win, 2, 2, 0, 0));
}

test "pnoutrefresh requires a pad" {
    const allocator = testing.allocator;
    const win = try window.create(allocator, 3, 4, 0, 0, 0);
    defer window.destroy(win, allocator);
    const target = try window.create(allocator, 3, 4, 0, 0, 0);
    defer window.destroy(target, allocator);

    try testing.expectError(error.NotAPad, pnoutrefresh(win, target, 0, 0, 0, 0, 2, 3));
}

test "pnoutrefresh copies the viewport slice and marks pad rows unchanged" {
    const allocator = testing.allocator;
    const pad = try newpad(allocator, 10, 20);
    defer window.destroy(pad, allocator);
    fillMarked(pad);

    const target = try window.create(allocator, 5, 8, 0, 0, 0);
    defer window.destroy(target, allocator);
    target.untouch();

    // Pad rows 2..6, columns 3..9 land at target rows 0..4, columns 1..7.
    try pnoutrefresh(pad, target, 2, 3, 0, 1, 4, 7);

    for (0..5) |y| {
        for (0..8) |x| {
            const expected = if (x >= 1) markerCell(2 + y, x - 1 + 3) else line.blankCell();
            try testing.expectEqual(expected, try target.getCell(y, x));
        }
        // Only the copied columns are dirty on the target.
        try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), target.line[y].firstchar);
        try testing.expectEqual(@as(line.NCURSES_SIZE_T, 7), target.line[y].lastchar);
    }

    // Every copied pad row is unchanged and remembers its source index.
    for (2..7) |y| {
        try testing.expectEqual(line.NOCHANGE, pad.line[y].firstchar);
        try testing.expectEqual(line.NOCHANGE, pad.line[y].lastchar);
        try testing.expectEqual(@as(line.NCURSES_SIZE_T, @intCast(y)), pad.line[y].oldindex);
    }
    try testing.expect(!pad.isLineTouched(2));
    // Rows outside the viewport keep their dirty state but lose a stale
    // scroll-hint index.
    try testing.expect(pad.isLineTouched(0));
    try testing.expect(pad.isLineTouched(9));
    for ([_]usize{ 0, 1, 7, 8, 9 }) |y| {
        try testing.expectEqual(line.NEWINDEX, pad.line[y].oldindex);
    }
}

test "pnoutrefresh clips negative origins to zero" {
    const allocator = testing.allocator;
    const pad = try newpad(allocator, 4, 6);
    defer window.destroy(pad, allocator);
    fillMarked(pad);

    const target = try window.create(allocator, 4, 6, 0, 0, 0);
    defer window.destroy(target, allocator);
    target.untouch();

    try pnoutrefresh(pad, target, -2, -3, -1, -1, 2, 3);

    // All origins become zero: pad rows 0..2, columns 0..3 are copied.
    for (0..3) |y| {
        for (0..4) |x| {
            try testing.expectEqual(markerCell(y, x), try target.getCell(y, x));
        }
    }
    try testing.expectEqual(line.blankCell(), try target.getCell(3, 0));
}

test "pnoutrefresh trims the viewport to the pad limits" {
    const allocator = testing.allocator;
    const pad = try newpad(allocator, 4, 5);
    defer window.destroy(pad, allocator);
    fillMarked(pad);

    const target = try window.create(allocator, 6, 8, 0, 0, 0);
    defer window.destroy(target, allocator);
    target.untouch();

    // pmaxrow 6 and pmaxcol 8 are trimmed to maxy 3 and maxx 4, shrinking
    // smaxrow to 2 and smaxcol to 3. Pad rows 1..3, columns 1..4 are copied.
    try pnoutrefresh(pad, target, 1, 1, 0, 0, 5, 7);

    for (0..3) |y| {
        for (0..4) |x| {
            try testing.expectEqual(markerCell(1 + y, 1 + x), try target.getCell(y, x));
        }
    }
    // Rows past the trimmed rectangle are untouched.
    try testing.expect(!target.isLineTouched(3));
    try testing.expectEqual(line.blankCell(), try target.getCell(3, 0));
}

test "pnoutrefresh rejects a viewport outside the target" {
    const allocator = testing.allocator;
    const pad = try newpad(allocator, 3, 3);
    defer window.destroy(pad, allocator);
    const target = try window.create(allocator, 2, 2, 0, 0, 0);
    defer window.destroy(target, allocator);

    // smaxrow beyond the target's last row.
    try testing.expectError(error.OutOfBounds, pnoutrefresh(pad, target, 0, 0, 0, 0, 2, 1));
    // smaxcol beyond the target's last column.
    try testing.expectError(error.OutOfBounds, pnoutrefresh(pad, target, 0, 0, 0, 0, 1, 2));
    // Inverted rectangles.
    try testing.expectError(error.OutOfBounds, pnoutrefresh(pad, target, 0, 0, 1, 0, 0, 1));
    try testing.expectError(error.OutOfBounds, pnoutrefresh(pad, target, 0, 0, 0, 1, 1, 0));
}

test "prefresh copies into newscr and doupdates through a capture writer" {
    const allocator = testing.allocator;
    const sp = try screen.newterm(allocator, 3, 10);
    defer screen.delscreen(sp);

    const pad = try newpad(allocator, 2, 4);
    defer window.destroy(pad, allocator);
    try pad.setCell(0, 0, charCell('A'));
    try pad.setCell(0, 1, charCell('B'));
    try pad.setCell(1, 0, charCell('C'));
    try pad.setCell(1, 1, charCell('D'));
    // A visible pad cursor is carried over to newscr by pnoutrefresh.
    pad.cury = 1;
    pad.curx = 1;

    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var state: update.State = .{ .cursor = .{ .row = 0, .col = 0 } };

    try prefresh(&writer, sp, pad, 0, 0, 0, 0, 1, 3, testCaps(), .{}, &state);

    // The viewport reached newscr cell for cell...
    try testing.expectEqual(charCell('A'), try sp.newscr.?.getCell(0, 0));
    try testing.expectEqual(charCell('B'), try sp.newscr.?.getCell(0, 1));
    try testing.expectEqual(charCell('C'), try sp.newscr.?.getCell(1, 0));
    try testing.expectEqual(charCell('D'), try sp.newscr.?.getCell(1, 1));
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), sp.newscr.?.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), sp.newscr.?.curx);
    // ...and doupdate painted it: AB, move, CD, then the cursor at (1,1).
    try testing.expectEqualStrings("AB\x1b[2;1HCD\x1b[2;2H", writer.buffered());
    try testing.expectEqual(charCell('A'), try sp.curscr.?.getCell(0, 0));
    try testing.expectEqual(charCell('D'), try sp.curscr.?.getCell(1, 1));

    // The pad rows were consumed by the refresh.
    for (0..2) |y| {
        try testing.expectEqual(line.NOCHANGE, pad.line[y].firstchar);
        try testing.expectEqual(line.NOCHANGE, pad.line[y].lastchar);
    }
}

test "pechochar writes one cell and refreshes" {
    const allocator = testing.allocator;
    const sp = try screen.newterm(allocator, 2, 6);
    defer screen.delscreen(sp);

    const pad = try newpad(allocator, 1, 3);
    defer window.destroy(pad, allocator);

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var state: update.State = .{ .cursor = .{ .row = 0, .col = 0 } };

    try pechochar(&writer, sp, pad, 'Z', 0, 0, 0, 0, 0, 0, testCaps(), .{}, &state);

    try testing.expectEqual(charCell('Z'), try pad.getCell(0, 0));
    try testing.expectEqual(charCell('Z'), try sp.newscr.?.getCell(0, 0));
    try testing.expect(writer.buffered().len > 0);

    const not_pad = try window.create(allocator, 1, 2, 0, 0, 0);
    defer window.destroy(not_pad, allocator);
    try testing.expectError(
        error.NotAPad,
        pechochar(&writer, sp, not_pad, 'Q', 0, 0, 0, 0, 0, 0, testCaps(), .{}, &state),
    );
}

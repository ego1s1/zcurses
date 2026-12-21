//! Virtual-screen output primitives: waddch, waddnstr and waddchnstr.
//! Mirrors ncurses/base/lib_addch.c (the narrow waddch_literal core path and
//! waddch_nosync) and ncurses/base/lib_addstr.c.
//!
//! These are pure buffer edits: cells are written into the merged WINDOW's
//! ldat rows and the changed range is recorded through the line model
//! (CHANGED_CELL, CHANGED_RANGE, CHANGED_TO_EOL). No terminal output happens
//! here; doupdate consumes the dirty ranges later.
//!
//! The merged WINDOW does not carry the C background cell, attribute word or
//! color field yet. A freshly made window has A_NORMAL attributes, a blank
//! background and pair 0, which is exactly what this module assumes:
//! render() is an identity under those defaults and fills use blankCell().
//!
//! Only narrow byte cells are handled. Wide characters, combining sequences
//! and multibyte decoding are PR-012/PR-035.

const std = @import("std");
const attr = @import("../core/attr.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");
const ops = @import("ops.zig");

pub const chtype = cell.chtype;

/// TABSIZE default from ncurses.
pub const tabsize: usize = 8;

/// Failures of the narrow add path. `OutOfBounds` is C's failed
/// CHECK_POSITION (ERR), `CannotScroll` is C's wrap or newline at the bottom
/// of the window with scrollok false, and `WideNotSupported` marks input that
/// needs the wide path landing in a later PR.
pub const AddError = error{ OutOfBounds, CannotScroll, WideNotSupported };

// ---------------------------------------------------------------------------
// Changed-range bookkeeping (curses.priv.h CHANGED_CELL/CHANGED_RANGE/
// CHANGED_TO_EOL)
// ---------------------------------------------------------------------------

/// C CHANGED_CELL(line, col): note one changed column.
pub fn changedCell(row: *line.Ldat, col: line.NCURSES_SIZE_T) void {
    if (row.firstchar == line.NOCHANGE) {
        row.firstchar = col;
        row.lastchar = col;
    } else if (col < row.firstchar) {
        row.firstchar = col;
    } else if (col > row.lastchar) {
        row.lastchar = col;
    }
}

/// C CHANGED_RANGE(line, start, end): widen the dirty range to cover it.
pub fn changedRange(row: *line.Ldat, start: line.NCURSES_SIZE_T, end: line.NCURSES_SIZE_T) void {
    if (row.firstchar == line.NOCHANGE or row.firstchar > start) {
        row.firstchar = start;
    }
    if (row.lastchar == line.NOCHANGE or row.lastchar < end) {
        row.lastchar = end;
    }
}

/// C CHANGED_TO_EOL(line, start, end): dirty from start through end.
pub fn changedToEol(row: *line.Ldat, start: line.NCURSES_SIZE_T, end: line.NCURSES_SIZE_T) void {
    if (row.firstchar == line.NOCHANGE or row.firstchar > start) {
        row.firstchar = start;
    }
    row.lastchar = end;
}

// ---------------------------------------------------------------------------
// Cell construction and rendering
// ---------------------------------------------------------------------------

/// C GetPair: the extended-color field wins over the color bits in attr.
fn getPair(ch: cell.NCURSES_CH_T) i32 {
    if (ch.ext_color != 0) return ch.ext_color;
    return @intCast(attr.PairNumber(ch.attr));
}

/// C SetPair in an extended-color build: record the pair in ext_color and
/// keep the legacy color bits in attr (clamped to the eight-bit field).
fn setPair(ch: *cell.NCURSES_CH_T, pair: i32) void {
    ch.ext_color = pair;
    const clamped: u8 = if (pair <= 0)
        0
    else if (pair > 255)
        255
    else
        @intCast(pair);
    ch.attr = (ch.attr & ~attr.A_COLOR) | attr.ColorPair(clamped);
}

/// C SetChar2: keep the character byte and the attribute bits, then move the
/// color pair into ext_color as SetChar does in an extended-color build.
pub fn cellFromCh(ch: chtype) cell.NCURSES_CH_T {
    var result = line.blankCell();
    result.chars[0] = attr.CharOf(ch);
    result.attr = attr.AttrOf(ch);
    setPair(&result, @intCast(attr.PairNumber(ch)));
    return result;
}

/// C render_char for a default window. WINDOW_ATTRS, _nc_bkgd and _color are
/// not on the merged WINDOW yet; with A_NORMAL attributes, a blank background
/// and pair 0 every branch of render_char leaves the cell unchanged.
pub fn render(win: *const window.Window, ch: cell.NCURSES_CH_T) cell.NCURSES_CH_T {
    _ = win;
    return ch;
}

/// The first wide character of a cell as a narrow byte, or an error when the
/// cell needs the wide path.
fn narrowByte(ch: cell.NCURSES_CH_T) AddError!u8 {
    if (ch.chars[1] != 0) return error.WideNotSupported;
    const wc = ch.chars[0];
    if (wc < 0 or wc > 0xFF) return error.WideNotSupported;
    return @intCast(wc);
}

fn positionLegal(win: *const window.Window) bool {
    return win.maxy >= 0 and win.maxx >= 0 and
        win.cury >= 0 and win.curx >= 0 and
        win.cury <= win.maxy and win.curx <= win.maxx;
}

// ---------------------------------------------------------------------------
// Cursor movement helpers (lib_addch.c)
// ---------------------------------------------------------------------------

/// C newline_forces_scroll with the default scroll region (top 0, bottom
/// maxy). Moves `ypos` down one row and reports whether it is already at the
/// bottom.
fn newlineForcesScroll(win: *const window.Window, ypos: *line.NCURSES_SIZE_T) bool {
    if (ypos.* >= 0 and ypos.* <= win.maxy) {
        if (ypos.* == win.maxy) {
            ypos.* = win.maxy;
            return true;
        } else if (ypos.* < win.maxy) {
            ypos.* += 1;
        }
    } else if (ypos.* < win.maxy) {
        ypos.* += 1;
    }
    return false;
}

/// C wrap_to_next_line. Scrolling is PR-009, so reaching the bottom row with
/// scroll disabled reports `CannotScroll` after the corner cell was written,
/// exactly like C with scrollok false.
fn wrapToNextLine(win: *window.Window) AddError!void {
    win.flags |= window.WRAPPED;
    if (newlineForcesScroll(win, &win.cury)) {
        win.curx = win.maxx;
        return error.CannotScroll;
    }
    win.curx = 0;
}

/// C waddch_literal for a one-column character.
pub fn waddchLiteral(win: *window.Window, ch: cell.NCURSES_CH_T) AddError!void {
    if (!positionLegal(win)) return error.OutOfBounds;

    const y: usize = @intCast(win.cury);
    const x: usize = @intCast(win.curx);
    const row = &win.line[y];

    changedCell(row, win.curx);
    row.text[x] = render(win, ch);

    const next = x + 1;
    if (next > @as(usize, @intCast(win.maxx))) {
        return wrapToNextLine(win);
    }
    win.curx = @intCast(next);
}

/// uctrl expansion of one byte, matching the generated ncurses unctrl table
/// for the C locale: "^X" for controls, "~X" for 128-159 and "M-X" for 160-255.
pub const Uctrl = struct {
    buf: [3]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Uctrl) []const u8 {
        return self.buf[0..self.len];
    }
};

/// C unctrl for one byte in the C locale.
pub fn unctrl(t: u8) Uctrl {
    var result = Uctrl{};
    if (t < 32) {
        result.buf[0] = '^';
        result.buf[1] = t + 64;
        result.len = 2;
    } else if (t == 127) {
        result.buf[0] = '^';
        result.buf[1] = '?';
        result.len = 2;
    } else if (t < 127) {
        result.buf[0] = t;
        result.len = 1;
    } else if (t < 160) {
        result.buf[0] = '~';
        result.buf[1] = t - 64;
        result.len = 2;
    } else {
        result.buf[0] = 'M';
        result.buf[1] = '-';
        result.buf[2] = t - 128;
        result.len = 3;
    }
    return result;
}

/// C waddch_nosync: literal for printable or A_ALTCHARSET cells, control
/// handling otherwise (tab, newline, carriage return, backspace and unctrl
/// expansion of the remaining bytes).
pub fn waddchNosync(win: *window.Window, ch: cell.NCURSES_CH_T) AddError!void {
    const byte = try narrowByte(ch);

    if ((ch.attr & attr.A_ALTCHARSET) != 0 or
        (std.ascii.isPrint(byte) and !std.ascii.isControl(byte)))
    {
        return waddchLiteral(win, ch);
    }
    if (!positionLegal(win)) return error.OutOfBounds;

    switch (byte) {
        '\t' => try addTab(win, ch),
        '\n' => try addNewline(win),
        '\r' => {
            win.curx = 0;
            win.flags &= ~window.WRAPPED;
        },
        '\x08' => {
            if (win.curx == 0) return;
            win.curx -= 1;
            win.flags &= ~window.WRAPPED;
        },
        else => {
            const expanded = unctrl(byte);
            for (expanded.slice()) |b| {
                var sch = line.blankCell();
                sch.chars[0] = b;
                sch.attr = ch.attr;
                setPair(&sch, getPair(ch));
                try waddchLiteral(win, sch);
            }
        },
    }
}

fn addTab(win: *window.Window, ch: cell.NCURSES_CH_T) AddError!void {
    const cur: usize = @intCast(win.curx);
    const target = cur + (tabsize - (cur % tabsize));

    // C condition with scroll disabled:
    // (!win->_scroll && (y == win->_regbottom)) || (x <= win->_maxx).
    if (win.cury == win.maxy or target <= @as(usize, @intCast(win.maxx))) {
        var blank = line.blankCell();
        blank.attr |= ch.attr & attr.A_ATTRIBUTES;
        while (@as(usize, @intCast(win.curx)) < target) {
            try waddchLiteral(win, blank);
        }
        win.curx = @intCast(target);
    } else {
        ops.wclrtoeol(win) catch {};
        win.flags |= window.WRAPPED;
        var y = win.cury;
        if (newlineForcesScroll(win, &y)) {
            win.curx = win.maxx;
            return error.CannotScroll;
        }
        win.curx = 0;
        win.cury = y;
    }
}

fn addNewline(win: *window.Window) AddError!void {
    ops.wclrtoeol(win) catch {};
    var y = win.cury;
    if (newlineForcesScroll(win, &y)) {
        return error.CannotScroll;
    }
    win.curx = 0;
    win.cury = y;
    win.flags &= ~window.WRAPPED;
}

/// C waddch: convert the chtype to a cell and add it. The _nc_synchook call
/// emits nothing until the terminal layer lands, so this is a buffer edit only.
pub fn waddch(win: *window.Window, ch: chtype) AddError!void {
    return waddchNosync(win, cellFromCh(ch));
}

/// C waddnstr: add at most `n` bytes (all when negative), stopping at the
/// first add failure. At the lower-right corner the corner cell is written and
/// the next byte is not, matching C.
pub fn waddnstr(win: *window.Window, str: []const u8, n: i32) AddError!void {
    var left: usize = if (n < 0) std.math.maxInt(usize) else @intCast(n);
    for (str) |byte| {
        if (byte == 0 or left == 0) break;
        left -= 1;
        var ch = line.blankCell();
        ch.chars[0] = byte; // SetChar(ch, byte, A_NORMAL)
        try waddchNosync(win, ch);
    }
}

/// C waddstr: waddnstr with no limit.
pub fn waddstr(win: *window.Window, str: []const u8) AddError!void {
    return waddnstr(win, str, -1);
}

/// C waddchnstr: copy chtype cells directly from the cursor to the end of the
/// line, without moving the cursor or wrapping. The dirty range is widened by
/// the clamped count, as the C macro does even when a NUL stops the copy early.
pub fn waddchnstr(win: *window.Window, astr: []const chtype, n: i32) error{OutOfBounds}!void {
    if (!positionLegal(win)) return error.OutOfBounds;

    const x: usize = @intCast(win.curx);
    const y: usize = @intCast(win.cury);

    var count: usize = if (n < 0) blk: {
        var c: usize = 0;
        while (c < astr.len and astr[c] != 0) : (c += 1) {}
        break :blk c;
    } else @intCast(n);

    const room = @as(usize, @intCast(win.maxx)) - x + 1;
    if (count > room) count = room;
    if (count == 0) return;

    const row = &win.line[y];
    var i: usize = 0;
    while (i < count and attr.CharOf(astr[i]) != 0) : (i += 1) {
        row.text[i + x] = cellFromCh(astr[i]);
    }
    changedRange(row, win.curx, @intCast(x + count - 1));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectCell(win: *window.Window, y: usize, x: usize, ch: u8) !void {
    try std.testing.expectEqual(@as(cell.wchar_t, ch), (try win.getCell(y, x)).chars[0]);
}

test "wrap at the last column advances and flags, corner reports error" {
    const win = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    win.untouch();

    try waddch(win, 'A');
    try waddch(win, 'B');
    try waddch(win, 'C');
    // Writing in the last column of a non-bottom row wraps to the next row.
    try waddch(win, 'D');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);
    try std.testing.expect(win.flags & window.WRAPPED != 0);

    try waddch(win, 'E');
    try waddch(win, 'F');
    try waddch(win, 'G');
    // The corner cell is written, then the wrap fails with scroll disabled.
    try std.testing.expectError(error.CannotScroll, waddch(win, 'H'));
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);

    const expect_row0 = "ABCD";
    const expect_row1 = "EFGH";
    for (expect_row0, 0..) |ch, x| try expectCell(win, 0, x, ch);
    for (expect_row1, 0..) |ch, x| try expectCell(win, 1, x, ch);

    // Every touched row records the columns it changed.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.line[0].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.line[0].lastchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.line[1].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.line[1].lastchar);
}

test "addstr stops at the corner without wrapping past it" {
    const wide = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(wide, std.testing.allocator);
    try waddnstr(wide, "ABCDEFG", -1);
    // D wrapped from the right edge of row 0 to the start of row 1.
    for ("ABCD", 0..) |ch, x| try expectCell(wide, 0, x, ch);
    for ("EFG", 0..) |ch, x| try expectCell(wide, 1, x, ch);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), wide.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), wide.curx);

    const corner = try window.create(std.testing.allocator, 1, 3, 0, 0, 0);
    defer window.destroy(corner, std.testing.allocator);
    try std.testing.expectError(error.CannotScroll, waddnstr(corner, "ABCD", -1));
    // C is written in the corner, D is never reached.
    for ("ABC", 0..) |ch, x| try expectCell(corner, 0, x, ch);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), corner.curx);
    try std.testing.expect(corner.flags & window.WRAPPED != 0);
}

test "addnstr limit and empty string" {
    const win = try window.create(std.testing.allocator, 1, 6, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    try waddnstr(win, "abcdef", 3);
    try expectCell(win, 0, 0, 'a');
    try expectCell(win, 0, 1, 'b');
    try expectCell(win, 0, 2, 'c');
    try expectCell(win, 0, 3, ' ');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);
    try waddnstr(win, "ignored", 0);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);

    // A NUL ends the string like C's *str condition.
    try waddnstr(win, "xy\x00z", -1);
    try expectCell(win, 0, 3, 'x');
    try expectCell(win, 0, 4, 'y');
    try expectCell(win, 0, 5, ' ');
}

test "newline clears to end of line and moves down" {
    const win = try window.create(std.testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    try waddnstr(win, "ab", -1);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);
    win.untouch();

    try waddch(win, '\n');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);
    // The old row was cleared from the cursor to the end and stays dirty.
    try expectCell(win, 0, 2, ' ');
    try expectCell(win, 0, 3, ' ');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.line[0].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.line[0].lastchar);

    // At the bottom row a newline fails with scroll disabled.
    try ops.wmove(win, 2, 0);
    try std.testing.expectError(error.CannotScroll, waddch(win, '\n'));
}

test "control characters expand through unctrl" {
    const win = try window.create(std.testing.allocator, 1, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    try waddch(win, 1); // ^A
    try expectCell(win, 0, 0, '^');
    try expectCell(win, 0, 1, 'A');

    // Backspace moves the cursor back without erasing the cell.
    try waddch(win, '\x08');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.curx);
    try expectCell(win, 0, 1, 'A');

    // Carriage return homes the column and clears the wrapped flag.
    win.flags |= window.WRAPPED;
    try waddch(win, '\r');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);
    try std.testing.expect(win.flags & window.WRAPPED == 0);
}

test "tab fills to the next stop and wraps when it passes the edge" {
    const win = try window.create(std.testing.allocator, 2, 8, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    try waddch(win, 'a');
    try waddch(win, '\t');
    // The next stop (8) is past the right edge, so the row is cleared to the
    // end and the cursor wraps to the next row.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);
    try std.testing.expect(win.flags & window.WRAPPED != 0);
    try expectCell(win, 0, 0, 'a');
    for (1..8) |x| try expectCell(win, 0, x, ' ');
}

test "waddchnstr copies to the right edge without moving the cursor" {
    const win = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    win.untouch();
    try ops.wmove(win, 1, 1);

    const source = [_]chtype{ 'x', 'y', 'z' };
    try waddchnstr(win, &source, -1);
    // Clamped to maxx - x + 1 = 3 cells, no wrap into the next row.
    try expectCell(win, 1, 1, 'x');
    try expectCell(win, 1, 2, 'y');
    try expectCell(win, 1, 3, 'z');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.curx);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.line[1].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.line[1].lastchar);

    // A NUL stops the copy but the C macro still dirties the full count.
    win.untouch();
    const stopped = [_]chtype{ 'q', 0, 'r' };
    try waddchnstr(win, &stopped, 3);
    try expectCell(win, 1, 1, 'q');
    try expectCell(win, 1, 2, 'y');
    try expectCell(win, 1, 3, 'z');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.line[1].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.line[1].lastchar);
}

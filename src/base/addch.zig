//! Virtual-screen output primitives: waddch, wadd_wch, waddnstr and
//! waddchnstr. Mirrors ncurses/base/lib_addch.c (waddch_literal with the wide
//! placement rules, and waddch_nosync) and ncurses/base/lib_addstr.c.
//!
//! These are pure buffer edits: cells are written into the merged WINDOW's
//! ldat rows and the changed range is recorded through the line model
//! (CHANGED_CELL, CHANGED_RANGE, CHANGED_TO_EOL). No terminal output happens
//! here; doupdate consumes the dirty ranges later.
//!
//! The merged WINDOW carries the C attribute word and color pair
//! (Window.attrs / Window.pair); render() merges them into each new cell
//! like C's render_char. A freshly made window has A_NORMAL attributes and
//! pair 0, under which render() is an identity. Fills still use blankCell().
//!
//! wadd_wch takes a cchar_t cell and a width policy (C `_nc_wacs_width`), so a
//! wide character is stored as a base cell plus tagged continuation cells and
//! a combining mark is appended to the preceding spacing cell.

const std = @import("std");
const attr = @import("../core/attr.zig");
const cchar = @import("../core/cchar.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");
const mb = @import("../core/mb.zig");
const ops = @import("ops.zig");

pub const chtype = cell.chtype;

/// Display-width policy for one wide character (C `_nc_wacs_width`). The
/// merged cchar code takes the same function type.
pub const WidthFn = cchar.WidthFn;

/// Width policy for the narrow byte path: every character is one column.
/// Byte input has no combining marks, so nothing can be zero width.
pub fn narrowWidth(ch: cell.wchar_t) c_int {
    _ = ch;
    return 1;
}

/// TABSIZE default from ncurses.
pub const tabsize: usize = 8;

/// Failures of the add path. `OutOfBounds` is C's failed CHECK_POSITION or a
/// wide character that cannot fit on a line (ERR), and `CannotScroll` is C's
/// wrap or newline at the bottom of the window with scrollok false.
pub const AddError = error{ OutOfBounds, CannotScroll };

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

/// C render_char: merge the window's current attributes and color pair into
/// the cell. Flag bits from WINDOW_ATTRS always apply; the pair applies
/// only when the cell carries none of its own. The background character is
/// not substituted here (wbkgd/wbkgdset manage it in cabi/misc.zig).
pub fn render(win: *const window.Window, ch: cell.NCURSES_CH_T) cell.NCURSES_CH_T {
    var result = ch;
    result.attr |= win.attrs & attr.flag_mask;
    if (getPair(result) == 0) {
        const win_pair: i32 = if (win.pair != 0) win.pair else @intCast(attr.PairNumber(win.attrs));
        if (win_pair != 0) setPair(&result, win_pair);
    }
    return result;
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

/// C waddch_literal for the narrow byte path: one column per cell.
pub fn waddchLiteral(win: *window.Window, ch: cell.NCURSES_CH_T) AddError!void {
    return waddchLiteralWidth(win, ch, narrowWidth);
}

/// C waddch_literal: place a cell at the cursor. A zero-width character is
/// appended to the previous spacing cell, a multi-column character is stored
/// as a base cell plus tagged continuation cells (wrapping first when it does
/// not fit), and everything else takes one column.
pub fn waddchLiteralWidth(
    win: *window.Window,
    ch: cell.NCURSES_CH_T,
    width: WidthFn,
) AddError!void {
    if (!positionLegal(win)) return error.OutOfBounds;

    var x: usize = @intCast(win.curx);
    const y: usize = @intCast(win.cury);
    const maxx: usize = @intCast(win.maxx);

    const rendered = render(win, ch);

    changedCell(&win.line[y], win.curx);

    const len = width(rendered.chars[0]);
    if (len == 0) {
        // Non-spacing: append to the previous spacing cell and leave the
        // cursor where it is (C's testwrapping with x unchanged).
        appendNonSpacing(win, rendered);
        return;
    }

    if (len > 1) {
        const span: usize = @intCast(len);
        // A character wider than the whole line cannot be stored.
        if (span > maxx + 1) return error.OutOfBounds;

        if (x + span > maxx + 1) {
            // Fill the rest of the line and put the character on the next one.
            const count = maxx + 1 - x;
            try fillCells(win, count, width);
            try wrapToNextLine(win);
            x = @intCast(win.curx);
        }

        const row_y: usize = @intCast(win.cury);
        // Cells orphaned by the new character become blanks first.
        var i: usize = 0;
        while (i < span) : (i += 1) {
            if (cchar.isWidecBase(win.line[row_y].text[x + i])) break;
            if (cchar.isWidecExt(win.line[row_y].text[x + i])) {
                var j = i;
                while (x + j <= maxx) : (j += 1) {
                    if (!cchar.isWidecExt(win.line[row_y].text[x + j])) {
                        try fillCells(win, j, width);
                        break;
                    }
                }
                break;
            }
        }

        // Store the base and its continuation cells.
        i = 0;
        while (i < span) : (i += 1) {
            var value = rendered;
            cchar.setWidecExt(&value, @intCast(i));
            win.line[row_y].text[x] = value;
            changedCell(&win.line[row_y], @intCast(x));
            x += 1;
        }

        if (x > maxx) return wrapToNextLine(win);
        win.curx = @intCast(x);
        return;
    }

    // Single-column characters.
    win.line[y].text[x] = rendered;
    x += 1;
    if (x > maxx) return wrapToNextLine(win);
    win.curx = @intCast(x);
}

/// C waddch_literal's non-spacing branch: append the mark to the previous
/// spacing cell, stepping back over the continuation cells of a wide
/// character. At the left edge the last cell of the previous row is used.
fn appendNonSpacing(win: *window.Window, ch: cell.NCURSES_CH_T) void {
    const x: usize = @intCast(win.curx);
    const y: usize = @intCast(win.cury);
    var dst: *cell.NCURSES_CH_T = undefined;

    if (x > 0 and y >= 0) {
        var j = x - 1;
        while (j > 0 and cchar.isWidecExt(win.line[y].text[j])) j -= 1;
        dst = &win.line[y].text[j];
    } else if (win.maxx >= 0 and y >= 1) {
        dst = &win.line[y - 1].text[@intCast(win.maxx)];
    } else {
        return;
    }

    for (&dst.chars) |*slot| {
        if (slot.* == 0) {
            slot.* = ch.chars[0];
            return;
        }
    }
}

/// C fill_cells: fill `count` cells with blanks, then restore the cursor.
fn fillCells(win: *window.Window, count: usize, width: WidthFn) AddError!void {
    const save_x = win.curx;
    const save_y = win.cury;
    var left = count;
    while (left > 0) : (left -= 1) {
        waddchLiteralWidth(win, line.blankCell(), width) catch break;
    }
    win.curx = save_x;
    win.cury = save_y;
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
    return waddchNosyncWidth(win, ch, narrowWidth);
}

/// C waddch_nosync with a wide width policy. Cells whose first character is
/// printable, alternate-charset, part of a wide grapheme or not representable
/// as a byte take the literal path; the rest are carriage controls.
pub fn waddchNosyncWidth(
    win: *window.Window,
    ch: cell.NCURSES_CH_T,
    width: WidthFn,
) AddError!void {
    const wc = ch.chars[0];
    const byte_ok = wc >= 0 and wc <= 0xFF;
    const printable = byte_ok and std.ascii.isPrint(@intCast(wc)) and
        !std.ascii.isControl(@intCast(wc));

    if ((ch.attr & attr.A_ALTCHARSET) != 0 or
        printable or
        ch.chars[1] != 0 or
        !byte_ok)
    {
        return waddchLiteralWidth(win, ch, width);
    }
    if (!positionLegal(win)) return error.OutOfBounds;

    const byte: u8 = @intCast(wc);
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
    const tab: usize = if (win.tabsize == 0) tabsize else win.tabsize;
    const target = cur + (tab - (cur % tab));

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

/// C _nc_synchook: with syncok on, edits are mirrored into every ancestor
/// as changed ranges (wsyncup), so a parent refresh repaints them.
fn synchook(win: *window.Window) void {
    if (win.syncok) win.syncUp();
}

/// C waddch: convert the chtype to a cell and add it, then run the sync
/// hook like C's waddch_nosync does on exit.
pub fn waddch(win: *window.Window, ch: chtype) AddError!void {
    try waddchNosync(win, cellFromCh(ch));
    synchook(win);
}

/// C wadd_wch: add a cchar_t cell, using `width` for its display width.
/// A wide character is stored as a base cell and tagged continuation cells;
/// a zero-width character is appended to the preceding spacing cell.
pub fn waddWch(win: *window.Window, ch: cell.NCURSES_CH_T, width: WidthFn) AddError!void {
    try waddchNosyncWidth(win, ch, width);
    synchook(win);
}

/// Display width for narrow-string codepoints: the stand-in policy the
/// form driver uses (combining marks zero, East Asian wide two, else one)
/// until a real wcwidth port lands.
fn strWidth(wc: cell.wchar_t) c_int {
    const cp = std.math.cast(u21, wc) orelse return 1;
    if ((cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x200B and cp <= 0x200F) or
        (cp >= 0xFE00 and cp <= 0xFE0F) or (cp >= 0xFE20 and cp <= 0xFE2F))
        return 0;
    if ((cp >= 0x1100 and cp <= 0x115F) or (cp >= 0x2E80 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE30 and cp <= 0xFE4F) or (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or (cp >= 0x20000 and cp <= 0x3FFFD))
        return 2;
    return 1;
}

/// C waddnstr: add at most `n` bytes (all when negative), stopping at the
/// first add failure. Multibyte sequences decode to wide cells, as in C's
/// wide build; an invalid byte is stored as a single-byte cell. At the
/// lower-right corner the corner cell is written and the next byte is not,
/// matching C.
pub fn waddnstr(win: *window.Window, str: []const u8, n: i32) AddError!void {
    var left: usize = if (n < 0) std.math.maxInt(usize) else @intCast(n);
    var i: usize = 0;
    while (i < str.len and left > 0) {
        const byte = str[i];
        if (byte == 0) break;
        if (byte < 0x80) {
            left -= 1;
            var ch = line.blankCell();
            ch.chars[0] = byte; // SetChar(ch, byte, A_NORMAL)
            try waddchNosync(win, ch);
            i += 1;
            continue;
        }
        const decoded = mb.mbtowc(str[i..]) catch null;
        const cp = decoded orelse {
            // Invalid or truncated sequence: one byte cell, as C stores it.
            left -= 1;
            var ch = line.blankCell();
            ch.chars[0] = byte;
            try waddchNosync(win, ch);
            i += 1;
            continue;
        };
        if (@as(usize, cp.len) > left) break;
        left -= cp.len;
        var ch = line.blankCell();
        ch.chars[0] = @intCast(cp.value);
        try waddchNosyncWidth(win, ch, strWidth);
        i += cp.len;
    }
    synchook(win);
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

/// A cell carrying `chars` and no attributes.
fn wideCell(chars: []const cell.wchar_t) cell.NCURSES_CH_T {
    var c = std.mem.zeroes(cell.NCURSES_CH_T);
    for (chars, 0..) |wc, i| c.chars[i] = wc;
    return c;
}

/// Deterministic wcwidth stand-in: combining marks are zero, CJK is two,
/// everything else is one.
fn testWidth(ch: cell.wchar_t) c_int {
    if (ch == 0) return 0;
    if (ch >= 0x0300 and ch <= 0x036f) return 0;
    if (ch >= 0x4e00 and ch <= 0x9fff) return 2;
    return 1;
}

test "a wide character occupies two cells with a tagged continuation" {
    const win = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    win.untouch();

    try waddWch(win, wideCell(&.{0x6F22}), testWidth);

    const base = try win.getCell(0, 0);
    try std.testing.expectEqual(@as(cell.wchar_t, 0x6F22), base.chars[0]);
    try std.testing.expect(cchar.isWidecBase(base));
    const ext = try win.getCell(0, 1);
    try std.testing.expectEqual(@as(cell.wchar_t, 0x6F22), ext.chars[0]);
    try std.testing.expect(cchar.isWidecExt(ext));
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);
    // Both columns are marked changed.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.line[0].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.line[0].lastchar);
}

test "a wide character at the last column wraps instead of overflowing" {
    const win = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try ops.wmove(win, 0, 3);
    try waddWch(win, wideCell(&.{0x6F22}), testWidth);

    // The last cell of the row is filled with a blank first, then the glyph
    // starts at column 0 of the next row.
    try expectCell(win, 0, 3, ' ');
    const base = try win.getCell(1, 0);
    try std.testing.expectEqual(@as(cell.wchar_t, 0x6F22), base.chars[0]);
    try std.testing.expect(cchar.isWidecBase(base));
    try std.testing.expect(cchar.isWidecExt(try win.getCell(1, 1)));
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.curx);
}

test "a wide character at the last row reports the scroll error" {
    const win = try window.create(std.testing.allocator, 1, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try ops.wmove(win, 0, 3);
    try std.testing.expectError(error.CannotScroll, waddWch(win, wideCell(&.{0x6F22}), testWidth));

    // The remainder of the row was filled before the wrap failed.
    try expectCell(win, 0, 3, ' ');
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);
}

test "a character wider than the line is rejected" {
    const win = try window.create(std.testing.allocator, 1, 1, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try std.testing.expectError(error.OutOfBounds, waddWch(win, wideCell(&.{0x6F22}), testWidth));
}

test "combining marks append to the previous spacing cell" {
    const win = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try waddWch(win, wideCell(&.{'e'}), testWidth);
    try waddWch(win, wideCell(&.{0x0301}), testWidth);
    var c = try win.getCell(0, 0);
    try std.testing.expectEqual(@as(cell.wchar_t, 'e'), c.chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, 0x0301), c.chars[1]);
    try std.testing.expectEqual(@as(cell.wchar_t, 0), c.chars[2]);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.curx);

    // A wide base owns a continuation cell; the mark steps back over it.
    try waddWch(win, wideCell(&.{0x6F22}), testWidth);
    try waddWch(win, wideCell(&.{0x0302}), testWidth);
    c = try win.getCell(0, 1);
    try std.testing.expectEqual(@as(cell.wchar_t, 0x6F22), c.chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, 0x0302), c.chars[1]);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), win.curx);
}

test "a combining mark at the left edge lands on the previous row" {
    const win = try window.create(std.testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try ops.wmove(win, 0, 3);
    try waddWch(win, wideCell(&.{'x'}), testWidth);
    // The single column at the right edge wrapped to the next row.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);

    try waddWch(win, wideCell(&.{0x0303}), testWidth);
    const c = try win.getCell(0, 3);
    try std.testing.expectEqual(@as(cell.wchar_t, 'x'), c.chars[0]);
    try std.testing.expectEqual(@as(cell.wchar_t, 0x0303), c.chars[1]);
    // The cursor did not move for the zero-width mark.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);
}

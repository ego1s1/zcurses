//! Clear paths for screen updates (`ClrUpdate`, `ClearScreen`, `ClrBottom`).
//!
//! Ports `ClrUpdate`, `ClearScreen`, `ClrBottom` and `ClrToEOS` from ncurses
//! 6.4 `ncurses/tty/tty_update.c` (lines 1131-1304 and 1640-1714). The
//! preference order is the C one: `clear_screen`, else `clr_eos`, else
//! per-line `clr_eol`, else blanks written cell by cell. `ClrBottom` shrinks
//! the repaint when the bottom of the screen is blank in both windows, using
//! `clr_eos` when that is cheaper.
//!
//! Output goes through the merged `putchar.Emitter`, so the caller injects
//! the writer, cursor state and capabilities. Clear capabilities arrive in
//! `Caps`; the redraw after a clear is delegated to the merged
//! `transform.zig`. `ClrToEOL` is not ported here: the transform and scroll
//! paths keep their local clear-to-end-of-line helpers.
//!
//! Not ported: the back-color-erase `ClrBlank` (the merged WINDOW has no
//! background yet), color-pair output before a clear, and the hash copy that
//! follows `ClrBottom` in C.

const std = @import("std");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");
const mvcur = @import("mvcur.zig");
const putchar = @import("putchar.zig");
const transform = @import("transform.zig");

pub const Error = putchar.Error;

/// Capabilities used by the clear paths.
///
/// Field names are terminfo short names. The caller resolves them from a
/// `Termtype` during integration; tests inject literals.
pub const Caps = struct {
    /// clear_screen.
    clear_screen: ?[]const u8 = null,
    /// clr_eos.
    clr_eos: ?[]const u8 = null,
    /// clr_eol.
    clr_eol: ?[]const u8 = null,
    /// Line-update capabilities used when `clrUpdate` repaints.
    transform: transform.Caps = .{},
};

/// C `ClrUpdate`: clear the physical screen, then repaint every line from
/// newscr and mirror it into curscr.
pub fn clrUpdate(
    em: *putchar.Emitter,
    caps: Caps,
    curscr: *window.Window,
    newscr: *window.Window,
) Error!void {
    // C ClrBlank(StdScreen): the background of a cleared screen. The merged
    // WINDOW has no background yet, so this is a plain blank.
    const blank = line.blankCell();
    var nonempty = visibleLines(em, newscr);

    try clearScreen(em, caps, curscr, blank);
    nonempty = try clrBottom(em, caps, curscr, newscr, nonempty);

    for (0..nonempty) |i| {
        try transform.transformLine(
            em,
            caps.transform,
            i,
            curscr.line[i].text,
            newscr.line[i].text,
        );
        // Emitted cells now equal newscr; mirror the row into curscr.
        @memcpy(curscr.line[i].text, newscr.line[i].text);
    }
}

/// C `ClearScreen`: clear the terminal and curscr, homing the cursor.
pub fn clearScreen(
    em: *putchar.Emitter,
    caps: Caps,
    curscr: *window.Window,
    blank: cell.NCURSES_CH_T,
) Error!void {
    const fast = caps.clear_screen != null or caps.clr_eos != null or caps.clr_eol != null;

    if (fast) {
        if (caps.clear_screen) |cap| {
            try em.updateAttrs(blank);
            try em.putCap(cap, 1);
            em.cursor = mvcur.CursorState.at(0, 0);
        } else if (caps.clr_eos) |cap| {
            em.cursor.invalidate();
            try em.goTo(0, 0);
            try em.updateAttrs(blank);
            try em.putCap(cap, em.rows);
        } else if (caps.clr_eol) |cap| {
            em.cursor.invalidate();
            try em.updateAttrs(blank);
            var i: i32 = 0;
            while (i < em.rows) : (i += 1) {
                try em.goTo(i, 0);
                try em.putCap(cap, 1);
            }
            try em.goTo(0, 0);
        }
    } else {
        try em.updateAttrs(blank);
        var i: i32 = 0;
        while (i < em.rows) : (i += 1) {
            try em.goTo(i, 0);
            var j: i32 = 0;
            while (j < em.cols) : (j += 1) try em.putChar(blank);
        }
        try em.goTo(0, 0);
    }

    for (curscr.line) |*row| {
        for (row.text) |*slot| slot.* = blank;
    }
}

/// C `ClrBottom`: shrink the update when the bottom of the screen is blank in
/// both windows, clearing to end of screen when that is cheaper. Returns the
/// number of lines that still need transforming.
pub fn clrBottom(
    em: *putchar.Emitter,
    caps: Caps,
    curscr: *window.Window,
    newscr: *window.Window,
    total_in: usize,
) Error!usize {
    const total = @min(total_in, visibleLines(em, newscr));
    if (total == 0) return 0;

    const last = @min(columns(em), @as(usize, @intCast(newscr.maxx)) + 1);
    if (last == 0) return total;

    var top = total;
    const blank = newscr.line[total - 1].text[last - 1];
    if (caps.clr_eos != null and putchar.canClearWith(blank)) {
        var row = total;
        while (row > 0) {
            row -= 1;
            var ok = true;
            var col: usize = 0;
            while (ok and col < last) : (col += 1) {
                ok = putchar.charEqual(newscr.line[row].text[col], blank);
            }
            if (!ok) break;
            col = 0;
            while (ok and col < last) : (col += 1) {
                ok = putchar.charEqual(curscr.line[row].text[col], blank);
            }
            if (!ok) top = row;
        }
        if (top < total) {
            try em.goTo(@intCast(top), 0);
            try clearToEos(em, caps, curscr, blank);
        }
    }
    return top;
}

/// C `ClrToEOS`: clear from the cursor to the end of the screen and blank the
/// matching curscr cells.
pub fn clearToEos(
    em: *putchar.Emitter,
    caps: Caps,
    curscr: *window.Window,
    blank: cell.NCURSES_CH_T,
) Error!void {
    const row = if (em.cursor.row >= 0) em.cursor.row else 0;
    const col = if (em.cursor.col >= 0) em.cursor.col else 0;

    try em.updateAttrs(blank);
    if (caps.clr_eos) |cap| try em.putCap(cap, em.rows - row);

    const height: i32 = @intCast(curscr.height());
    if (row >= height) return;
    const width: i32 = @intCast(curscr.width());
    var j = col;
    while (j < width) : (j += 1) {
        curscr.line[@intCast(row)].text[@intCast(j)] = blank;
    }
    var y: usize = @intCast(row + 1);
    while (y < curscr.height()) : (y += 1) {
        for (curscr.line[y].text) |*slot| slot.* = blank;
    }
}

/// C `min(screen_lines, win->_maxy + 1)`.
fn visibleLines(em: *const putchar.Emitter, win: *const window.Window) usize {
    const rows: usize = @intCast(em.rows);
    return @min(rows, @as(usize, @intCast(win.maxy)) + 1);
}

/// C `screen_columns`.
fn columns(em: *const putchar.Emitter) usize {
    return @intCast(em.cols);
}

const testing = std.testing;

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

fn testEmitter(writer: *std.Io.Writer, rows: i32, cols: i32) putchar.Emitter {
    return .{
        .writer = writer,
        .rows = rows,
        .cols = cols,
        .move_caps = .{ .cup = "\x1b[%i%p1%d;%p2%dH" },
        .move_costs = .{ .cup = 8 },
    };
}

fn expectBlank(win: *window.Window) !void {
    for (win.line) |row| {
        for (row.text) |slot| try testing.expectEqual(line.blankCell(), slot);
    }
}

test "clear_screen is preferred over clr_eos and clr_eol" {
    const curscr = try window.create(testing.allocator, 2, 5, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    try curscr.setCell(0, 0, charCell('X'));
    try curscr.setCell(1, 4, charCell('Y'));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 5);
    // Start away from home: clear_screen itself homes the cursor.
    em.cursor = mvcur.CursorState.at(1, 3);

    try clearScreen(&em, .{
        .clear_screen = "<CLEAR>",
        .clr_eos = "<EOS>",
        .clr_eol = "<EL>",
    }, curscr, line.blankCell());

    try testing.expectEqualStrings("<CLEAR>", writer.buffered());
    try testing.expectEqual(@as(i32, 0), em.cursor.row);
    try testing.expectEqual(@as(i32, 0), em.cursor.col);
    try expectBlank(curscr);
}

test "clr_eos is the fallback and takes the line count" {
    const curscr = try window.create(testing.allocator, 2, 5, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    try curscr.setCell(0, 1, charCell('X'));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 5);
    em.cursor = mvcur.CursorState.at(1, 3);

    try clearScreen(&em, .{ .clr_eos = "<EOS>", .clr_eol = "<EL>" }, curscr, line.blankCell());

    // The cursor is invalidated, homed through cup, then clr_eos runs.
    try testing.expectEqualStrings("\x1b[1;1H<EOS>", writer.buffered());
    try testing.expectEqual(@as(i32, 0), em.cursor.row);
    try testing.expectEqual(@as(i32, 0), em.cursor.col);
    try expectBlank(curscr);
}

test "clr_eol clears line by line when neither screen cap exists" {
    const curscr = try window.create(testing.allocator, 2, 5, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    try curscr.setCell(1, 2, charCell('X'));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 5);
    em.cursor = mvcur.CursorState.at(1, 3);

    try clearScreen(&em, .{ .clr_eol = "<EL>" }, curscr, line.blankCell());

    try testing.expectEqualStrings(
        "\x1b[1;1H<EL>\x1b[2;1H<EL>\x1b[1;1H",
        writer.buffered(),
    );
    try expectBlank(curscr);
}

test "blank cells are written when no clear capability exists" {
    const curscr = try window.create(testing.allocator, 2, 3, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    try curscr.setCell(0, 0, charCell('X'));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 3);
    em.cursor = mvcur.CursorState.at(1, 2);

    try clearScreen(&em, .{}, curscr, line.blankCell());

    // Home, five blanks (the third wraps), home again. The bottom-right
    // corner cell is not emitted: with automargin on and no insert or
    // am-suppression caps, C PutCharLR writes nothing there.
    try testing.expectEqualStrings("\x1b[1;1H     \x1b[1;1H", writer.buffered());
    try expectBlank(curscr);
}

test "ClrBottom clears a blank bottom region with clr_eos" {
    const curscr = try window.create(testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    try newscr.setCell(0, 0, charCell('A'));
    try newscr.setCell(0, 1, charCell('B'));
    try curscr.setCell(0, 3, charCell('K'));
    for (1..3) |y| try curscr.setCell(y, 0, charCell('X'));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 3, 4);
    em.cursor = mvcur.CursorState.at(0, 0);

    const top = try clrBottom(&em, .{ .clr_eos = "<EOS>" }, curscr, newscr, 3);

    // Both bottom rows are blank in newscr but dirty in curscr, so the clear
    // starts at row 1 and reports two affected lines.
    try testing.expectEqual(@as(usize, 1), top);
    try testing.expectEqualStrings("\x1b[2;1H<EOS>", writer.buffered());
    try testing.expectEqual(charCell('K'), try curscr.getCell(0, 3));
    for (1..3) |y| {
        for (0..4) |x| try testing.expectEqual(line.blankCell(), try curscr.getCell(y, x));
    }
}

test "ClrBottom does nothing without clr_eos" {
    const curscr = try window.create(testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 2, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    var buffer: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);

    const top = try clrBottom(&em, .{ .clr_eol = "<EL>" }, curscr, newscr, 2);

    try testing.expectEqual(@as(usize, 2), top);
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);
}

test "ClrUpdate clears then repaints every line from newscr" {
    const curscr = try window.create(testing.allocator, 1, 3, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 1, 3, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    try curscr.setCell(0, 0, charCell('X'));
    try newscr.setCell(0, 0, charCell('A'));
    try newscr.setCell(0, 1, charCell('B'));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 1, 3);
    em.cursor = mvcur.CursorState.at(0, 0);

    try clrUpdate(&em, .{ .clear_screen = "<CLEAR>" }, curscr, newscr);

    try testing.expectEqualStrings("<CLEAR>AB", writer.buffered());
    for (curscr.line[0].text, newscr.line[0].text) |c, n| {
        try testing.expectEqual(n, c);
    }
}

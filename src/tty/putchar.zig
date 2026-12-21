//! Character output for screen updates (`PutChar`, `PutRange`).
//!
//! Ports the overwrite path of `PutAttrChar`, `PutChar`, `EmitRange` and
//! `PutRange` from ncurses 6.4 `ncurses/tty/tty_update.c`. Output goes to a
//! caller-supplied `std.Io.Writer`; cursor motion uses the merged `mvcur`, and
//! attribute transitions use the merged `vidattr`.
//!
//! This slice carries no erase/insert/delete/repeat optimizations (`ech`,
//! `rep`, `ich`, `dch`): `emitRange` writes every cell through `putChar`. The
//! wide-character output path (combining characters, display width, ACS
//! translation) is PR-035, so a cell is written as the UTF-8 encoding of its
//! first wide character, or a space when that does not encode.

const std = @import("std");
const attr = @import("../core/attr.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const mb = @import("../core/mb.zig");
const tputs = @import("../tinfo/tputs.zig");
const mvcur = @import("mvcur.zig");
const vidattr = @import("vidattr.zig");

pub const Error = std.Io.Writer.Error || mvcur.MoveError || vidattr.Error;

/// C `CharEq`: same attribute word, same color pair and the same wide
/// characters.
pub fn charEqual(a: cell.NCURSES_CH_T, b: cell.NCURSES_CH_T) bool {
    if (a.attr != b.attr or a.ext_color != b.ext_color) return false;
    for (a.chars, b.chars) |ca, cb| {
        if (ca != cb) return false;
    }
    return true;
}

/// C `SameAttrOf`: same attribute word and color pair, ignoring characters.
pub fn sameAttr(a: cell.NCURSES_CH_T, b: cell.NCURSES_CH_T) bool {
    return a.attr == b.attr and a.ext_color == b.ext_color;
}

/// C `ISBLANK`: a space with no following wide characters.
pub fn isBlank(ch: cell.NCURSES_CH_T) bool {
    return ch.chars[0] == ' ' and ch.chars[1] == 0;
}

/// Attributes that make a blank look different from a cleared blank
/// (curses.priv.h `NONBLANK_ATTR`).
const nonblank_attr: attr.attr_t = attr.A_BOLD | attr.A_DIM | attr.A_BLINK | attr.A_ITALIC;

/// C `can_clear_with`: a blank cell that a clear-to-margin can reproduce.
/// The back-color-erase and color-pair refinements belong to the color slice,
/// so a blank carrying any extended color is not clearable here.
pub fn canClearWith(ch: cell.NCURSES_CH_T) bool {
    return isBlank(ch) and
        (ch.attr & ~(nonblank_attr | attr.A_COLOR)) == attr.A_NORMAL and
        ch.ext_color == 0;
}

/// One screen update's output state: the caller's writer, the physical cursor
/// as far as it can be tracked, and the capabilities used to move and paint.
pub const Emitter = struct {
    writer: *std.Io.Writer,
    rows: i32,
    cols: i32,
    /// Physical cursor position, unknown until output accounts for it.
    cursor: mvcur.CursorState = .unknown(),
    move_caps: mvcur.CapsView = .{},
    move_costs: mvcur.CostTable = .{},
    attr_caps: vidattr.VidCaps = .{},
    attr_options: vidattr.Options = .{},
    attr_state: vidattr.State = .{},
    attr_hooks: vidattr.Hooks = .{},
    /// Options for capability strings written through `tputs`.
    cap_options: tputs.Options = .{},
    /// The terminal wraps at the right margin (auto_right_margin).
    auto_right_margin: bool = true,

    /// C `GoTo`: put the physical cursor at (`row`, `col`).
    pub fn goTo(self: *Emitter, row: i32, col: i32) Error!void {
        _ = try mvcur.move(
            self.writer,
            &self.cursor,
            self.move_caps,
            self.move_costs,
            self.rows,
            self.cols,
            row,
            col,
        );
    }

    /// Write a terminal capability string through `tputs`.
    pub fn putCap(self: *Emitter, cap: []const u8, affcnt: i32) Error!void {
        var options = self.cap_options;
        options.affcnt = affcnt;
        try tputs.tputs(self.writer, cap, options);
    }

    /// C `UpdateAttrs`: switch the terminal to the cell's attributes.
    pub fn updateAttrs(self: *Emitter, ch: cell.NCURSES_CH_T) Error!void {
        try vidattr.vidputs(
            self.writer,
            self.attr_caps,
            self.attr_options,
            &self.attr_state,
            ch.attr,
            self.attr_hooks,
        );
    }

    /// C `PutChar`: emit one cell and account for the cursor advance.
    pub fn putChar(self: *Emitter, ch: cell.NCURSES_CH_T) Error!void {
        try self.updateAttrs(ch);
        var buffer: [mb.max_bytes]u8 = undefined;
        try self.writer.writeAll(charBytes(ch, &buffer));
        self.advance();
    }

    /// C `EmitRange` without the `ech`/`rep` optimization: every cell in the
    /// span is written with `putChar`.
    pub fn emitRange(self: *Emitter, text: []const cell.NCURSES_CH_T) Error!void {
        for (text) |ch| try self.putChar(ch);
    }

    /// C `PutRange`: emit `new[first..last]` over `old`, skipping runs of
    /// identical cells longer than the inline cost by moving the cursor over
    /// them. Returns true when the cursor ends inside the span (C rc 1).
    pub fn putRange(
        self: *Emitter,
        old: []const cell.NCURSES_CH_T,
        new: []const cell.NCURSES_CH_T,
        row: usize,
        first_in: usize,
        last: usize,
    ) Error!bool {
        var first = first_in;
        if (last < first) return false;
        const skip_cost = self.inlineCost();
        if (old.ptr != new.ptr and last - first + 1 > skip_cost) {
            var j = first;
            var same: usize = 0;
            while (j <= last) : (j += 1) {
                if (charEqual(old[j], new[j])) {
                    same += 1;
                } else {
                    if (same > skip_cost) {
                        try self.emitRange(new[first .. j - same]);
                        first = j;
                        try self.goTo(@intCast(row), @intCast(first));
                    }
                    same = 0;
                }
            }
            try self.emitRange(new[first .. j - same]);
            return same != 0;
        }
        try self.emitRange(new[first .. last + 1]);
        return false;
    }

    /// C `_inline_cost`: a run of identical cells is skipped when it is longer
    /// than the cheapest cursor move over it.
    pub fn inlineCost(self: *const Emitter) u32 {
        return @min(self.move_costs.cup, @min(self.move_costs.hpa, self.move_costs.cuf));
    }

    /// Account for one emitted cell: advance, wrapping like `wrap_cursor`
    /// when the terminal has an automatic right margin.
    fn advance(self: *Emitter) void {
        if (!self.cursor.isKnown()) return;
        self.cursor.col += 1;
        if (self.cursor.col < self.cols) return;
        if (!self.auto_right_margin) {
            self.cursor.col = self.cols - 1;
            return;
        }
        self.cursor.col = 0;
        if (self.cursor.row + 1 < self.rows) {
            self.cursor.row += 1;
        } else {
            // At the lower-right corner the terminal may stay at the margin
            // (xenl) or scroll. Report the corner; the am/xenl workarounds
            // arrive with the terminal-glitch slice.
            self.cursor.col = self.cols - 1;
        }
    }
};

/// Bytes for one cell's first wide character. This slice takes the narrow
/// path: the first character only, UTF-8 encoded, with a space for a NUL or
/// an unencodable value.
fn charBytes(ch: cell.NCURSES_CH_T, buffer: []u8) []const u8 {
    const wc = ch.chars[0];
    if (wc == 0) return " ";
    const len = mb.wctomb(buffer, wc) catch return " ";
    return buffer[0..len];
}

const testing = std.testing;

fn testEmitter(writer: *std.Io.Writer, rows: i32, cols: i32) Emitter {
    return .{
        .writer = writer,
        .rows = rows,
        .cols = cols,
        .move_caps = .{ .cup = "\x1b[%i%p1%d;%p2%dH" },
        .move_costs = .{ .cup = 8 },
    };
}

test "charEqual compares attributes, characters and extended color" {
    const a = line.blankCell();
    try testing.expect(charEqual(a, a));

    var b = a;
    b.chars[1] = 'x';
    try testing.expect(!charEqual(a, b));

    b = a;
    b.attr = attr.A_BOLD;
    try testing.expect(!charEqual(a, b));

    b = a;
    b.ext_color = 3;
    try testing.expect(!charEqual(a, b));
}

test "canClearWith accepts blanks whose attributes do not show" {
    try testing.expect(canClearWith(line.blankCell()));

    // Bold, dim, blink and italics do not change how a blank looks.
    var ch = line.blankCell();
    ch.attr = attr.A_BOLD;
    try testing.expect(canClearWith(ch));

    // Underline and other visible attributes do.
    ch = line.blankCell();
    ch.attr = attr.A_UNDERLINE;
    try testing.expect(!canClearWith(ch));

    // Extended color is not reproduced by a plain clear in this slice.
    ch = line.blankCell();
    ch.ext_color = 1;
    try testing.expect(!canClearWith(ch));

    ch = line.blankCell();
    ch.chars[0] = 'x';
    try testing.expect(!canClearWith(ch));
}

test "putChar writes the cell and advances the tracked cursor" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.cursor = mvcur.CursorState.at(0, 0);

    var ch = line.blankCell();
    ch.chars[0] = 'A';
    try em.putChar(ch);

    try testing.expectEqualStrings("A", writer.buffered());
    try testing.expectEqual(@as(i32, 0), em.cursor.row);
    try testing.expectEqual(@as(i32, 1), em.cursor.col);
}

test "putChar switches attributes through vidattr" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.cursor = mvcur.CursorState.at(0, 0);
    em.attr_caps = .{ .enter_bold_mode = "<B>", .exit_attribute_mode = "<N>" };

    var bold = line.blankCell();
    bold.chars[0] = 'A';
    bold.attr = attr.A_BOLD;
    try em.putChar(bold);
    try em.putChar(line.blankCell());

    try testing.expectEqualStrings("<B>A<N> ", writer.buffered());
}

test "putRange skips identical runs longer than the inline cost" {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 8);
    // Cheap column addressing makes a four-cell identical run worth skipping.
    em.move_caps.hpa = "\x1b[%i%p1%dG";
    em.move_costs.hpa = 1;
    em.cursor = mvcur.CursorState.at(0, 0);

    var old: [8]cell.NCURSES_CH_T = @splat(line.blankCell());
    var new: [8]cell.NCURSES_CH_T = @splat(line.blankCell());
    old[2].chars[0] = 'X';
    new[2].chars[0] = 'Y';
    old[7].chars[0] = 'O';
    new[7].chars[0] = 'N';

    const rc = try em.putRange(&old, &new, 0, 0, 7);

    try testing.expect(!rc);
    try testing.expectEqualStrings("\x1b[3GY\x1b[8GN", writer.buffered());
}

test "putRange over one buffer emits every cell" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.move_costs.hpa = 1;
    em.cursor = mvcur.CursorState.at(0, 0);

    const cells: [4]cell.NCURSES_CH_T = @splat(line.blankCell());
    const rc = try em.putRange(&cells, &cells, 0, 0, 3);

    try testing.expect(!rc);
    try testing.expectEqualStrings("    ", writer.buffered());
}

test "a wrap advances the tracked row unless it is the bottom line" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 3, 2);
    em.cursor = mvcur.CursorState.at(0, 1);

    try em.putChar(line.blankCell());
    try testing.expectEqual(@as(i32, 1), em.cursor.row);
    try testing.expectEqual(@as(i32, 0), em.cursor.col);

    em.cursor = mvcur.CursorState.at(2, 1);
    try em.putChar(line.blankCell());
    // The corner keeps reporting the corner.
    try testing.expectEqual(@as(i32, 2), em.cursor.row);
    try testing.expectEqual(@as(i32, 1), em.cursor.col);
}

//! Character output for screen updates (`PutChar`, `PutRange`).
//!
//! Ports the overwrite path of `PutAttrChar`, `PutChar`, `EmitRange` and
//! `PutRange` from ncurses 6.4 `ncurses/tty/tty_update.c`. Output goes to a
//! caller-supplied `std.Io.Writer`; cursor motion uses the merged `mvcur`, and
//! attribute transitions use the merged `vidattr`.
//!
//! `emitRange` can shorten long runs with `erase_chars` (`ech`) and
//! `repeat_char` (`rep`) when the injected costs say the run is cheaper than
//! writing it cell by cell. Insert/delete character output lives in
//! `insdel_char.zig`. The wide-character output path (combining characters,
//! display width, ACS translation) is PR-035, so a cell is written as the
//! UTF-8 encoding of its first wide character, or a space when that does not
//! encode.

const std = @import("std");
const attr = @import("../core/attr.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const mb = @import("../core/mb.zig");
const tparm = @import("../tinfo/tparm.zig");
const tputs = @import("../tinfo/tputs.zig");
const cost = @import("cost.zig");
const mvcur = @import("mvcur.zig");
const vidattr = @import("vidattr.zig");

pub const Error = std.Io.Writer.Error || mvcur.MoveError || vidattr.Error || tparm.FormatError;

/// Largest expanded capability `putCapParams` writes.
const max_cap_expansion = 512;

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

/// Erase/repeat output capabilities and their normalized costs.
pub const RangeCaps = struct {
    /// erase_chars (ech).
    erase_chars: ?[]const u8 = null,
    /// repeat_char (rep).
    repeat_char: ?[]const u8 = null,
    /// Normalized cost of erase_chars (C `_ech_cost`).
    ech_cost: u32 = cost.infinite,
    /// Normalized cost of repeat_char (C `_rep_cost`).
    rep_cost: u32 = cost.infinite,
};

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
    /// Erase/repeat capabilities and costs for `emitRange`.
    range_caps: RangeCaps = .{},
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

    /// C `tputs(TIPARM_n(cap, ...))`: expand a parameterized capability with
    /// `tparm`, then write it through `tputs` so padding is interpreted.
    pub fn putCapParams(self: *Emitter, cap: []const u8, params: []const i32) Error!void {
        std.debug.assert(params.len <= tparm.max_params);

        var values: [tparm.max_params]tparm.Value = @splat(.{ .number = 0 });
        for (params, 0..) |param, i| values[i] = .{ .number = param };
        var buffer: [max_cap_expansion]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try tparm.expand(&writer, cap, values[0..params.len]);
        try self.putCap(writer.buffered(), 1);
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

    /// C `EmitRange`: write `text`, but shorten long runs with `erase_chars`
    /// for clearable blanks and `repeat_char` for repeatable characters when
    /// the injected costs say the run is cheaper than writing every cell.
    ///
    /// Returns true when the cursor is left inside the span (C rc 1), which
    /// happens when an erase ends the interval: `ech` does not move the
    /// cursor, and there is no following cell to move it for.
    pub fn emitRange(self: *Emitter, text: []const cell.NCURSES_CH_T) Error!bool {
        const caps = self.range_caps;
        if (caps.erase_chars == null and caps.repeat_char == null) {
            for (text) |ch| try self.putChar(ch);
            return false;
        }

        var rest = text;
        while (rest.len > 0) {
            // Cells that do not start a run go out one by one.
            while (rest.len > 1 and !charEqual(rest[0], rest[1])) {
                try self.putChar(rest[0]);
                rest = rest[1..];
            }
            const head = rest[0];
            if (rest.len == 1) {
                try self.putChar(head);
                return false;
            }

            var run: usize = 2;
            while (run < rest.len and charEqual(rest[run], head)) run += 1;

            if (caps.erase_chars != null and
                run > caps.ech_cost +| self.move_costs.cup and
                canClearWith(head))
            {
                // _cup_ch_cost is an upper bound on moving past the erased
                // area, as the C comment notes.
                try self.updateAttrs(head);
                try self.putCapParams(caps.erase_chars.?, &.{@intCast(run)});
                if (run < rest.len) {
                    try self.goTo(self.cursor.row, self.cursor.col + @as(i32, @intCast(run)));
                } else {
                    return true;
                }
            } else if (caps.repeat_char != null and
                run > caps.rep_cost and
                repeatable(head))
            {
                // A repeat that would reach the right margin is split so the
                // last cell goes through the normal wrap handling.
                const wrap_possible = self.cursor.isKnown() and
                    self.cursor.col + @as(i32, @intCast(run)) >= self.cols;
                const rep_count = if (wrap_possible) run - 1 else run;
                try self.updateAttrs(head);
                try self.putCapParams(caps.repeat_char.?, &.{
                    @intCast(head.chars[0]),
                    @intCast(rep_count),
                });
                for (0..rep_count) |_| self.advance();
                if (wrap_possible) try self.putChar(head);
            } else {
                for (rest[0..run]) |ch| try self.putChar(ch);
            }
            rest = rest[run..];
        }
        return false;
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
                        _ = try self.emitRange(new[first .. j - same]);
                        first = j;
                        try self.goTo(@intCast(row), @intCast(first));
                    }
                    same = 0;
                }
            }
            const rc = try self.emitRange(new[first .. j - same]);
            return if (same == 0) rc else true;
        }
        return self.emitRange(new[first .. last + 1]);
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

/// repeat_char repeats one printable ASCII character. Wide and non-ASCII
/// cells wait for the wide output path (PR-035).
fn repeatable(ch: cell.NCURSES_CH_T) bool {
    return ch.chars[0] >= ' ' and ch.chars[0] < 0x7f and ch.chars[1] == 0;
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

test "emitRange erases a long blank run with ech" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 8);
    em.cursor = mvcur.CursorState.at(0, 0);
    em.move_costs.cup = 1;
    em.range_caps = .{ .erase_chars = "<ECH>", .ech_cost = 1 };

    const blanks: [8]cell.NCURSES_CH_T = @splat(line.blankCell());
    const rc = try em.emitRange(&blanks);

    // The run (8) beats ech cost plus cup cost (1 + 1); ech does not move
    // the cursor, so the interval ends with it.
    try testing.expect(rc);
    try testing.expectEqualStrings("<ECH>", writer.buffered());
    try testing.expectEqual(@as(i32, 0), em.cursor.col);
}

test "emitRange repeats a long run with rep" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 8);
    em.cursor = mvcur.CursorState.at(0, 0);
    em.range_caps = .{ .repeat_char = "<REP>", .rep_cost = 1 };

    var run: [6]cell.NCURSES_CH_T = @splat(line.blankCell());
    for (&run) |*ch| ch.chars[0] = 'x';
    const rc = try em.emitRange(&run);

    try testing.expect(!rc);
    try testing.expectEqualStrings("<REP>", writer.buffered());
    try testing.expectEqual(@as(i32, 6), em.cursor.col);
}

test "emitRange splits rep at the right margin" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 8);
    em.cursor = mvcur.CursorState.at(0, 0);
    em.range_caps = .{ .repeat_char = "<REP>", .rep_cost = 1 };

    var run: [8]cell.NCURSES_CH_T = @splat(line.blankCell());
    for (&run) |*ch| ch.chars[0] = 'x';
    _ = try em.emitRange(&run);

    // The repeat stops one short of the margin, then the last cell wraps.
    try testing.expectEqualStrings("<REP>x", writer.buffered());
    try testing.expectEqual(@as(i32, 1), em.cursor.row);
    try testing.expectEqual(@as(i32, 0), em.cursor.col);
}

test "emitRange writes a run that does not beat the rep cost" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 8);
    em.cursor = mvcur.CursorState.at(0, 0);
    em.range_caps = .{ .repeat_char = "<REP>", .rep_cost = 6 };

    var run: [6]cell.NCURSES_CH_T = @splat(line.blankCell());
    for (&run) |*ch| ch.chars[0] = 'x';
    _ = try em.emitRange(&run);

    try testing.expectEqualStrings("xxxxxx", writer.buffered());
}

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
//! `insdel_char.zig`.
//!
//! A cell is written as the UTF-8 encoding of its whole wide-character
//! string, so a base character keeps its combining marks together.
//! Continuation cells of a wide character are skipped: the base cell's
//! display width (`Emitter.width`, C `_nc_wacs_width`) already counted them.
//! Alternate-character-set cells are translated through `Emitter.acs_map`
//! before output, and the `A_ALTCHARSET` attribute is kept only when the
//! terminal stays in ACS mode. The last cell on the screen goes through the
//! `PutCharLR` automargin workaround.

const std = @import("std");
const attr = @import("../core/attr.zig");
const cchar = @import("../core/cchar.zig");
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

/// Insert capabilities the lower-right corner workaround can use (the
/// `PutCharLR` fallback in tty_update.c).
pub const CornerInsert = struct {
    /// parm_ich: insert `n` cells at the cursor.
    parm_ich: ?[]const u8 = null,
    /// enter_insert_mode (smir).
    enter_insert_mode: ?[]const u8 = null,
    /// exit_insert_mode (rmir).
    exit_insert_mode: ?[]const u8 = null,
    /// insert_character (ich1).
    insert_character: ?[]const u8 = null,
};

/// Width policy for one wide character (C `_nc_wacs_width`, `wcwidth` on
/// POSIX). The merged cchar code takes the same function type.
pub const WidthFn = cchar.WidthFn;

/// Width policy for the narrow byte path: every character is one column.
/// Byte input has no combining marks, so nothing can be zero width.
pub fn narrowWidth(ch: cell.wchar_t) c_int {
    _ = ch;
    return 1;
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
    /// Erase/repeat capabilities and costs for `emitRange`.
    range_caps: RangeCaps = .{},
    /// The terminal wraps at the right margin (auto_right_margin).
    auto_right_margin: bool = true,
    /// Display width of a wide character (C `_nc_wacs_width`). The default
    /// keeps the narrow one-column behavior.
    width: WidthFn = narrowWidth,
    /// C `acs_map`: alternate-character-set translations indexed by a cell's
    /// character. Null stands for C's `_acs_map == 0` (no map configured).
    acs_map: ?[]const cell.chtype = null,
    /// Raw `acsc` pairs (code, glyph) used when no acs_map is configured.
    /// Single-byte glyphs only; anything else leaves the character as-is.
    acs_string: ?[]const u8 = null,
    /// enter_am_mode: restore automargin after a corner cell.
    enter_am_mode: ?[]const u8 = null,
    /// exit_am_mode: suppress automargin around a corner cell.
    exit_am_mode: ?[]const u8 = null,
    /// Insert capabilities for the corner fallback.
    corner_insert: CornerInsert = .{},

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
    /// Extended-colour cells carry their pair in ext_color, which the
    /// eight-bit field of attr cannot hold.
    pub fn updateAttrs(self: *Emitter, ch: cell.NCURSES_CH_T) Error!void {
        const override: ?i32 = if (ch.ext_color != 0) ch.ext_color else null;
        try vidattr.vidputsPair(
            self.writer,
            self.attr_caps,
            self.attr_options,
            &self.attr_state,
            ch.attr,
            override,
            self.attr_hooks,
        );
    }

    /// C `PutAttrChar`: write one cell and count its display columns.
    /// Continuation cells of a wide character write nothing, because the
    /// base cell already counted their columns.
    pub fn putAttrChar(self: *Emitter, ch: cell.NCURSES_CH_T) Error!void {
        if (cchar.isWidecExt(ch)) return;

        var my_ch = ch;
        var attrs = ch.attr;
        var chlen: i32 = @intCast(self.width(ch.chars[0]));
        if (chlen <= 0) {
            // C keeps printable and ACS-mapped characters and forces the rest
            // to a blank. Only the column count matters here, so the
            // character is kept and counted as one column.
            chlen = 1;
        }

        // Alternate character set translation. Entries tagged A_ALTCHARSET
        // keep the terminal in ACS mode; plain ASCII fallbacks leave it. A
        // zero entry drops the attribute and keeps the original character,
        // as C does.
        if ((attrs & attr.A_ALTCHARSET) != 0) {
            if (self.acs_map == null) {
                if (self.acs_string) |pairs| {
                    const code: u8 = @intCast(@min(@max(ch.chars[0], 0), 255));
                    var i: usize = 0;
                    while (i + 1 < pairs.len) : (i += 2) {
                        if (pairs[i] == code and pairs[i + 1] < 0x80) {
                            my_ch.chars[0] = pairs[i + 1];
                            break;
                        }
                    }
                }
            }
            if (self.acs_map) |map| {
                const index = ch.chars[0];
                if (index >= 0 and @as(usize, @intCast(index)) < map.len) {
                    const mapped = map[@intCast(index)];
                    const mapped_char = attr.CharOf(mapped);
                    if (mapped_char != 0) {
                        my_ch.chars[0] = @intCast(mapped_char);
                        if ((mapped & attr.A_ALTCHARSET) == 0) attrs &= ~attr.A_ALTCHARSET;
                    } else {
                        attrs &= ~attr.A_ALTCHARSET;
                    }
                }
            }
        }
        my_ch.attr = attrs;
        try self.updateAttrs(my_ch);

        // C PUTC: every character up to the first NUL, stopping at the first
        // one that does not encode.
        var buffer: [mb.max_bytes * cell.default_ccharw_max]u8 = undefined;
        var len: usize = 0;
        for (my_ch.chars) |wc| {
            if (wc == 0) break;
            const written = mb.wctomb(buffer[len..], wc) catch break;
            len += written;
        }
        try self.writer.writeAll(buffer[0..len]);

        if (self.cursor.isKnown()) self.cursor.col += chlen;
    }

    /// C `PutChar`: emit one cell, handling the lower-right corner, and wrap
    /// when the cell reaches past the right margin.
    pub fn putChar(self: *Emitter, ch: cell.NCURSES_CH_T) Error!void {
        try self.putCharWithLeft(ch, null);
    }

    /// `putChar` with the cell to the left, which the corner fallback restores
    /// after it inserts. Null when the caller has no line context.
    fn putCharWithLeft(self: *Emitter, ch: cell.NCURSES_CH_T, left: ?cell.NCURSES_CH_T) Error!void {
        if (self.cursor.isKnown() and
            self.cursor.row == self.rows - 1 and self.cursor.col == self.cols - 1)
        {
            try self.putCharLR(ch, left);
        } else {
            try self.putAttrChar(ch);
        }
        if (self.cursor.isKnown() and self.cursor.col >= self.cols) self.wrapCursor();
    }

    /// C `PutCharLR`: write the last cell without letting automargin scroll
    /// the screen. When the terminal can leave automargin, it is switched off
    /// around the write; when it can insert, the cell is written one column
    /// left and shifted into the corner; otherwise C writes nothing.
    fn putCharLR(self: *Emitter, ch: cell.NCURSES_CH_T, left: ?cell.NCURSES_CH_T) Error!void {
        if (!self.auto_right_margin) {
            try self.putAttrChar(ch);
            return;
        }
        if (self.enter_am_mode != null and self.exit_am_mode != null) {
            const old_col = self.cursor.col;
            try self.putCap(self.exit_am_mode.?, 1);
            try self.putAttrChar(ch);
            self.cursor.col = old_col;
            try self.putCap(self.enter_am_mode.?, 1);
            return;
        }
        if (self.cols >= 2 and self.cornerInsertAvailable()) {
            try self.goTo(self.rows - 1, self.cols - 2);
            try self.putAttrChar(ch);
            try self.goTo(self.rows - 1, self.cols - 2);
            try self.insertCornerCell();
            // Put the displaced cell back. Without the caller's line the
            // repaint of that column is the caller's job.
            if (left) |cell_left| try self.putAttrChar(cell_left);
            return;
        }
        // No safe way to write the corner: C leaves the terminal alone.
    }

    fn cornerInsertAvailable(self: *const Emitter) bool {
        const caps = self.corner_insert;
        return caps.parm_ich != null or caps.insert_character != null or
            (caps.enter_insert_mode != null and caps.exit_insert_mode != null);
    }

    /// The insert half of C `InsStr` for one cell. The line-buffer shift that
    /// goes with it belongs to the caller that owns the screen rows.
    fn insertCornerCell(self: *Emitter) Error!void {
        const caps = self.corner_insert;
        if (caps.parm_ich) |cap| {
            try self.putCapParams(cap, &.{1});
        } else if (caps.enter_insert_mode != null and caps.exit_insert_mode != null) {
            try self.putCap(caps.enter_insert_mode.?, 1);
            try self.putCap(caps.exit_insert_mode.?, 1);
        } else if (caps.insert_character) |cap| {
            try self.putCap(cap, 1);
        }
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
            for (text, 0..) |ch, i| try self.putCharWithLeft(ch, leftOf(text, i));
            return false;
        }

        var pos: usize = 0;
        while (pos < text.len) {
            // Cells that do not start a run go out one by one.
            while (text.len - pos > 1 and !charEqual(text[pos], text[pos + 1])) {
                try self.putCharWithLeft(text[pos], leftOf(text, pos));
                pos += 1;
            }
            const head = text[pos];
            if (text.len - pos == 1) {
                try self.putCharWithLeft(head, leftOf(text, pos));
                return false;
            }

            var run: usize = 2;
            while (pos + run < text.len and charEqual(text[pos + run], head)) run += 1;

            if (caps.erase_chars != null and
                run > caps.ech_cost +| self.move_costs.cup and
                canClearWith(head))
            {
                // _cup_ch_cost is an upper bound on moving past the erased
                // area, as the C comment notes.
                try self.updateAttrs(head);
                try self.putCapParams(caps.erase_chars.?, &.{@intCast(run)});
                if (pos + run < text.len) {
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
                if (self.cursor.isKnown()) self.cursor.col += @intCast(rep_count);
                if (wrap_possible) try self.putCharWithLeft(head, head);
            } else {
                for (text[pos .. pos + run], pos..) |ch, i| {
                    try self.putCharWithLeft(ch, leftOf(text, i));
                }
            }
            pos += run;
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

    /// C `wrap_cursor`: the cell that just reached the right margin moved the
    /// cursor to the next line, or left it at the margin when the terminal
    /// does not wrap.
    fn wrapCursor(self: *Emitter) void {
        if (!self.cursor.isKnown()) return;
        if (!self.auto_right_margin) {
            self.cursor.col -= 1;
            return;
        }
        self.cursor.col = 0;
        if (self.cursor.row + 1 < self.rows) {
            self.cursor.row += 1;
        } else {
            // At the lower-right corner the terminal may stay at the margin
            // (xenl) or scroll. Report the corner.
            self.cursor.col = self.cols - 1;
        }
    }
};

/// The cell before `index` in `text`, used by the corner fallback to repaint
/// the column it vacates when it inserts.
fn leftOf(text: []const cell.NCURSES_CH_T, index: usize) ?cell.NCURSES_CH_T {
    return if (index == 0) null else text[index - 1];
}

/// repeat_char repeats one printable ASCII character. Wide and non-ASCII
/// cells are written individually.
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

test "a wide cell emits its full UTF-8 sequence and counts two columns" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.cursor = mvcur.CursorState.at(0, 0);
    em.width = testWidth;

    var base = wideCell(&.{ 0x6F22, 0x0301 });
    cchar.setWidecExt(&base, 0);
    try em.putChar(base);
    // Han (three bytes) plus combining acute (two bytes).
    try testing.expectEqualStrings("\xE6\xBC\xA2\xCC\x81", writer.buffered());
    try testing.expectEqual(@as(i32, 2), em.cursor.col);

    var ext = base;
    cchar.setWidecExt(&ext, 1);
    try em.putChar(ext);
    // The continuation cell writes nothing and adds no columns.
    try testing.expectEqualStrings("\xE6\xBC\xA2\xCC\x81", writer.buffered());
    try testing.expectEqual(@as(i32, 2), em.cursor.col);
}

test "a combining cell keeps one spacing column" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.cursor = mvcur.CursorState.at(0, 0);
    em.width = testWidth;

    try em.putChar(wideCell(&.{ 'e', 0x0301 }));

    try testing.expectEqualStrings("e\xCC\x81", writer.buffered());
    try testing.expectEqual(@as(i32, 1), em.cursor.col);
}

test "alt charset cells translate through the injected ACS map" {
    var acs: [128]cell.chtype = @splat(0);
    acs['q'] = '#' | attr.A_ALTCHARSET; // terminal graphics byte, tagged ACS
    acs['x'] = '|'; // ASCII fallback, no ACS attribute

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 8);
    em.cursor = mvcur.CursorState.at(0, 0);
    em.acs_map = &acs;
    em.attr_caps = .{
        .enter_alt_charset_mode = "<A>",
        .exit_alt_charset_mode = "<N>",
    };

    var ch = line.blankCell();
    ch.chars[0] = 'q';
    ch.attr = attr.A_ALTCHARSET;
    try em.putChar(ch);
    // The mapped character is tagged ACS, so smacs stays on around it.
    try testing.expectEqualStrings("<A>#", writer.buffered());

    ch.chars[0] = 'x';
    try em.putChar(ch);
    // The fallback entry is not tagged, so the terminal leaves ACS first.
    try testing.expectEqualStrings("<A>#<N>|", writer.buffered());

    // An unmapped character keeps its byte and drops the ACS attribute.
    ch.chars[0] = 'z';
    try em.putChar(ch);
    try testing.expectEqualStrings("<A>#<N>|z", writer.buffered());
}

test "the corner suppresses automargin with the am caps" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.cursor = mvcur.CursorState.at(1, 3);
    em.enter_am_mode = "<AM>";
    em.exit_am_mode = "<NA>";

    var ch = line.blankCell();
    ch.chars[0] = 'Z';
    try em.putChar(ch);

    try testing.expectEqualStrings("<NA>Z<AM>", writer.buffered());
    try testing.expectEqual(@as(i32, 1), em.cursor.row);
    try testing.expectEqual(@as(i32, 3), em.cursor.col);
}

test "the corner is left alone when automargin cannot be handled" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.cursor = mvcur.CursorState.at(1, 3);

    var ch = line.blankCell();
    ch.chars[0] = 'Z';
    try em.putChar(ch);

    // C writes nothing rather than risk scrolling the screen.
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try testing.expectEqual(@as(i32, 1), em.cursor.row);
    try testing.expectEqual(@as(i32, 3), em.cursor.col);
}

test "the corner writes directly without automargin" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.cursor = mvcur.CursorState.at(1, 3);
    em.auto_right_margin = false;

    var ch = line.blankCell();
    ch.chars[0] = 'Z';
    try em.putChar(ch);

    try testing.expectEqualStrings("Z", writer.buffered());
    // Without automargin the cursor stays on the corner cell.
    try testing.expectEqual(@as(i32, 3), em.cursor.col);
}

test "the corner inserts and repaints when automargin cannot be suppressed" {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.cursor = mvcur.CursorState.at(1, 0);
    em.corner_insert = .{ .parm_ich = "<IC%p1%d>" };

    var old: [4]cell.NCURSES_CH_T = @splat(line.blankCell());
    var new: [4]cell.NCURSES_CH_T = @splat(line.blankCell());
    old[2].chars[0] = 'o';
    old[3].chars[0] = 'o';
    new[2].chars[0] = 'L';
    new[3].chars[0] = 'C';

    _ = try em.putRange(&old, &new, 1, 0, 3);

    // The corner cell is written one column left, the cell is inserted, and
    // the displaced cell is painted back.
    try testing.expectEqualStrings("  L\x1b[2;3HC\x1b[2;3H<IC1>L", writer.buffered());
}

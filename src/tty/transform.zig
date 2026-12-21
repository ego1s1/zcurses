//! Line transformation for screen updates (`TransformLine`).
//!
//! Ports the overwrite, clr_eol, clr_bol and insert/delete character paths of
//! `TransformLine` from ncurses 6.4 `ncurses/tty/tty_update.c` (lines
//! 1304-1640 and 1714-1825), including the `ceol_standout_glitch` full-line
//! repaint. Insert and delete output is delegated to `insdel_char.zig`. The
//! magic-cookie path is not ported.
//!
//! `transformLine` only reads the old line; after it returns, the terminal
//! shows `new_line` for every cell from the first change onward, so the update
//! loop copies the row into curscr.

const std = @import("std");
const attr = @import("../core/attr.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const cost = @import("cost.zig");
const insdel_char = @import("insdel_char.zig");
const mvcur = @import("mvcur.zig");
const putchar = @import("putchar.zig");

pub const Error = putchar.Error;

/// Line-update capabilities and their normalized costs.
pub const Caps = struct {
    /// clr_eol: clear to end of line.
    clr_eol: ?[]const u8 = null,
    /// clr_bol: clear to beginning of line.
    clr_bol: ?[]const u8 = null,
    /// Normalized cost of clr_eol (C `_el_cost`).
    el_cost: u32 = cost.infinite,
    /// Normalized cost of clr_bol (C `_el1_cost`).
    el1_cost: u32 = cost.infinite,
    /// ceol_standout_glitch: clr_eol leaves standout turned on.
    ceol_standout_glitch: bool = false,
    /// C `_nc_sp_idcok`: whether the application allows insert/delete.
    idcok: bool = false,
    /// C `has_ic()`: the terminal has both insert and delete character.
    has_ic: bool = false,
    /// Insert/delete output capabilities (C `parm_ich` family).
    insdel_caps: insdel_char.Caps = .{},
    /// Normalized insert/delete costs (C `InsCharCost`/`DelCharCost`).
    insdel_costs: insdel_char.Costs = .{},
};

/// C `TransformLine`: bring `old_line` up to `new_line` on the terminal.
pub fn transformLine(
    em: *putchar.Emitter,
    caps: Caps,
    lineno: usize,
    old_line: []const cell.NCURSES_CH_T,
    new_line: []const cell.NCURSES_CH_T,
) Error!void {
    std.debug.assert(old_line.len == new_line.len);
    const cols: usize = @intCast(em.cols);
    std.debug.assert(cols == new_line.len);
    var first_char: usize = 0;

    // ceol_standout_glitch: an attribute change anywhere on the line may
    // leave standout behind after clr_eol, so repaint the whole line.
    if (caps.ceol_standout_glitch and caps.clr_eol != null) {
        for (0..cols) |x| {
            if (!putchar.sameAttr(new_line[x], old_line[x])) {
                try em.goTo(@intCast(lineno), 0);
                try clearToEol(em, caps, line.blankCell(), false, old_line);
                _ = try em.putRange(old_line, new_line, lineno, 0, cols - 1);
                return;
            }
        }
    }

    var blank = new_line[0];
    if (caps.clr_bol != null and putchar.canClearWith(blank)) {
        var o_first: usize = 0;
        while (o_first < cols and putchar.charEqual(old_line[o_first], blank)) o_first += 1;
        var n_first: usize = 0;
        while (n_first < cols and putchar.charEqual(new_line[n_first], blank)) n_first += 1;

        if (n_first == o_first) {
            first_char = n_first;
            while (first_char < cols and putchar.charEqual(new_line[first_char], old_line[first_char])) {
                first_char += 1;
            }
        } else if (o_first > n_first) {
            first_char = n_first;
        } else {
            // It may be cheap to clear the leading whitespace with clr_bol.
            first_char = o_first;
            if (caps.el1_cost < n_first - o_first) {
                if (n_first >= cols and caps.clr_eol != null and caps.el_cost <= caps.el1_cost) {
                    try em.goTo(@intCast(lineno), 0);
                    try em.updateAttrs(blank);
                    try em.putCap(caps.clr_eol.?, 1);
                } else {
                    try em.goTo(@intCast(lineno), @intCast(n_first - 1));
                    try em.updateAttrs(blank);
                    try em.putCap(caps.clr_bol.?, 1);
                }
                // The cleared cells become `blank`; new_line is blank there,
                // so the caller's copy covers them.
                first_char = n_first;
            }
        }
    } else {
        while (first_char < cols and putchar.charEqual(new_line[first_char], old_line[first_char])) {
            first_char += 1;
        }
    }
    if (first_char >= cols) return;

    blank = new_line[cols - 1];
    if (!putchar.canClearWith(blank)) {
        // There is no cheap way to clear the tail; find the last differing
        // character and overwrite the span.
        var n_last: usize = cols - 1;
        while (n_last > first_char and putchar.charEqual(new_line[n_last], old_line[n_last])) {
            n_last -= 1;
        }
        try em.goTo(@intCast(lineno), @intCast(first_char));
        _ = try em.putRange(old_line, new_line, lineno, first_char, n_last);
        return;
    }

    // Find the last non-blank character on each line.
    var o_last: usize = cols - 1;
    while (o_last > first_char and putchar.charEqual(old_line[o_last], blank)) o_last -= 1;
    var n_last: usize = cols - 1;
    while (n_last > first_char and putchar.charEqual(new_line[n_last], blank)) n_last -= 1;

    if (n_last == first_char and caps.el_cost < o_last - n_last) {
        try em.goTo(@intCast(lineno), @intCast(first_char));
        if (!putchar.charEqual(new_line[first_char], blank)) try em.putChar(new_line[first_char]);
        try clearToEol(em, caps, blank, false, old_line);
    } else if (n_last != o_last and
        (!putchar.charEqual(new_line[n_last], old_line[o_last]) or !(caps.idcok and caps.has_ic)))
    {
        try em.goTo(@intCast(lineno), @intCast(first_char));
        if (o_last > n_last and o_last - n_last > caps.el_cost) {
            if (try em.putRange(old_line, new_line, lineno, first_char, n_last)) {
                try em.goTo(@intCast(lineno), @intCast(n_last + 1));
            }
            try clearToEol(em, caps, blank, false, old_line);
        } else {
            const n = @max(n_last, o_last);
            _ = try em.putRange(old_line, new_line, lineno, first_char, n);
        }
    } else {
        // Insert/delete character selection (C lines 1714-1825).
        const n_last_nonblank = n_last;
        const o_last_nonblank = o_last;
        var n_scan: i32 = @intCast(n_last);
        var o_scan: i32 = @intCast(o_last);
        // Find the last characters that really differ.
        while (n_scan >= 0 and o_scan >= 0 and
            putchar.charEqual(new_line[@intCast(n_scan)], old_line[@intCast(o_scan)]))
        {
            n_scan -= 1;
            o_scan -= 1;
        }

        const n: i32 = @min(o_scan, n_scan);
        const first_i: i32 = @intCast(first_char);
        if (n >= first_i) {
            try em.goTo(@intCast(lineno), first_i);
            _ = try em.putRange(old_line, new_line, lineno, first_char, @intCast(n));
        }

        if (o_scan < n_scan) {
            // The new line has cells the old one lacks: insert or overwrite.
            //
            // C 6.4 also short-circuits to PutRange when `nLastChar <
            // nLastNonblank`. For narrow cells the backward scan always moves
            // past the last nonblank, so that shortcut makes InsStr
            // unreachable; the cost comparison decides instead, as it did in
            // ncurses 5.2 and as PR-024 intends.
            const m: i32 = @intCast(@max(n_last_nonblank, o_last_nonblank));
            try em.goTo(@intCast(lineno), n + 1);
            const insert_cost = insdel_char.insCharCost(caps.insdel_caps, caps.insdel_costs, @intCast(n_scan - o_scan));
            if (insert_cost > @as(u32, @intCast(m - n))) {
                _ = try em.putRange(old_line, new_line, lineno, @intCast(n + 1), @intCast(m));
            } else {
                const start: usize = @intCast(n + 1);
                const count: usize = @intCast(n_scan - o_scan);
                try insdel_char.insertChars(em, caps.insdel_caps, new_line[start .. start + count]);
            }
        } else if (o_scan > n_scan) {
            // The old line has cells the new one lacks: delete or clear.
            try em.goTo(@intCast(lineno), n + 1);
            const delete_cost = insdel_char.delCharCost(caps.insdel_caps, caps.insdel_costs, @intCast(o_scan - n_scan));
            // C compares ints here; the tail term can be negative.
            const tail: i64 = @as(i64, caps.el_cost) +
                @as(i64, @intCast(n_last_nonblank)) - (@as(i64, n) + 1);
            if (@as(i64, delete_cost) > tail) {
                if (try em.putRange(old_line, new_line, lineno, @intCast(n + 1), n_last_nonblank)) {
                    try em.goTo(@intCast(lineno), @intCast(n_last_nonblank + 1));
                }
                try clearToEol(em, caps, blank, false, old_line);
            } else {
                // The delete shifts blanks in from the right margin, so their
                // attributes must match the last cell on the row first.
                try em.updateAttrs(blank);
                try insdel_char.deleteChars(em, caps.insdel_caps, @intCast(o_scan - n_scan));
            }
        }
    }
}

/// C `ClrToEOL`: blank from the cursor to the right margin, with clr_eol when
/// it is available and no more expensive than writing the blanks.
fn clearToEol(
    em: *putchar.Emitter,
    caps: Caps,
    blank: cell.NCURSES_CH_T,
    needclear_in: bool,
    old_line: []const cell.NCURSES_CH_T,
) Error!void {
    var needclear = needclear_in;
    if (em.cursor.row >= 0) {
        var j: i32 = em.cursor.col;
        while (j < em.cols) : (j += 1) {
            if (j >= 0 and !putchar.charEqual(old_line[@intCast(j)], blank)) needclear = true;
        }
    }
    if (!needclear) return;

    try em.updateAttrs(blank);
    if (caps.clr_eol != null and caps.el_cost <= em.cols - em.cursor.col) {
        try em.putCap(caps.clr_eol.?, 1);
    } else {
        var count = em.cols - em.cursor.col;
        while (count > 0) : (count -= 1) try em.putChar(blank);
    }
}

const testing = std.testing;

const width = 8;

fn cells(text: []const u8) [width]cell.NCURSES_CH_T {
    var result: [width]cell.NCURSES_CH_T = @splat(line.blankCell());
    for (text, 0..) |ch, i| result[i].chars[0] = ch;
    return result;
}

fn testEmitter(writer: *std.Io.Writer) putchar.Emitter {
    return .{
        .writer = writer,
        .rows = 2,
        .cols = width,
        .cursor = mvcur.CursorState.at(0, 0),
        .move_caps = .{ .cup = "\x1b[%i%p1%d;%p2%dH" },
        .move_costs = .{ .cup = 8 },
    };
}

test "identical lines emit nothing" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("abc");
    const new = cells("abc");
    try transformLine(&em, .{}, 0, &old, &new);

    try testing.expectEqual(@as(usize, 0), writer.buffered().len);
}

test "a plain overwrite writes only the differing span" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("abc");
    const new = cells("XYc");
    try transformLine(&em, .{}, 0, &old, &new);

    try testing.expectEqualStrings("XY", writer.buffered());
}

test "clr_eol wins when the tail is cheaper to clear than to overwrite" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("abcde");
    const new = cells("ab");
    try transformLine(&em, .{ .clr_eol = "<E>", .el_cost = 1 }, 0, &old, &new);

    try testing.expectEqualStrings("\x1b[1;3H<E>", writer.buffered());
}

test "an expensive clr_eol is replaced by overwriting blanks" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("abcde");
    const new = cells("ab");
    try transformLine(&em, .{ .clr_eol = "<E>", .el_cost = 3 }, 0, &old, &new);

    try testing.expectEqualStrings("\x1b[1;3H   ", writer.buffered());
}

test "clr_bol clears cheaper leading blanks" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("ABCD");
    const new = cells("  CD");
    try transformLine(&em, .{
        .clr_eol = "<E>",
        .clr_bol = "<B>",
        .el_cost = 2,
        .el1_cost = 1,
    }, 0, &old, &new);

    try testing.expectEqualStrings("\x1b[1;2H<B>", writer.buffered());
}

test "ceol_standout_glitch repaints the whole line" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);
    em.attr_caps = .{ .enter_bold_mode = "\x1b[1m", .exit_attribute_mode = "\x1b[m" };

    const old = cells("abc");
    var new = cells("abc");
    new[1].attr = attr.A_BOLD;
    try transformLine(&em, .{
        .clr_eol = "<E>",
        .el_cost = 1,
        .ceol_standout_glitch = true,
    }, 0, &old, &new);

    // Clear the line, then repaint every cell; the short identical run is
    // not worth skipping at the cup cost.
    try testing.expectEqualStrings("<E>a\x1b[1mb\x1b[mc     ", writer.buffered());
}

test "a mid-line insert uses insert char when the cost model wins" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("abc");
    const new = cells("aXbc");
    try transformLine(&em, .{
        .idcok = true,
        .has_ic = true,
        .insdel_caps = .{ .parm_ich = "<IC>" },
        .insdel_costs = .{ .ich = 2 },
    }, 0, &old, &new);

    // Move to column 1, insert one cell, then write the new cell there.
    try testing.expectEqualStrings("\x1b[1;2H<IC>X", writer.buffered());
}

test "a mid-line delete uses delete char when the cost model wins" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("aXbc");
    const new = cells("abc");
    try transformLine(&em, .{
        .idcok = true,
        .has_ic = true,
        .el_cost = 5,
        .insdel_caps = .{ .parm_dch = "<DC>" },
        .insdel_costs = .{ .dch = 2 },
    }, 0, &old, &new);

    try testing.expectEqualStrings("\x1b[1;2H<DC>", writer.buffered());
}

test "a mid-line insert overwrites when insert char costs more" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("abc");
    const new = cells("aXbc");
    try transformLine(&em, .{
        .idcok = true,
        .has_ic = true,
        .insdel_caps = .{ .parm_ich = "<IC>" },
        .insdel_costs = .{ .ich = 100 },
    }, 0, &old, &new);

    try testing.expectEqualStrings("\x1b[1;2HXbc", writer.buffered());
}

test "no insert path when idcok is off" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);

    const old = cells("abc");
    const new = cells("aXbc");
    try transformLine(&em, .{
        .idcok = false,
        .has_ic = true,
        .insdel_caps = .{ .parm_ich = "<IC>" },
        .insdel_costs = .{ .ich = 2 },
    }, 0, &old, &new);

    try testing.expectEqualStrings("\x1b[1;2HXbc", writer.buffered());
}

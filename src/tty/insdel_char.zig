//! Insert/delete character output (`InsStr`, `DelChar`).
//!
//! Ports `InsStr` and `DelChar` from ncurses 6.4 `ncurses/tty/tty_update.c`
//! (lines 1714-1825) and the `InsCharCost`/`DelCharCost` model from
//! `curses.priv.h`. The choice between inserting, deleting and overwriting
//! lives in `transform.zig`; this module prices and executes the chosen
//! operation.
//!
//! `InsStr` emits in the same order as C: `parm_ich` once, else
//! `enter_insert_mode` and `exit_insert_mode`, else `insert_character` per
//! cell, with `insert_padding` after each cell where it is present.

const std = @import("std");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const cost = @import("cost.zig");
const mvcur = @import("mvcur.zig");
const putchar = @import("putchar.zig");

pub const Error = putchar.Error;

/// Insert/delete capabilities (the `parm_ich` family).
pub const Caps = struct {
    /// parm_ich: insert `n` cells at the cursor.
    parm_ich: ?[]const u8 = null,
    /// enter_insert_mode (smir).
    enter_insert_mode: ?[]const u8 = null,
    /// exit_insert_mode (rmir).
    exit_insert_mode: ?[]const u8 = null,
    /// insert_character (ich1).
    insert_character: ?[]const u8 = null,
    /// insert_padding (ip).
    insert_padding: ?[]const u8 = null,
    /// parm_dch: delete `n` cells at the cursor.
    parm_dch: ?[]const u8 = null,
    /// delete_character (dch1).
    delete_character: ?[]const u8 = null,
};

/// Normalized costs for the insert/delete capabilities.
pub const Costs = struct {
    /// parm_ich (C `_ich_cost`).
    ich: u32 = cost.infinite,
    /// enter_insert_mode (C `_smir_cost`).
    smir: u32 = cost.infinite,
    /// exit_insert_mode (C `_rmir_cost`).
    rmir: u32 = cost.infinite,
    /// insert_padding (C `_ip_cost`), zero when there is no padding.
    ip: u32 = 0,
    /// insert_character (C `_ich1_cost`).
    ich1: u32 = cost.infinite,
    /// parm_dch (C `_dch_cost`).
    dch: u32 = cost.infinite,
    /// delete_character (C `_dch1_cost`).
    dch1: u32 = cost.infinite,
};

/// C `InsCharCost`: the cost of inserting `count` cells, or `infinite` when
/// the terminal cannot insert.
pub fn insCharCost(caps: Caps, costs: Costs, count: usize) u32 {
    const n: u32 = @intCast(count);
    if (caps.parm_ich != null) return costs.ich;
    if (caps.enter_insert_mode != null and caps.exit_insert_mode != null) {
        return costs.smir +| costs.rmir +| (costs.ip *| n);
    }
    if (caps.insert_character != null) return (costs.ich1 +| costs.ip) *| n;
    return cost.infinite;
}

/// C `DelCharCost`: the cost of deleting `count` cells, or `infinite` when
/// the terminal cannot delete.
pub fn delCharCost(caps: Caps, costs: Costs, count: usize) u32 {
    const n: u32 = @intCast(count);
    if (caps.parm_dch != null) return costs.dch;
    if (caps.delete_character != null) return costs.dch1 *| n;
    return cost.infinite;
}

/// C `InsStr`: insert `text.len` cells at the cursor, then write `text`.
pub fn insertChars(em: *putchar.Emitter, caps: Caps, text: []const cell.NCURSES_CH_T) Error!void {
    const count = text.len;

    if (caps.parm_ich) |cap| {
        // One parameterized insert shifts the line once.
        try em.putCapParams(cap, &.{@intCast(count)});
        for (text) |ch| try em.putChar(ch);
    } else if (caps.enter_insert_mode != null and caps.exit_insert_mode != null) {
        try em.putCap(caps.enter_insert_mode.?, 1);
        for (text) |ch| {
            try em.putChar(ch);
            if (caps.insert_padding) |padding| try em.putCap(padding, 1);
        }
        try em.putCap(caps.exit_insert_mode.?, 1);
    } else {
        for (text) |ch| {
            if (caps.insert_character) |cap| try em.putCap(cap, 1);
            try em.putChar(ch);
            if (caps.insert_padding) |padding| try em.putCap(padding, 1);
        }
    }
}

/// C `DelChar`: delete `count` cells at the cursor. The cursor does not move.
pub fn deleteChars(em: *putchar.Emitter, caps: Caps, count: usize) Error!void {
    if (caps.parm_dch) |cap| {
        try em.putCapParams(cap, &.{@intCast(count)});
    } else if (caps.delete_character) |cap| {
        for (0..count) |_| try em.putCap(cap, 1);
    }
}

const testing = std.testing;

test "insert cost prefers parm_ich then insert mode then ich1" {
    // No insert capability at all.
    try testing.expectEqual(cost.infinite, insCharCost(.{}, .{}, 3));

    // parm_ich is one cost regardless of count.
    const parm: Caps = .{ .parm_ich = "<IC>" };
    try testing.expectEqual(@as(u32, 5), insCharCost(parm, .{ .ich = 5 }, 3));

    // Insert mode pays smir + rmir once, plus padding per cell.
    const mode: Caps = .{ .enter_insert_mode = "<SM>", .exit_insert_mode = "<RM>" };
    try testing.expectEqual(@as(u32, 9), insCharCost(mode, .{ .smir = 2, .rmir = 3, .ip = 2 }, 2));

    // Per-cell insert pays ich1 + padding for every cell.
    const single: Caps = .{ .insert_character = "<I>" };
    try testing.expectEqual(@as(u32, 6), insCharCost(single, .{ .ich1 = 2, .ip = 1 }, 2));

    // parm_ich wins even when the other capabilities are present.
    const all: Caps = .{
        .parm_ich = "<IC>",
        .enter_insert_mode = "<SM>",
        .exit_insert_mode = "<RM>",
        .insert_character = "<I>",
    };
    try testing.expectEqual(@as(u32, 4), insCharCost(all, .{ .ich = 4, .smir = 1, .rmir = 1 }, 2));
}

test "delete cost prefers parm_dch then per-cell dch1" {
    try testing.expectEqual(cost.infinite, delCharCost(.{}, .{}, 2));

    const parm: Caps = .{ .parm_dch = "<DC>" };
    try testing.expectEqual(@as(u32, 7), delCharCost(parm, .{ .dch = 7 }, 4));

    const single: Caps = .{ .delete_character = "<D>" };
    try testing.expectEqual(@as(u32, 6), delCharCost(single, .{ .dch1 = 3 }, 2));
}

test "insertChars with parm_ich shifts once then writes the cells" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);
    em.cursor = mvcur.CursorState.at(0, 1);

    const text = [_]cell.NCURSES_CH_T{ charCell('X'), charCell('Y') };
    try insertChars(&em, .{ .parm_ich = "<IC%p1%d>" }, &text);

    try testing.expectEqualStrings("<IC2>XY", writer.buffered());
    try testing.expectEqual(@as(i32, 3), em.cursor.col);
}

test "insertChars with insert mode brackets the cells" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);
    em.cursor = mvcur.CursorState.at(0, 0);

    const text = [_]cell.NCURSES_CH_T{charCell('A')};
    try insertChars(&em, .{
        .enter_insert_mode = "<SM>",
        .exit_insert_mode = "<RM>",
        .insert_padding = "<P>",
    }, &text);

    try testing.expectEqualStrings("<SM>A<P><RM>", writer.buffered());
}

test "insertChars with ich1 brackets each cell" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);
    em.cursor = mvcur.CursorState.at(0, 0);

    const text = [_]cell.NCURSES_CH_T{ charCell('A'), charCell('B') };
    try insertChars(&em, .{
        .insert_character = "<I>",
        .insert_padding = "<P>",
    }, &text);

    try testing.expectEqualStrings("<I>A<P><I>B<P>", writer.buffered());
}

test "deleteChars emits parm_dch once or dch1 per cell" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer);
    em.cursor = mvcur.CursorState.at(1, 2);

    try deleteChars(&em, .{ .parm_dch = "<DC%p1%d>" }, 3);
    try testing.expectEqualStrings("<DC3>", writer.buffered());
    // Deleting does not move the cursor.
    try testing.expectEqual(@as(i32, 1), em.cursor.row);
    try testing.expectEqual(@as(i32, 2), em.cursor.col);
}

fn testEmitter(writer: *std.Io.Writer) putchar.Emitter {
    return .{
        .writer = writer,
        .rows = 2,
        .cols = 8,
        .cursor = mvcur.CursorState.at(0, 0),
    };
}

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

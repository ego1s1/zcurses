//! Hardware-scroll optimization (`_nc_scroll_optimize`).
//!
//! Ports the two-pass oldindex optimization from ncurses 6.4
//! `ncurses/tty/hardscroll.c` (lines 186-300). Pass one walks the screen top
//! to bottom and records scroll-up hunks; pass two walks it bottom to top and
//! records scroll-down hunks. Each hunk becomes an `Op` that `scrolln.zig`
//! executes on curscr.
//!
//! The input is newscr's per-line `oldindex`, which `base/scroll.zig` carries
//! along through every window scroll and insert/delete. `buildPlan` writes the
//! plan into caller storage so no allocation is needed; `executePlan` runs it
//! through `_nc_scrolln`. The oldhash shift that follows in C is PR-027.

const std = @import("std");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");
const putchar = @import("putchar.zig");
const scrolln = @import("scrolln.zig");

pub const Error = scrolln.Error;

/// One recorded scroll: shift `n` lines within [top, bottom]. Positive `n`
/// scrolls up, negative scrolls down.
pub const Op = struct {
    n: i32,
    top: i32,
    bottom: i32,
};

/// C `_nc_scroll_optimize`: fill `storage` with the scroll operations that
/// transform curscr into the window's oldindex order and return the filled
/// prefix. `storage` must hold at least one entry per screen line.
pub fn buildPlan(win: *const window.Window, storage: []Op) []Op {
    const lines: i32 = @intCast(win.height());
    std.debug.assert(storage.len >= win.height());
    const newindex: i32 = line.NEWINDEX;
    var count: usize = 0;

    // Pass 1 - from top to bottom scrolling up.
    var i: i32 = 0;
    while (i < lines) {
        while (i < lines and (oldnum(win, i) == newindex or oldnum(win, i) <= i)) i += 1;
        if (i >= lines) break;

        const shift = oldnum(win, i) - i; // shift > 0
        const start = i;

        i += 1;
        while (i < lines and
            oldnum(win, i) != newindex and
            oldnum(win, i) - i == shift) i += 1;
        const end = i - 1 + shift;

        storage[count] = .{ .n = shift, .top = start, .bottom = end };
        count += 1;
    }

    // Pass 2 - from bottom to top scrolling down.
    i = lines - 1;
    while (i >= 0) {
        while (i >= 0 and (oldnum(win, i) == newindex or oldnum(win, i) >= i)) i -= 1;
        if (i < 0) break;

        const shift = oldnum(win, i) - i; // shift < 0
        const end = i;

        i -= 1;
        while (i >= 0 and
            oldnum(win, i) != newindex and
            oldnum(win, i) - i == shift) i -= 1;
        const start = i + 1 - (-shift);

        storage[count] = .{ .n = shift, .top = start, .bottom = end };
        count += 1;
    }

    return storage[0..count];
}

/// Execute a recorded plan through `scrolln.zig`, in plan order.
pub fn executePlan(
    plan: []const Op,
    em: *putchar.Emitter,
    curscr: *window.Window,
    caps: scrolln.Caps,
) Error!void {
    for (plan) |op| {
        _ = try scrolln.scrolln(em, curscr, caps, op.n, op.top, op.bottom, curscr.maxy);
    }
}

/// C `OLDNUM(n)`: the screen row that will be shifted into position n, or
/// `_NEWINDEX` for a line that is new at that position.
fn oldnum(win: *const window.Window, i: i32) i32 {
    return @as(i32, win.line[@intCast(i)].oldindex);
}

const testing = std.testing;

const Vector = struct {
    input: []const i32,
    expected: []const Op,
};

/// The documented test vectors from hardscroll.c ("HOW TO TEST THIS").
const vectors = [_]Vector{
    .{
        .input = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23 },
        .expected = &.{},
    },
    .{
        .input = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, -1 },
        .expected = &.{.{ .n = 1, .top = 0, .bottom = 23 }},
    },
    .{
        .input = &.{ -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22 },
        .expected = &.{.{ .n = -1, .top = 0, .bottom = 23 }},
    },
    .{
        .input = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, -1, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22 },
        .expected = &.{.{ .n = -1, .top = 13, .bottom = 23 }},
    },
    .{
        .input = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, -1 },
        .expected = &.{.{ .n = 1, .top = 10, .bottom = 23 }},
    },
    .{
        .input = &.{ -1, -1, -1, -1, -1, 3, 4, 5, 6, 7, -1, -1, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, -1, -1 },
        .expected = &.{
            .{ .n = -4, .top = 8, .bottom = 21 },
            .{ .n = -2, .top = 3, .bottom = 9 },
        },
    },
};

test "documented hardscroll vectors produce the C scroll call lists" {
    for (vectors) |vector| {
        const win = try window.create(testing.allocator, 24, 4, 0, 0, 0);
        defer window.destroy(win, testing.allocator);

        try testing.expectEqual(@as(usize, 24), vector.input.len);
        for (vector.input, 0..) |value, y| win.line[y].oldindex = @intCast(value);

        var storage: [24]Op = undefined;
        const plan = buildPlan(win, &storage);

        try testing.expectEqual(vector.expected.len, plan.len);
        for (vector.expected, plan) |want, got| try testing.expectEqual(want, got);
    }
}

fn fillMarkers(win: *window.Window) void {
    for (0..win.height()) |y| {
        var c = line.blankCell();
        c.chars[0] = @intCast('A' + y);
        for (0..win.width()) |x| win.setCell(y, x, c) catch unreachable;
    }
    win.untouch();
}

fn expectRow(win: *window.Window, y: usize, marker: ?u8) !void {
    for (0..win.width()) |x| {
        const actual = try win.getCell(y, x);
        if (marker) |m| {
            var expected = line.blankCell();
            expected.chars[0] = m;
            try testing.expectEqual(expected, actual);
        } else {
            try testing.expectEqual(line.blankCell(), actual);
        }
    }
}

test "a recorded plan executes through scrolln" {
    const win = try window.create(testing.allocator, 4, 3, 0, 0, 0);
    defer window.destroy(win, testing.allocator);
    fillMarkers(win);

    // One new line at the top pushes every old line down by one.
    for ([_]line.NCURSES_SIZE_T{ line.NEWINDEX, 0, 1, 2 }, 0..) |value, y| {
        win.line[y].oldindex = value;
    }

    var storage: [4]Op = undefined;
    const plan = buildPlan(win, &storage);
    try testing.expectEqual(@as(usize, 1), plan.len);
    try testing.expectEqual(Op{ .n = -1, .top = 0, .bottom = 3 }, plan[0]);

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em: putchar.Emitter = .{
        .writer = &writer,
        .rows = 4,
        .cols = 3,
        .move_caps = .{ .cup = "\x1b[%i%p1%d;%p2%dH" },
        .move_costs = .{ .cup = 8 },
    };
    try executePlan(plan, &em, win, .{ .scroll_reverse = "<RI>" });

    try testing.expectEqualStrings("\x1b[1;1H<RI>", writer.buffered());
    try expectRow(win, 0, null);
    try expectRow(win, 1, 'A');
    try expectRow(win, 2, 'B');
    try expectRow(win, 3, 'C');
}

//! Color pair table for ncurses: `start_color` limits, the
//! `_nc_reserve_pairs` doubling growth, `init_pair`/`pair_content` storage and
//! the default color table for the basic eight colors.
//! Mirrors ncurses/base/lib_color.c (start_color, _nc_reserve_pairs,
//! _nc_init_pair, _nc_pair_content, init_color_table) and the `colorpair_t`
//! entry shape from ncurses/new_pair.h.
//!
//! This is a self contained table type: the SCREEN that will own it and the
//! HLS palette variant are integration concerns for a later PR. Default
//! colors are supported the way C's NCURSES_EXT_FUNCS build supports them:
//! -1 is a valid pair color meaning the terminal default.

const std = @import("std");
const attr = @import("attr.zig");

/// C `NCURSES_COLOR_T` (short in the configured build).
pub const color_t = i16;
/// C `NCURSES_PAIRS_T` (short in the configured build).
pub const pair_t = i16;

pub const COLOR_BLACK: color_t = 0;
pub const COLOR_RED: color_t = 1;
pub const COLOR_GREEN: color_t = 2;
pub const COLOR_YELLOW: color_t = 3;
pub const COLOR_BLUE: color_t = 4;
pub const COLOR_MAGENTA: color_t = 5;
pub const COLOR_CYAN: color_t = 6;
pub const COLOR_WHITE: color_t = 7;

/// C -1: the terminal's default foreground or background. Valid as a pair
/// color once the extended-function build is in use, as in ncurses.
pub const default_color: color_t = -1;
/// Pair 0 foreground seeded by start_color (default_fg without default colors).
pub const default_fg: color_t = COLOR_WHITE;
/// Pair 0 background seeded by start_color (default_bg without default colors).
pub const default_bg: color_t = COLOR_BLACK;

/// One `colorpair_t` entry: foreground and background color numbers.
pub const ColorPair = struct {
    fg: color_t = 0,
    bg: color_t = 0,
};

/// One `color_t` entry: the effective RGB triple that color_content reports,
/// each component in the 0..1000 range.
pub const Color = struct {
    r: color_t = 0,
    g: color_t = 0,
    b: color_t = 0,
};

/// RGB slots for extended color numbers past NCURSES_COLOR_T, which the
/// narrow `color_t` cannot address. The color table proper is `ColorTable`;
/// this is the overflow C keeps for the wide color range.
pub const ExtendedColorSlots = struct {
    slots: std.AutoHashMapUnmanaged(u32, Color) = .{},

    pub fn deinit(self: *ExtendedColorSlots, allocator: std.mem.Allocator) void {
        self.slots.deinit(allocator);
        self.slots = .{};
    }

    pub fn set(
        self: *ExtendedColorSlots,
        allocator: std.mem.Allocator,
        index: u32,
        entry: Color,
    ) !void {
        try self.slots.put(allocator, index, entry);
    }

    pub fn get(self: *const ExtendedColorSlots, index: u32) ?Color {
        return self.slots.get(index);
    }

    pub fn clear(self: *ExtendedColorSlots) void {
        self.slots.clearRetainingCapacity();
    }
};

/// The cga_palette from lib_color.c: RGB_ON is 680, leaving headroom for the
/// bright variants, and RGB_OFF is 0.
pub const cga_palette = [8]Color{
    .{ .r = 0, .g = 0, .b = 0 }, // COLOR_BLACK
    .{ .r = 680, .g = 0, .b = 0 }, // COLOR_RED
    .{ .r = 0, .g = 680, .b = 0 }, // COLOR_GREEN
    .{ .r = 680, .g = 680, .b = 0 }, // COLOR_YELLOW
    .{ .r = 0, .g = 0, .b = 680 }, // COLOR_BLUE
    .{ .r = 680, .g = 0, .b = 680 }, // COLOR_MAGENTA
    .{ .r = 0, .g = 680, .b = 680 }, // COLOR_CYAN
    .{ .r = 680, .g = 680, .b = 680 }, // COLOR_WHITE
};

/// Errors of the pair and color entry points. `OutOfBounds` folds C ERR for
/// pair or color indices outside the started table; `NotStarted` is the
/// `_coloron` half of C `ValidPair`.
pub const ColorError = error{
    OutOfBounds,
    NotStarted,
} || std.mem.Allocator.Error;

/// Owned color pair and color tables, the color state that C keeps on SCREEN
/// (`_color_pairs`, `_pair_alloc`, `_color_table`, `_pair_count`,
/// `_color_count`, `_pair_limit`, `_coloron`).
pub const ColorTable = struct {
    allocator: std.mem.Allocator,
    /// Owned pair table; len is C `_pair_alloc`.
    pairs: []ColorPair = &.{},
    /// Owned color table; len is COLORS once started.
    colors: []Color = &.{},
    /// C `_pair_count` (COLOR_PAIRS).
    pair_count: u32 = 0,
    /// C `_color_count` (COLORS).
    color_count: u32 = 0,
    /// C `_pair_limit`: one past the highest addressable pair index.
    pair_limit: u32 = 0,
    /// C `_coloron`.
    coloron: bool = false,

    pub fn init(allocator: std.mem.Allocator) ColorTable {
        return .{ .allocator = allocator };
    }

    /// Free both owned tables and clear the counts.
    pub fn deinit(self: *ColorTable) void {
        self.allocator.free(self.pairs);
        self.allocator.free(self.colors);
        self.pairs = &.{};
        self.colors = &.{};
        self.pair_count = 0;
        self.color_count = 0;
        self.pair_limit = 0;
        self.coloron = false;
    }

    /// C start_color: record the terminal limits, reserve the first pair block,
    /// seed pair 0 and fill the default color table. A zero pair or color count
    /// matches C: it returns OK but leaves colors off.
    pub fn startColor(self: *ColorTable, max_pairs: pair_t, max_colors: color_t) !void {
        if (self.coloron) return;
        if (max_pairs <= 0 or max_colors <= 0) return;

        const pairs: u32 = @intCast(max_pairs);
        const colors: u32 = @intCast(max_colors);
        // NCURSES_EXT_FUNCS adds room for default-color components.
        self.pair_limit = pairs + 1 + 2 * colors;
        self.pair_count = pairs;
        self.color_count = colors;

        try self.reservePairs(16);
        // C frees the pair table when the color table cannot be allocated.
        errdefer self.freePairs();
        self.colors = try self.allocator.alloc(Color, colors);

        self.initColorTable();
        self.pairs[0] = .{ .fg = default_fg, .bg = default_bg };
        self.coloron = true;
    }

    /// C _nc_reserve_pairs: double the pair table until it is longer than
    /// `want`, then cap at `pair_limit`.
    pub fn reservePairs(self: *ColorTable, want: u32) !void {
        if (self.pair_limit == 0) return;

        var have: u64 = if (self.pairs.len == 0) 1 else self.pairs.len;
        while (have <= @as(u64, want)) have *= 2;
        if (have > @as(u64, self.pair_limit)) have = self.pair_limit;
        if (have <= @as(u64, self.pairs.len)) return;

        const next = try self.allocator.alloc(ColorPair, @intCast(have));
        @memset(next, ColorPair{});
        @memcpy(next[0..self.pairs.len], self.pairs);
        self.allocator.free(self.pairs);
        self.pairs = next;
    }

    /// C init_pair: store fg and bg for a pair index inside the reserved table.
    /// Pair 0 is accepted because start_color seeds it and the default-color
    /// path of the C library permits it; colors must be inside COLORS, or
    /// default_color (-1) for the terminal default.
    pub fn initPair(self: *ColorTable, pair: pair_t, f: color_t, b: color_t) ColorError!void {
        if (!self.coloron) return error.NotStarted;
        const index = self.pairIndex(pair) orelse return error.OutOfBounds;
        try self.reservePairs(index);
        if (!self.validPairColor(f) or !self.validPairColor(b)) return error.OutOfBounds;
        self.pairs[index] = .{ .fg = f, .bg = b };
    }

    /// C reset_color_pairs: every pair returns to its zero entry, with pair 0
    /// back at the seeded defaults.
    pub fn resetPairs(self: *ColorTable) void {
        for (self.pairs) |*pair| pair.* = .{};
        if (self.pairs.len > 0) self.pairs[0] = .{ .fg = default_fg, .bg = default_bg };
    }

    /// C pair_content: return the colors stored for a pair index, growing the
    /// table to reach it when needed.
    pub fn pairContent(self: *ColorTable, pair: pair_t) ColorError!ColorPair {
        if (!self.coloron) return error.NotStarted;
        const index = self.pairIndex(pair) orelse return error.OutOfBounds;
        try self.reservePairs(index);
        return self.pairs[index];
    }

    /// C color_content: return the RGB triple of a color index.
    pub fn colorContent(self: *const ColorTable, color: color_t) ColorError!Color {
        if (!self.coloron) return error.NotStarted;
        if (!self.validColor(color)) return error.OutOfBounds;
        return self.colors[@intCast(color)];
    }

    fn pairIndex(self: *const ColorTable, pair: pair_t) ?u32 {
        if (pair < 0) return null;
        const index: u32 = @intCast(pair);
        if (index >= self.pair_limit) return null;
        return index;
    }

    fn validColor(self: *const ColorTable, color: color_t) bool {
        if (color < 0) return false;
        return @as(u32, @intCast(color)) < self.color_count;
    }

    /// A color in a pair: any valid color number, or -1 for the terminal
    /// default that C's NCURSES_EXT_FUNCS build permits.
    fn validPairColor(self: *const ColorTable, color: color_t) bool {
        if (color == default_color) return true;
        return self.validColor(color);
    }

    fn freePairs(self: *ColorTable) void {
        self.allocator.free(self.pairs);
        self.pairs = &.{};
    }

    /// C init_color_table over the cga palette: the basic eight colors are
    /// copied as is, later entries cycle the palette with every non-zero
    /// component raised to full intensity.
    fn initColorTable(self: *ColorTable) void {
        for (self.colors, 0..) |*entry, n| {
            entry.* = cga_palette[n % cga_palette.len];
            if (n >= cga_palette.len) {
                if (entry.r != 0) entry.r = 1000;
                if (entry.g != 0) entry.g = 1000;
                if (entry.b != 0) entry.b = 1000;
            }
        }
    }
};

/// COLOR_PAIR(n): pack a pair number into the eight-bit cell field that
/// attr.zig defines.
pub fn packPair(pair: u16) attr.chtype {
    return attr.ColorPair(@truncate(pair));
}

/// PAIR_NUMBER(c): extract the eight-bit pair field from a cell word.
pub fn unpackPair(c: attr.chtype) u16 {
    return attr.PairNumber(c);
}

test "start color sets limits reserves 32 pairs and seeds pair 0" {
    var table = ColorTable.init(std.testing.allocator);
    defer table.deinit();

    try table.startColor(256, 8);

    try std.testing.expect(table.coloron);
    try std.testing.expectEqual(@as(u32, 256), table.pair_count);
    try std.testing.expectEqual(@as(u32, 8), table.color_count);
    // 256 pairs plus the ext-funcs default-color allowance (1 + 2 * 8).
    try std.testing.expectEqual(@as(u32, 273), table.pair_limit);
    // start_color reserves 16, which doubles to 32.
    try std.testing.expectEqual(@as(usize, 32), table.pairs.len);
    try std.testing.expectEqual(@as(usize, 8), table.colors.len);
    try std.testing.expectEqual(ColorPair{ .fg = default_fg, .bg = default_bg }, try table.pairContent(0));

    // Starting twice keeps the first table.
    const pairs = table.pairs.ptr;
    try table.startColor(256, 8);
    try std.testing.expectEqual(pairs, table.pairs.ptr);
}

test "reserve pairs doubles to the limit" {
    var table = ColorTable.init(std.testing.allocator);
    defer table.deinit();

    // Before start_color the pair limit is unset and nothing is allocated.
    try table.reservePairs(0);
    try std.testing.expectEqual(@as(usize, 0), table.pairs.len);

    try table.startColor(256, 8); // pair_limit 273, pairs.len 32

    const wants = [_]u32{ 32, 64, 128, 256 };
    const lengths = [_]usize{ 64, 128, 256, 273 };
    for (wants, lengths) |want, length| {
        try table.reservePairs(want);
        try std.testing.expectEqual(length, table.pairs.len);
    }

    // At the cap further requests keep the limit.
    try table.reservePairs(272);
    try std.testing.expectEqual(@as(usize, 273), table.pairs.len);
    try table.reservePairs(1000);
    try std.testing.expectEqual(@as(usize, 273), table.pairs.len);
}

test "init pair and pair content round trip including pair 0" {
    var table = ColorTable.init(std.testing.allocator);
    defer table.deinit();

    try table.startColor(64, 8); // pair_limit 81

    // Pair 0 starts as white on black.
    try std.testing.expectEqual(ColorPair{ .fg = COLOR_WHITE, .bg = COLOR_BLACK }, try table.pairContent(0));

    const cases = [_]ColorPair{
        .{ .fg = 3, .bg = 5 },
        .{ .fg = COLOR_RED, .bg = COLOR_BLUE },
        .{ .fg = COLOR_WHITE, .bg = COLOR_BLACK },
        .{ .fg = 2, .bg = 6 },
    };
    for (cases, 0..) |want, n| {
        const pair: pair_t = @intCast(n);
        try table.initPair(pair, want.fg, want.bg);
        try std.testing.expectEqual(want, try table.pairContent(pair));
    }

    // Re-initializing a pair replaces its colors.
    try table.initPair(1, COLOR_CYAN, COLOR_MAGENTA);
    try std.testing.expectEqual(ColorPair{ .fg = COLOR_CYAN, .bg = COLOR_MAGENTA }, try table.pairContent(1));

    // Pair 0 is writable.
    try table.initPair(0, 4, 2);
    try std.testing.expectEqual(ColorPair{ .fg = 4, .bg = 2 }, try table.pairContent(0));

    // A pair past COLOR_PAIRS but inside the pair limit is addressable.
    try table.initPair(80, 1, 2);
    try std.testing.expectEqual(ColorPair{ .fg = 1, .bg = 2 }, try table.pairContent(80));
}

test "init pair rejects out of bounds colors and pairs" {
    var table = ColorTable.init(std.testing.allocator);
    defer table.deinit();

    try table.startColor(64, 8); // pair_limit 81

    try std.testing.expectError(error.OutOfBounds, table.initPair(1, 8, 0));
    try std.testing.expectError(error.OutOfBounds, table.initPair(1, 0, 8));
    try std.testing.expectError(error.OutOfBounds, table.initPair(1, -2, 0));
    try std.testing.expectError(error.OutOfBounds, table.initPair(1, 0, -2));
    try std.testing.expectError(error.OutOfBounds, table.initPair(-1, 0, 0));
    try std.testing.expectError(error.OutOfBounds, table.initPair(81, 0, 0));

    // Rejections leave the table unchanged.
    try std.testing.expectEqual(@as(usize, 32), table.pairs.len);
    try std.testing.expectEqual(ColorPair{}, try table.pairContent(1));
}

test "default colors round trip through init pair and pair content" {
    var table = ColorTable.init(std.testing.allocator);
    defer table.deinit();

    try table.startColor(64, 8);

    // -1 is the terminal default foreground or background.
    const cases = [_]ColorPair{
        .{ .fg = default_color, .bg = default_color },
        .{ .fg = default_color, .bg = COLOR_RED },
        .{ .fg = COLOR_GREEN, .bg = default_color },
    };
    for (cases, 0..) |want, n| {
        const pair: pair_t = @intCast(n + 1);
        try table.initPair(pair, want.fg, want.bg);
        try std.testing.expectEqual(want, try table.pairContent(pair));
    }

    // Pair 0 accepts the default pair too, as assume_default_colors sets it.
    try table.initPair(0, default_color, default_color);
    try std.testing.expectEqual(ColorPair{ .fg = default_color, .bg = default_color }, try table.pairContent(0));
}

test "pair and color content reject out of bounds before start" {
    var table = ColorTable.init(std.testing.allocator);
    defer table.deinit();

    try std.testing.expectError(error.NotStarted, table.initPair(0, 0, 0));
    try std.testing.expectError(error.NotStarted, table.pairContent(0));
    try std.testing.expectError(error.NotStarted, table.colorContent(0));

    try table.startColor(64, 8);
    try std.testing.expectError(error.OutOfBounds, table.pairContent(-1));
    try std.testing.expectError(error.OutOfBounds, table.pairContent(81));
    try std.testing.expectError(error.OutOfBounds, table.colorContent(-1));
    try std.testing.expectError(error.OutOfBounds, table.colorContent(8));
}

test "default color table matches the cga palette for the basic 8" {
    var table = ColorTable.init(std.testing.allocator);
    defer table.deinit();

    try table.startColor(256, 8);

    const expected = [_]Color{
        .{ .r = 0, .g = 0, .b = 0 },
        .{ .r = 680, .g = 0, .b = 0 },
        .{ .r = 0, .g = 680, .b = 0 },
        .{ .r = 680, .g = 680, .b = 0 },
        .{ .r = 0, .g = 0, .b = 680 },
        .{ .r = 680, .g = 0, .b = 680 },
        .{ .r = 0, .g = 680, .b = 680 },
        .{ .r = 680, .g = 680, .b = 680 },
    };
    for (expected, 0..) |want, n| {
        try std.testing.expectEqual(want, try table.colorContent(@intCast(n)));
    }
    try std.testing.expectEqual(cga_palette[COLOR_RED], try table.colorContent(COLOR_RED));
}

test "default color table boosts palette entries past 8" {
    var table = ColorTable.init(std.testing.allocator);
    defer table.deinit();

    try table.startColor(256, 16);

    // Entry 8 wraps to black and stays off; 9 wraps to red and saturates.
    try std.testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0 }, try table.colorContent(8));
    try std.testing.expectEqual(Color{ .r = 1000, .g = 0, .b = 0 }, try table.colorContent(9));
    try std.testing.expectEqual(Color{ .r = 0, .g = 1000, .b = 0 }, try table.colorContent(10));
    try std.testing.expectEqual(Color{ .r = 1000, .g = 1000, .b = 1000 }, try table.colorContent(15));
}

test "pair attribute helpers reuse the attr pair field" {
    var n: u16 = 0;
    while (n < 256) : (n += 1) {
        try std.testing.expectEqual(n, unpackPair(packPair(n)));
    }
    try std.testing.expectEqual(@as(attr.chtype, 0x0000AB00), packPair(0xAB));
    try std.testing.expectEqual(@as(u16, 0), unpackPair(attr.A_BOLD));

    // The cell field is eight bits wide, so higher pair numbers wrap.
    try std.testing.expectEqual(packPair(0), packPair(256));
}

test "extended color slots keep entries past the narrow range" {
    var slots = ExtendedColorSlots{};
    defer slots.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?Color, null), slots.get(70000));
    try slots.set(std.testing.allocator, 70000, .{ .r = 100, .g = 200, .b = 300 });
    try std.testing.expectEqual(Color{ .r = 100, .g = 200, .b = 300 }, slots.get(70000).?);
    try slots.set(std.testing.allocator, 5, .{ .r = 1, .g = 2, .b = 3 });
    try std.testing.expectEqual(@as(?Color, null), slots.get(6));

    slots.clear();
    try std.testing.expectEqual(@as(?Color, null), slots.get(70000));
}

test "deinit releases both tables" {
    var table = ColorTable.init(std.testing.allocator);
    try table.startColor(64, 8);
    try table.initPair(5, 1, 2);
    table.deinit();

    try std.testing.expectEqual(@as(usize, 0), table.pairs.len);
    try std.testing.expectEqual(@as(usize, 0), table.colors.len);
    try std.testing.expect(!table.coloron);
    try std.testing.expectEqual(@as(u32, 0), table.pair_limit);
    // std.testing.allocator fails the test run if either slice leaked.
}

//! Extended color-pair allocation for ncurses: `alloc_pair`, `find_pair` and
//! `free_pair` over the narrow pair storage in color.zig.
//! Mirrors ncurses/base/new_pair.c (alloc_pair, find_pair, free_pair,
//! _nc_set_color_pair, delink_color_pair) and the colorpair_t LRU fields from
//! ncurses/new_pair.h.
//!
//! The C fast index is a tsearch tree of pair entries; this port keys a hash
//! map by the foreground/background colors instead. The LRU list keeps the C
//! shape: pair 0 is the pinned head, `next` is the newest pair, `prev` is the
//! oldest, and a full table hands out `head.prev`.
//!
//! Pair numbers are PairNum (C int): the extended table can exceed the
//! NCURSES_PAIRS_T range that color.zig's narrow pair API accepts.
//!
//! Repainting cells that used a changed pair (C _nc_change_pair) belongs to
//! the SCREEN integration, not this table-level module.

const std = @import("std");
const color = @import("color.zig");

pub const color_t = color.color_t;

/// Pair number handed out by the allocator (C int, not NCURSES_PAIRS_T).
pub const PairNum = u32;

/// The colors that identify a pair in the fast index (C compare_data key).
pub const PairKey = struct {
    fg: color_t,
    bg: color_t,
};

/// C CPMODE for one pair slot.
const Mode = enum {
    /// Pair 0, the pinned list head.
    keep,
    /// Free for use.
    free,
    /// In use and linked in the LRU list.
    init,
};

/// Errors of the pair allocator. `OutOfBounds` folds C ERR for pair or color
/// numbers outside the started table; `PairZeroPinned` and `PairNotAllocated`
/// are the pair 0 and already-free cases that C reports as plain ERR.
pub const PairError = error{
    NotStarted,
    OutOfBounds,
    PairZeroPinned,
    PairNotAllocated,
    NoAvailablePair,
} || std.mem.Allocator.Error;

/// One fast-index entry. `count` tracks live pairs with the same colors
/// (explicit init_pair calls can create duplicates); the index keeps one
/// representative so find_pair still hits after that pair is freed.
const IndexEntry = struct {
    pair: PairNum,
    count: u32,
};

/// One slot of LRU metadata, parallel to `ColorTable.pairs` (C colorpair_t
/// mode/prev/next).
const Node = struct {
    mode: Mode = .free,
    prev: PairNum = 0,
    next: PairNum = 0,
};

/// Allocator for extended color pairs over a borrowed `ColorTable`.
/// The table owner stays responsible for the table's lifetime.
pub const PairAlloc = struct {
    allocator: std.mem.Allocator,
    /// Narrow pair storage (C SCREEN _color_pairs).
    table: *color.ColorTable,
    /// Fast index: colors -> pair number (C _ordered_pairs).
    index: std.AutoHashMapUnmanaged(PairKey, IndexEntry) = .{},
    /// LRU metadata; node 0 is the pinned head.
    nodes: []Node = &.{},
    /// Number of initialized non-zero pairs (C _pairs_used).
    pairs_used: u32 = 0,
    /// Last pair handed out by the gap scan (C _recent_pair).
    recent_pair: PairNum = 0,

    pub fn init(allocator: std.mem.Allocator, table: *color.ColorTable) PairAlloc {
        return .{ .allocator = allocator, .table = table };
    }

    pub fn deinit(self: *PairAlloc) void {
        self.index.deinit(self.allocator);
        self.allocator.free(self.nodes);
        self.index = .{};
        self.nodes = &.{};
        self.pairs_used = 0;
        self.recent_pair = 0;
    }

    /// C find_pair: the pair carrying these colors, or null.
    pub fn findPair(self: *const PairAlloc, fg: color_t, bg: color_t) ?PairNum {
        if (!self.table.coloron) return null;
        const entry = self.index.get(.{ .fg = fg, .bg = bg }) orelse return null;
        return entry.pair;
    }

    /// C alloc_pair: reuse the pair for these colors, else take the next free
    /// slot, else reuse the oldest pair.
    pub fn allocPair(self: *PairAlloc, fg: color_t, bg: color_t) PairError!PairNum {
        if (!self.table.coloron) return error.NotStarted;
        if (self.findPair(fg, bg)) |pair| return pair;
        try self.sync();

        const limit = self.table.pair_limit;
        var pair: PairNum = 0;
        if (self.pairs_used + 1 < limit) {
            var found = false;
            const hint = self.recent_pair;
            const pair_alloc: PairNum = @intCast(self.table.pairs.len);

            pair = hint + 1;
            while (pair < pair_alloc) : (pair += 1) {
                if (self.nodes[pair].mode == .free) {
                    found = true;
                    break;
                }
            }
            if (!found and pair_alloc < limit) {
                pair = pair_alloc;
                try self.table.reservePairs(pair);
                try self.sync();
                found = true;
            }
            if (!found) {
                pair = 1;
                while (pair <= hint) : (pair += 1) {
                    if (self.nodes[pair].mode == .free) {
                        found = true;
                        break;
                    }
                }
            }
            if (!found) return error.NoAvailablePair;
            self.recent_pair = pair;
        } else {
            // Full table: reuse the oldest pair; pair 0 stays the head.
            pair = self.nodes[0].prev;
            if (pair == 0) return error.NoAvailablePair;
        }

        try self.initPair(pair, fg, bg);
        return pair;
    }

    /// C free_pair: unlink a used pair, drop it from the index and mark it
    /// free. Pair 0 is never freed.
    pub fn freePair(self: *PairAlloc, pair: PairNum) PairError!void {
        if (!self.table.coloron) return error.NotStarted;
        if (pair >= self.table.pair_limit) return error.OutOfBounds;
        if (pair == 0) return error.PairZeroPinned;
        if (pair >= self.table.pairs.len) return error.OutOfBounds;
        if (pair >= self.nodes.len or self.nodes[pair].mode == .free) {
            return error.PairNotAllocated;
        }

        const old = self.table.pairs[pair];
        self.delink(pair);
        self.unindexPair(pair, .{ .fg = old.fg, .bg = old.bg });
        self.nodes[pair] = .{};
        self.pairs_used -= 1;
    }

    /// C _nc_init_pair: write the colors into the narrow table, keep the fast
    /// index in step and move the pair to the LRU front. Pair 0 is pinned: its
    /// colors are stored but it is never linked or indexed.
    pub fn initPair(self: *PairAlloc, pair: PairNum, fg: color_t, bg: color_t) PairError!void {
        if (!self.table.coloron) return error.NotStarted;
        if (pair >= self.table.pair_limit) return error.OutOfBounds;
        if (!self.validColor(fg) or !self.validColor(bg)) return error.OutOfBounds;
        try self.table.reservePairs(pair);
        try self.sync();
        try self.index.ensureUnusedCapacity(self.allocator, 1);

        const key = PairKey{ .fg = fg, .bg = bg };
        if (self.nodes[pair].mode != .free) {
            const old = self.table.pairs[pair];
            if (old.fg != fg or old.bg != bg) {
                self.indexPair(pair, key);
                self.unindexPair(pair, .{ .fg = old.fg, .bg = old.bg });
            }
            self.delink(pair);
        } else {
            self.indexPair(pair, key);
        }
        self.table.pairs[pair] = .{ .fg = fg, .bg = bg };
        self.markUsed(pair);
    }

    /// The least recently used pair (C `_color_pairs[0].prev`), or null.
    pub fn oldestPair(self: *const PairAlloc) ?PairNum {
        if (self.nodes.len == 0) return null;
        const pair = self.nodes[0].prev;
        return if (pair == 0) null else pair;
    }

    /// Match the LRU metadata to the current pair table and seed the pinned
    /// head on first use.
    fn sync(self: *PairAlloc) !void {
        if (self.table.pairs.len == 0) return;
        try self.ensureNodes(self.table.pairs.len - 1);
        if (self.nodes[0].mode == .free) self.nodes[0] = .{ .mode = .keep };
    }

    fn ensureNodes(self: *PairAlloc, index: usize) !void {
        if (index < self.nodes.len) return;
        var have: usize = if (self.nodes.len == 0) 1 else self.nodes.len;
        while (have <= index) have *= 2;
        const next = try self.allocator.alloc(Node, have);
        @memset(next, Node{});
        @memcpy(next[0..self.nodes.len], self.nodes);
        self.allocator.free(self.nodes);
        self.nodes = next;
    }

    fn validColor(self: *const PairAlloc, c: color_t) bool {
        // -1 (the terminal default) is a valid pair component, matching
        // ColorTable.validPairColor.
        if (c == color.default_color) return true;
        if (c < 0) return false;
        return @as(u32, @intCast(c)) < self.table.color_count;
    }

    /// Record `pair` under `key`. Capacity is reserved by the caller.
    fn indexPair(self: *PairAlloc, pair: PairNum, key: PairKey) void {
        if (pair == 0) return;
        const gop = self.index.getOrPutAssumeCapacity(key);
        if (gop.found_existing) {
            gop.value_ptr.count += 1;
        } else {
            gop.value_ptr.* = .{ .pair = pair, .count = 1 };
        }
    }

    /// Drop one live reference to `key` held by `pair`, moving the index
    /// representative when it was the freed pair.
    fn unindexPair(self: *PairAlloc, pair: PairNum, key: PairKey) void {
        if (pair == 0) return;
        const entry = self.index.getPtr(key) orelse return;
        std.debug.assert(entry.count > 0);
        entry.count -= 1;
        if (entry.count == 0) {
            _ = self.index.remove(key);
        } else if (entry.pair == pair) {
            entry.pair = self.findLivePair(key, pair) orelse 0;
            if (entry.pair == 0) _ = self.index.remove(key);
        }
    }

    /// Another in-use pair carrying `key`, ignoring `except`, so the index
    /// stays complete while duplicate colors exist.
    fn findLivePair(self: *const PairAlloc, key: PairKey, except: PairNum) ?PairNum {
        var pair: PairNum = 1;
        const scan_len = @min(self.nodes.len, self.table.pairs.len);
        while (pair < scan_len) : (pair += 1) {
            if (pair == except or self.nodes[pair].mode == .free) continue;
            const cp = self.table.pairs[pair];
            if (cp.fg == key.fg and cp.bg == key.bg) return pair;
        }
        return null;
    }

    /// Link at the front of the LRU list, just after the pinned head.
    fn linkFront(self: *PairAlloc, pair: PairNum) void {
        if (pair == 0) return;
        const head = &self.nodes[0];
        if (head.next == pair) return;
        const node = &self.nodes[pair];
        node.next = head.next;
        self.nodes[node.next].prev = pair;
        node.prev = 0;
        head.next = pair;
    }

    fn delink(self: *PairAlloc, pair: PairNum) void {
        if (pair == 0) return;
        const node = self.nodes[pair];
        if (self.nodes[node.prev].next == pair and
            self.nodes[node.next].prev == pair)
        {
            self.nodes[node.prev].next = node.next;
            self.nodes[node.next].prev = node.prev;
        }
    }

    /// C _nc_set_color_pair: mark a slot in use and move it to the front.
    fn markUsed(self: *PairAlloc, pair: PairNum) void {
        self.nodes[0].mode = .keep;
        if (pair == 0) return;
        if (self.nodes[pair].mode == .free) self.pairs_used += 1;
        self.nodes[pair].mode = .init;
        self.linkFront(pair);
    }
};

/// The n-th distinct color combination for a table of `colors` colors.
fn keyFor(n: u32, colors: u32) PairKey {
    return .{ .fg = @intCast(n / colors), .bg = @intCast(n % colors) };
}

test "alloc dedupes identical colors and find hits and misses" {
    var table = color.ColorTable.init(std.testing.allocator);
    defer table.deinit();
    var pairs = PairAlloc.init(std.testing.allocator, &table);
    defer pairs.deinit();

    try std.testing.expectEqual(@as(?PairNum, null), pairs.findPair(1, 2));
    try std.testing.expectError(error.NotStarted, pairs.allocPair(1, 2));

    try table.startColor(16, 8);

    try std.testing.expectEqual(@as(?PairNum, null), pairs.findPair(1, 2));
    const first = try pairs.allocPair(1, 2);
    try std.testing.expectEqual(@as(PairNum, 1), first);
    try std.testing.expectEqual(@as(?PairNum, 1), pairs.findPair(1, 2));
    try std.testing.expectEqual(@as(?PairNum, null), pairs.findPair(2, 1));

    try std.testing.expectEqual(first, try pairs.allocPair(1, 2));
    try std.testing.expectEqual(@as(u32, 1), pairs.pairs_used);
    try std.testing.expectEqual(color.ColorPair{ .fg = 1, .bg = 2 }, table.pairs[1]);
}

test "free then alloc reuses the oldest non-zero pair" {
    var table = color.ColorTable.init(std.testing.allocator);
    defer table.deinit();
    var pairs = PairAlloc.init(std.testing.allocator, &table);
    defer pairs.deinit();

    try table.startColor(4, 4); // pair_limit 13: pairs 1..12 are usable

    var n: u32 = 0;
    while (n < 12) : (n += 1) {
        const key = keyFor(n, 4);
        _ = try pairs.allocPair(key.fg, key.bg);
    }
    try std.testing.expectEqual(@as(?PairNum, 1), pairs.oldestPair());

    try pairs.freePair(1);
    try std.testing.expectEqual(@as(?PairNum, 2), pairs.oldestPair());
    try std.testing.expectEqual(@as(u32, 11), pairs.pairs_used);
    const evicted = keyFor(0, 4);
    try std.testing.expectEqual(@as(?PairNum, null), pairs.findPair(evicted.fg, evicted.bg));

    const fresh = keyFor(12, 4);
    try std.testing.expectEqual(@as(PairNum, 1), try pairs.allocPair(fresh.fg, fresh.bg));
    try std.testing.expectEqual(@as(u32, 12), pairs.pairs_used);
}

test "pair 0 is never reused" {
    var table = color.ColorTable.init(std.testing.allocator);
    defer table.deinit();
    var pairs = PairAlloc.init(std.testing.allocator, &table);
    defer pairs.deinit();

    try table.startColor(4, 4);
    const seeded = color.ColorPair{ .fg = color.default_fg, .bg = color.default_bg };
    try std.testing.expectEqual(seeded, table.pairs[0]);

    var n: u32 = 0;
    while (n < 40) : (n += 1) {
        const key = keyFor(n % 16, 4);
        const pair = try pairs.allocPair(key.fg, key.bg);
        try std.testing.expect(pair != 0);
        try std.testing.expect(pair < table.pair_limit);
    }
    try std.testing.expectEqual(seeded, table.pairs[0]);
    try std.testing.expectEqual(@as(?PairNum, null), pairs.findPair(seeded.fg, seeded.bg));
}

test "allocation past a small limit reuses in LRU order" {
    var table = color.ColorTable.init(std.testing.allocator);
    defer table.deinit();
    var pairs = PairAlloc.init(std.testing.allocator, &table);
    defer pairs.deinit();

    try table.startColor(4, 4);

    var n: u32 = 0;
    while (n < 12) : (n += 1) {
        const key = keyFor(n, 4);
        try std.testing.expectEqual(n + 1, try pairs.allocPair(key.fg, key.bg));
    }

    var expected: PairNum = 1;
    while (n < 24) : (n += 1) {
        const key = keyFor(n % 16, 4);
        try std.testing.expectEqual(expected, try pairs.allocPair(key.fg, key.bg));
        expected = if (expected == table.pair_limit - 1) 1 else expected + 1;
        try std.testing.expectEqual(@as(?PairNum, expected), pairs.oldestPair());
    }
}

test "free pair rejects pair zero unused and out of range pairs" {
    var table = color.ColorTable.init(std.testing.allocator);
    defer table.deinit();
    var pairs = PairAlloc.init(std.testing.allocator, &table);
    defer pairs.deinit();

    try std.testing.expectError(error.NotStarted, pairs.freePair(0));
    try table.startColor(4, 4);

    const pair = try pairs.allocPair(0, 0);
    try std.testing.expectError(error.PairZeroPinned, pairs.freePair(0));
    try std.testing.expectError(error.PairNotAllocated, pairs.freePair(2));
    try std.testing.expectError(error.OutOfBounds, pairs.freePair(table.pair_limit));

    try pairs.freePair(pair);
    try std.testing.expectEqual(@as(u32, 0), pairs.pairs_used);
    try std.testing.expectEqual(@as(?PairNum, null), pairs.oldestPair());
}

test "duplicate colors stay findable until the last one is freed" {
    var table = color.ColorTable.init(std.testing.allocator);
    defer table.deinit();
    var pairs = PairAlloc.init(std.testing.allocator, &table);
    defer pairs.deinit();

    try table.startColor(4, 4);
    try pairs.initPair(1, 2, 3);
    try pairs.initPair(2, 2, 3);
    try std.testing.expectEqual(@as(?PairNum, 1), pairs.findPair(2, 3));

    try pairs.freePair(1);
    try std.testing.expectEqual(@as(?PairNum, 2), pairs.findPair(2, 3));
    try pairs.freePair(2);
    try std.testing.expectEqual(@as(?PairNum, null), pairs.findPair(2, 3));
}

test "deinit releases the index and lru nodes" {
    var table = color.ColorTable.init(std.testing.allocator);
    defer table.deinit();
    var pairs = PairAlloc.init(std.testing.allocator, &table);

    try table.startColor(4, 4);
    _ = try pairs.allocPair(0, 0);
    _ = try pairs.allocPair(1, 1);
    pairs.deinit();

    try std.testing.expectEqual(@as(usize, 0), pairs.nodes.len);
    try std.testing.expectEqual(@as(usize, 0), pairs.index.count());
    try std.testing.expectEqual(@as(u32, 0), pairs.pairs_used);
    // std.testing.allocator fails the run if the map or nodes leaked.
}

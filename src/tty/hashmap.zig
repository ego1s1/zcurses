//! Exact-match scroll optimization (`_nc_hash_map`).
//!
//! The file keeps its C name. In ncurses 6.4 `ncurses/tty/hashmap.c`,
//! `_nc_hash_map` fills the virtual screen's old-line mapping before
//! `_nc_scroll_optimize` (merged here as `hardscroll.zig`) turns it into
//! physical scroll operations. The C algorithm is a modified Heckel match:
//! lines whose hashes are unique in both screens are anchors, hunks grow
//! around them while an approximate repaint cost says a move pays off, and
//! hunks that move too far for their size are pruned.
//!
//! This port keeps the C shape but makes every decision exact. A stable hash
//! over a row's cells (attribute word, extended color and every wide
//! character slot) is computed in this file and used only as a filter: a
//! candidate pair is accepted only after both rows compare equal cell for
//! cell, so a hash collision can lose a match but never pair two different
//! lines. Hunk growth uses the C limits but confirms each line exactly
//! instead of estimating a repaint cost, and a final monotonic filter drops
//! crossings. The surviving mapping is a partial order-preserving injection,
//! which the two-pass plan in `hardscroll.zig` realizes exactly.
//!
//! `Matcher.buildPlan` returns a `hardscroll.Op` plan ready for
//! `hardscroll.executePlan`. It derives the plan through the merged
//! `hardscroll.buildPlan` itself: a temporary row view aliases newscr's text
//! with the matched old indices, so the two-pass extraction is not
//! duplicated. When no hunk survives, the merged `hardscroll.buildPlan` runs
//! on newscr's tracked `oldindex` instead, which is exactly the
//! hardscroll-only plan.

const std = @import("std");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");
const hardscroll = @import("hardscroll.zig");
const putchar = @import("putchar.zig");
const scrolln = @import("scrolln.zig");

/// C `_NEWINDEX`: a new-screen row with no matching old-screen row.
const NEWINDEX: i32 = line.NEWINDEX;

/// A scroll plan in the merged `hardscroll` shape.
pub const Plan = []hardscroll.Op;

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

fn hashValue(h: u64, value: u64) u64 {
    return (h ^ value) *% fnv_prime;
}

fn hashSigned(h: u64, value: i32) u64 {
    return hashValue(h, @as(u64, @bitCast(@as(i64, value))));
}

/// Stable FNV-1a style hash over one row of cells. Equal rows always hash
/// equal; different rows may collide, which the exact comparison handles.
pub fn hashLine(text: []const cell.NCURSES_CH_T) u64 {
    var h: u64 = fnv_offset;
    for (text) |ch| {
        h = hashValue(h, ch.attr);
        h = hashSigned(h, ch.ext_color);
        for (ch.chars) |wide| h = hashSigned(h, wide);
    }
    return h;
}

/// Exact row equality across two windows, reusing the merged C `CharEq`.
fn linesEqual(
    curscr: *const window.Window,
    newscr: *const window.Window,
    old_row: usize,
    new_row: usize,
) bool {
    const old_text = curscr.line[old_row].text;
    const new_text = newscr.line[new_row].text;
    if (old_text.len != new_text.len) return false;
    for (old_text, new_text) |old_cell, new_cell| {
        if (!putchar.charEqual(old_cell, new_cell)) return false;
    }
    return true;
}

fn countHash(hashes: []const u64, value: u64) usize {
    var count: usize = 0;
    for (hashes) |h| {
        if (h == value) count += 1;
    }
    return count;
}

/// The index of the only line hashing to `value`, or null when absent or
/// repeated.
fn uniqueHash(hashes: []const u64, value: u64) ?usize {
    var found: ?usize = null;
    for (hashes, 0..) |h, i| {
        if (h != value) continue;
        if (found != null) return null;
        found = i;
    }
    return found;
}

/// Reusable scratch for the exact-match search, mirroring the arrays C keeps
/// on SCREEN (`oldhash`, `newhash` and `_oldnum_list`). Allocated once and
/// reused while the screen size does not grow.
pub const Matcher = struct {
    allocator: std.mem.Allocator,
    old_hash: []u64 = &.{},
    new_hash: []u64 = &.{},
    /// oldnum[i]: curscr row that will be moved to new row i, or NEWINDEX.
    oldnum: []i32 = &.{},
    /// Row views used to hand the mapping to `hardscroll.buildPlan`.
    rows: []line.Ldat = &.{},
    capacity: usize = 0,
    lines: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Matcher {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Matcher) void {
        const allocator = self.allocator;
        if (self.capacity != 0) {
            allocator.free(self.old_hash);
            allocator.free(self.new_hash);
            allocator.free(self.oldnum);
            allocator.free(self.rows);
        }
        self.* = .{ .allocator = allocator };
    }

    fn ensure(self: *Matcher, lines: usize) std.mem.Allocator.Error!void {
        if (lines <= self.capacity) return;
        const allocator = self.allocator;

        const old_hash = try allocator.alloc(u64, lines);
        errdefer allocator.free(old_hash);
        const new_hash = try allocator.alloc(u64, lines);
        errdefer allocator.free(new_hash);
        const oldnum = try allocator.alloc(i32, lines);
        errdefer allocator.free(oldnum);
        const rows = try allocator.alloc(line.Ldat, lines);
        errdefer allocator.free(rows);

        if (self.capacity != 0) {
            allocator.free(self.old_hash);
            allocator.free(self.new_hash);
            allocator.free(self.oldnum);
            allocator.free(self.rows);
        }
        self.old_hash = old_hash;
        self.new_hash = new_hash;
        self.oldnum = oldnum;
        self.rows = rows;
        self.capacity = lines;
    }

    fn slot(self: *Matcher, i: i32) *i32 {
        std.debug.assert(i >= 0);
        return &self.oldnum[@intCast(i)];
    }

    /// Build a scroll plan for curscr -> newscr. Uses exact line matches when
    /// at least one hunk survives, otherwise the merged hardscroll plan from
    /// newscr's oldindex. `storage` must hold one op per newscr line.
    pub fn buildPlan(
        self: *Matcher,
        curscr: *const window.Window,
        newscr: *const window.Window,
        storage: []hardscroll.Op,
    ) std.mem.Allocator.Error!Plan {
        std.debug.assert(storage.len >= newscr.height());
        if (curscr.height() != newscr.height() or newscr.height() == 0) {
            return hardscroll.buildPlan(newscr, storage);
        }

        try self.ensure(newscr.height());
        self.lines = newscr.height();
        self.match(curscr, newscr);

        for (self.oldnum[0..self.lines]) |entry| {
            if (entry != NEWINDEX) return self.planFromMapping(newscr, storage);
        }
        return hardscroll.buildPlan(newscr, storage);
    }

    /// Hash both screens and fill `oldnum` with a conservative old-line
    /// mapping: unique exact pairs first, then hunk growth and pruning as in
    /// C hashmap.c, then an order filter.
    fn match(self: *Matcher, curscr: *const window.Window, newscr: *const window.Window) void {
        const lines = self.lines;
        for (0..lines) |i| {
            self.old_hash[i] = hashLine(curscr.line[i].text);
            self.new_hash[i] = hashLine(newscr.line[i].text);
        }
        @memset(self.oldnum[0..lines], NEWINDEX);

        const old_hashes = self.old_hash[0..lines];
        const new_hashes = self.new_hash[0..lines];

        // C hashmap.c 374-381: anchor hash values unique in both screens.
        // Offset zero is skipped, as in C, so it does not block hunk growth.
        for (0..lines) |i| {
            const h = new_hashes[i];
            const old_index = uniqueHash(old_hashes, h) orelse continue;
            if (old_index == i) continue;
            if (countHash(new_hashes, h) != 1) continue;
            if (!linesEqual(curscr, newscr, old_index, i)) continue;
            self.oldnum[i] = @intCast(old_index);
        }

        self.growHunks(curscr, newscr);
        self.prune();
        self.growHunks(curscr, newscr);
        self.keepOrder();
    }

    /// C `grow_hunks`: extend anchored hunks backward and forward under the
    /// per-hunk limits, confirming every line exactly. A candidate is taken
    /// only when its slot is still unmatched, so a hunk never overwrites one.
    fn growHunks(self: *Matcher, curscr: *const window.Window, newscr: *const window.Window) void {
        const lines: i32 = @intCast(self.lines);
        var back_limit: i32 = 0;
        var back_ref_limit: i32 = 0;

        var i: i32 = 0;
        while (i < lines and self.slot(i).* == NEWINDEX) i += 1;
        while (i < lines) {
            const start = i;
            const shift = self.slot(i).* - i;

            i = start + 1;
            while (i < lines and self.slot(i).* != NEWINDEX and
                self.slot(i).* - i == shift) i += 1;
            const end = i;
            while (i < lines and self.slot(i).* == NEWINDEX) i += 1;

            var forward_limit = i;
            const forward_ref_limit: i32 =
                if (i >= lines or self.slot(i).* >= i) i else self.slot(i).*;

            i = start - 1;
            if (shift < 0) back_limit = back_ref_limit + (-shift);
            while (i >= back_limit) {
                const old_i = i + shift;
                if (old_i < 0 or old_i >= lines) break;
                if (self.slot(i).* != NEWINDEX) break;
                if (self.new_hash[@intCast(i)] != self.old_hash[@intCast(old_i)]) break;
                if (!linesEqual(curscr, newscr, @intCast(old_i), @intCast(i))) break;
                self.slot(i).* = old_i;
                i -= 1;
            }

            i = end;
            if (shift > 0) forward_limit = forward_ref_limit - shift;
            while (i < forward_limit) {
                const old_i = i + shift;
                if (old_i < 0 or old_i >= lines) break;
                if (self.slot(i).* != NEWINDEX) break;
                if (self.new_hash[@intCast(i)] != self.old_hash[@intCast(old_i)]) break;
                if (!linesEqual(curscr, newscr, @intCast(old_i), @intCast(i))) break;
                self.slot(i).* = old_i;
                i += 1;
            }

            back_limit = i;
            back_ref_limit = i;
            if (shift > 0) back_ref_limit += shift;
        }
    }

    /// C hashmap.c 391-412: drop hunks that are shorter than three lines or
    /// move farther than their size (plus a small slack) can justify.
    fn prune(self: *Matcher) void {
        const lines: i32 = @intCast(self.lines);
        var i: i32 = 0;
        while (i < lines) {
            while (i < lines and self.slot(i).* == NEWINDEX) i += 1;
            if (i >= lines) break;
            const start = i;
            const shift = self.slot(i).* - i;
            i += 1;
            while (i < lines and self.slot(i).* != NEWINDEX and
                self.slot(i).* - i == shift) i += 1;
            const size = i - start;
            const abs_shift = if (shift < 0) -shift else shift;
            if (size < 3 or size + @min(@divTrunc(size, 8), 2) < abs_shift) {
                var j = start;
                while (j < i) : (j += 1) self.slot(j).* = NEWINDEX;
            }
        }
    }

    /// Keep the mapping strictly increasing in new-line order. A crossing
    /// pair cannot be realized by line scrolls without destroying a line the
    /// other pair needs, so the later entry is dropped. This also removes any
    /// duplicate old index the hunk growth could have produced.
    fn keepOrder(self: *Matcher) void {
        var highest: i32 = -1;
        for (self.oldnum[0..self.lines]) |*entry| {
            if (entry.* == NEWINDEX) continue;
            if (entry.* <= highest) {
                entry.* = NEWINDEX;
            } else {
                highest = entry.*;
            }
        }
    }

    /// Turn the mapping into a scroll plan through the merged two-pass
    /// `hardscroll.buildPlan`. `buildPlan` reads only `maxy` and each row's
    /// `oldindex`, so the temporary window aliases newscr's rows with the
    /// matched indices; its text is never written or freed.
    fn planFromMapping(self: *Matcher, newscr: *const window.Window, storage: []hardscroll.Op) Plan {
        for (0..self.lines) |i| {
            self.rows[i] = newscr.line[i];
            self.rows[i].oldindex = @intCast(self.oldnum[i]);
        }
        const view: window.Window = .{
            .maxy = @intCast(self.lines - 1),
            .maxx = newscr.maxx,
            .ownership = .owned,
            .line = self.rows[0..self.lines],
        };
        return hardscroll.buildPlan(&view, storage);
    }
};

const testing = std.testing;

fn charRow(win: *window.Window, y: usize, ch: u8) void {
    var c = line.blankCell();
    c.chars[0] = ch;
    for (0..win.width()) |x| win.setCell(y, x, c) catch unreachable;
}

fn setRows(win: *window.Window, text: []const u8) void {
    for (text, 0..) |ch, y| charRow(win, y, ch);
}

fn setOldindex(win: *window.Window, indices: []const line.NCURSES_SIZE_T) void {
    for (indices, 0..) |value, y| win.line[y].oldindex = value;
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

const test_caps: scrolln.Caps = .{
    .scroll_forward = "<IND>",
    .scroll_reverse = "<RI>",
    .parm_index = "<SI%p1%d>",
    .parm_rindex = "<RI%p1%d>",
};

/// Execute `plan` on a fresh copy of `base` and return the scroll op count
/// plus the number of rows that still differ from `target` afterwards.
fn runPlan(
    base: *const window.Window,
    target: *const window.Window,
    plan: []const hardscroll.Op,
    writer: *std.Io.Writer,
) !usize {
    const copy = try window.create(testing.allocator, base.height(), base.width(), 0, 0, 0);
    defer window.destroy(copy, testing.allocator);
    for (0..copy.height()) |y| {
        for (0..copy.width()) |x| try copy.setCell(y, x, try base.getCell(y, x));
        copy.line[y].oldindex = base.line[y].oldindex;
    }

    var em = testEmitter(writer, @intCast(copy.height()), @intCast(copy.width()));
    try hardscroll.executePlan(plan, &em, copy, test_caps);

    var repaint: usize = 0;
    for (0..copy.height()) |y| {
        var same = true;
        for (0..copy.width()) |x| {
            if (!putchar.charEqual(try copy.getCell(y, x), try target.getCell(y, x))) {
                same = false;
                break;
            }
        }
        if (!same) repaint += 1;
    }
    return plan.len + repaint;
}

test "hashLine is stable and sees every cell field" {
    const a = [_]cell.NCURSES_CH_T{ line.blankCell(), line.blankCell() };
    const b = [_]cell.NCURSES_CH_T{ line.blankCell(), line.blankCell() };
    try testing.expectEqual(hashLine(&a), hashLine(&b));

    var changed_char = b;
    changed_char[0].chars[0] = 'x';
    var changed_attr = b;
    changed_attr[1].attr = 0x04000000;
    var changed_color = b;
    changed_color[0].ext_color = 9;
    var changed_wide = b;
    changed_wide[1].chars[2] = 0x4e2d;

    try testing.expect(hashLine(&a) != hashLine(&changed_char));
    try testing.expect(hashLine(&a) != hashLine(&changed_attr));
    try testing.expect(hashLine(&a) != hashLine(&changed_color));
    try testing.expect(hashLine(&a) != hashLine(&changed_wide));
}

test "a shifted block produces the recorded scroll call list" {
    const curscr = try window.create(testing.allocator, 6, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 6, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    setRows(curscr, "ABCDEF");
    setRows(newscr, "BCDEFG");
    setOldindex(newscr, &.{ 1, 2, 3, 4, 5, line.NEWINDEX });

    var matcher = Matcher.init(testing.allocator);
    defer matcher.deinit();
    var storage: [6]hardscroll.Op = undefined;
    const plan = try matcher.buildPlan(curscr, newscr, &storage);

    try testing.expectEqual(@as(usize, 1), plan.len);
    try testing.expectEqual(hardscroll.Op{ .n = 1, .top = 0, .bottom = 5 }, plan[0]);
}

test "a shifted block is recovered when oldindex is stale" {
    const curscr = try window.create(testing.allocator, 6, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 6, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    setRows(curscr, "ABCDEF");
    setRows(newscr, "XABCDE");
    setOldindex(newscr, &.{ 0, 1, 2, 3, 4, 5 });

    var matcher = Matcher.init(testing.allocator);
    defer matcher.deinit();
    var storage: [6]hardscroll.Op = undefined;
    const plan = try matcher.buildPlan(curscr, newscr, &storage);

    // X is new, A..E come from rows 0..4: one scroll down over the screen.
    try testing.expectEqual(@as(usize, 1), plan.len);
    try testing.expectEqual(hardscroll.Op{ .n = -1, .top = 0, .bottom = 5 }, plan[0]);

    var fallback_storage: [6]hardscroll.Op = undefined;
    const fallback = hardscroll.buildPlan(newscr, &fallback_storage);
    try testing.expectEqual(@as(usize, 0), fallback.len);
}

test "duplicate lines stay conservative" {
    const curscr = try window.create(testing.allocator, 4, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 4, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    var matcher = Matcher.init(testing.allocator);
    defer matcher.deinit();
    var storage: [4]hardscroll.Op = undefined;
    var fallback_storage: [4]hardscroll.Op = undefined;

    // Every row is ambiguous: no anchor survives, so the plan is the
    // hardscroll plan from oldindex.
    setRows(curscr, "ABAB");
    setRows(newscr, "BABA");
    setOldindex(newscr, &.{ 1, 2, 3, line.NEWINDEX });
    const plan = try matcher.buildPlan(curscr, newscr, &storage);
    const fallback = hardscroll.buildPlan(newscr, &fallback_storage);
    try testing.expectEqualSlices(hardscroll.Op, fallback, plan);

    // Crossed anchors: the C anchor at row 2 wants old row 3 while the A
    // anchor at row 3 wants old row 0. The second is a crossing, so it is
    // dropped and only the B,C block is scrolled.
    setRows(curscr, "ABBC");
    setRows(newscr, "BBCA");
    setOldindex(newscr, &.{ 0, 1, 2, 3 });
    const crossed = try matcher.buildPlan(curscr, newscr, &storage);
    try testing.expectEqual(@as(usize, 1), crossed.len);
    try testing.expectEqual(hardscroll.Op{ .n = 1, .top = 0, .bottom = 3 }, crossed[0]);
}

test "no usable matches returns the hardscroll plan unchanged" {
    const curscr = try window.create(testing.allocator, 4, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 4, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    setRows(curscr, "WXYZ");
    setRows(newscr, "ABCD");
    setOldindex(newscr, &.{ 2, 0, 3, 1 });

    var matcher = Matcher.init(testing.allocator);
    defer matcher.deinit();
    var storage: [4]hardscroll.Op = undefined;
    const plan = try matcher.buildPlan(curscr, newscr, &storage);

    var fallback_storage: [4]hardscroll.Op = undefined;
    const fallback = hardscroll.buildPlan(newscr, &fallback_storage);
    try testing.expect(fallback.len > 0);
    try testing.expectEqualSlices(hardscroll.Op, fallback, plan);
}

test "a stale two-hunk oldindex is beaten by one exact block" {
    const curscr = try window.create(testing.allocator, 6, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 6, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    setRows(curscr, "ABCDEF");
    setRows(newscr, "XYABCD");
    setOldindex(newscr, &.{ line.NEWINDEX, 0, 3, 4, 5, line.NEWINDEX });

    var matcher = Matcher.init(testing.allocator);
    defer matcher.deinit();
    var hash_storage: [6]hardscroll.Op = undefined;
    var fallback_storage: [6]hardscroll.Op = undefined;
    const hash_plan = try matcher.buildPlan(curscr, newscr, &hash_storage);
    const fallback_plan = hardscroll.buildPlan(newscr, &fallback_storage);

    // A..D are exactly old rows 0..3 sitting at new rows 2..5: one scroll.
    try testing.expectEqual(@as(usize, 1), hash_plan.len);
    try testing.expectEqual(hardscroll.Op{ .n = -2, .top = 0, .bottom = 5 }, hash_plan[0]);

    // The tracked oldindex has two hunks: up [2,5] then down [0,1].
    try testing.expectEqual(@as(usize, 2), fallback_plan.len);
    try testing.expectEqual(hardscroll.Op{ .n = 1, .top = 2, .bottom = 5 }, fallback_plan[0]);
    try testing.expectEqual(hardscroll.Op{ .n = -1, .top = 0, .bottom = 1 }, fallback_plan[1]);

    var hash_buffer: [64]u8 = undefined;
    var hash_writer = std.Io.Writer.fixed(&hash_buffer);
    var fallback_buffer: [64]u8 = undefined;
    var fallback_writer = std.Io.Writer.fixed(&fallback_buffer);
    const hash_work = try runPlan(curscr, newscr, hash_plan, &hash_writer);
    const fallback_work = try runPlan(curscr, newscr, fallback_plan, &fallback_writer);

    // At this head: hashmap 1 scroll op + 2 rows to repaint = 3 row work and
    // 11 output bytes; hardscroll 2 scroll ops + 6 rows to repaint = 8 row
    // work and 0 output bytes (both hunks fall back to a virtual scroll).
    try testing.expectEqual(@as(usize, 3), hash_work);
    try testing.expectEqual(@as(usize, 8), fallback_work);
    try testing.expect(hash_work <= fallback_work);
    try testing.expect(hash_plan.len <= fallback_plan.len);
    try testing.expectEqualStrings("\x1b[1;1H<RI2>", hash_writer.buffered());
    try testing.expectEqualStrings("", fallback_writer.buffered());
}

test "the matcher scratch grows with the screen" {
    var matcher = Matcher.init(testing.allocator);
    defer matcher.deinit();

    const small_a = try window.create(testing.allocator, 3, 3, 0, 0, 0);
    defer window.destroy(small_a, testing.allocator);
    const small_b = try window.create(testing.allocator, 3, 3, 0, 0, 0);
    defer window.destroy(small_b, testing.allocator);
    setRows(small_a, "ABC");
    setRows(small_b, "BCD");
    var small_storage: [3]hardscroll.Op = undefined;
    _ = try matcher.buildPlan(small_a, small_b, &small_storage);

    // Reusing the matcher on a larger screen frees and reallocates scratch.
    const big_a = try window.create(testing.allocator, 6, 3, 0, 0, 0);
    defer window.destroy(big_a, testing.allocator);
    const big_b = try window.create(testing.allocator, 6, 3, 0, 0, 0);
    defer window.destroy(big_b, testing.allocator);
    setRows(big_a, "ABCDEF");
    setRows(big_b, "BCDEFG");
    var big_storage: [6]hardscroll.Op = undefined;
    const plan = try matcher.buildPlan(big_a, big_b, &big_storage);
    try testing.expectEqual(@as(usize, 1), plan.len);
    try testing.expectEqual(hardscroll.Op{ .n = 1, .top = 0, .bottom = 5 }, plan[0]);
}

test "mismatched screen heights fall back to hardscroll" {
    const curscr = try window.create(testing.allocator, 3, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 4, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    setRows(curscr, "ABC");
    setRows(newscr, "ABCD");
    setOldindex(newscr, &.{ 1, 2, 3, line.NEWINDEX });

    var matcher = Matcher.init(testing.allocator);
    defer matcher.deinit();
    var storage: [4]hardscroll.Op = undefined;
    const plan = try matcher.buildPlan(curscr, newscr, &storage);

    var fallback_storage: [4]hardscroll.Op = undefined;
    const fallback = hardscroll.buildPlan(newscr, &fallback_storage);
    try testing.expectEqualSlices(hardscroll.Op, fallback, plan);
}

test "executed plans are never more row work than hardscroll alone" {
    const curscr = try window.create(testing.allocator, 6, 4, 0, 0, 0);
    defer window.destroy(curscr, testing.allocator);
    const newscr = try window.create(testing.allocator, 6, 4, 0, 0, 0);
    defer window.destroy(newscr, testing.allocator);

    setRows(curscr, "ABCDEF");
    setRows(newscr, "BCDEFG");
    setOldindex(newscr, &.{ 0, 1, 2, 3, 4, 5 });

    var matcher = Matcher.init(testing.allocator);
    defer matcher.deinit();
    var hash_storage: [6]hardscroll.Op = undefined;
    var fallback_storage: [6]hardscroll.Op = undefined;
    const hash_plan = try matcher.buildPlan(curscr, newscr, &hash_storage);
    const fallback_plan = hardscroll.buildPlan(newscr, &fallback_storage);

    var hash_buffer: [64]u8 = undefined;
    var hash_writer = std.Io.Writer.fixed(&hash_buffer);
    var fallback_buffer: [64]u8 = undefined;
    var fallback_writer = std.Io.Writer.fixed(&fallback_buffer);
    const hash_work = try runPlan(curscr, newscr, hash_plan, &hash_writer);
    const fallback_work = try runPlan(curscr, newscr, fallback_plan, &fallback_writer);

    // At this head: hashmap 1 scroll op + 1 row to repaint = 2 row work and
    // 11 output bytes; hardscroll 0 scroll ops + 6 rows to repaint = 6 row
    // work and 0 output bytes before the repaint.
    try testing.expectEqual(@as(usize, 1), hash_plan.len);
    try testing.expectEqual(@as(usize, 0), fallback_plan.len);
    try testing.expectEqual(@as(usize, 2), hash_work);
    try testing.expectEqual(@as(usize, 6), fallback_work);
    try testing.expect(hash_work <= fallback_work);
    try testing.expectEqualStrings("\x1b[6;1H<IND>", hash_writer.buffered());
    try testing.expectEqualStrings("", fallback_writer.buffered());
}

//! Cursor-motion cost model.
//!
//! Ports the cost sampling of `_nc_mvcur_init` from ncurses 6.4
//! `ncurses/tty/lib_mvcur.c` (lines 327-437) with the rewrite plan's
//! simplification for this slice: a capability costs the byte length of its
//! parameterized expansion, and `$<...>` padding is left to the merged `tputs`
//! instead of being priced. Costs are sampled once into `CostTable`.
//!
//! As in C, parameterized caps are sampled with argument 23 and
//! `cursor_address` with (23, 23), so the table does not depend on the move
//! being optimized. A missing capability costs `infinite`.

const std = @import("std");
const tt = @import("../tinfo/termtype.zig");
const tparm = @import("../tinfo/tparm.zig");
const setup_term = @import("../tinfo/setup.zig");
const db = @import("../tinfo/db.zig");

/// Cost of a capability the terminal does not have (C's `INFINITY`).
pub const infinite: u32 = std.math.maxInt(u32);

/// Largest expansion sampled, matching `OPT_SIZE` in lib_mvcur.c.
const max_expansion = 512;

/// Argument `_nc_mvcur_init` gives to parameterized capabilities.
pub const sample_param: i32 = 23;

pub const Error = tparm.Error;

/// The capability strings the motion optimizer can use.
///
/// Field names are terminfo short names. The caller resolves them from a
/// `Termtype` with `fromTermtype`, injecting the string indices (from the
/// generated caps table in the integrated build, or literals in tests), so
/// this module never imports the generated capability table.
pub const CapsView = struct {
    /// cursor_address (or cursor_mem_address, chosen by the caller).
    cup: ?[]const u8 = null,
    home: ?[]const u8 = null,
    cr: ?[]const u8 = null,
    ll: ?[]const u8 = null,
    cub1: ?[]const u8 = null,
    cuf1: ?[]const u8 = null,
    cud1: ?[]const u8 = null,
    cuu1: ?[]const u8 = null,
    cub: ?[]const u8 = null,
    cuf: ?[]const u8 = null,
    cud: ?[]const u8 = null,
    cuu: ?[]const u8 = null,
    hpa: ?[]const u8 = null,
    vpa: ?[]const u8 = null,

    /// Standard string-table indices for each capability. A null index
    /// leaves the capability absent.
    pub const Indices = struct {
        cup: ?usize = null,
        home: ?usize = null,
        cr: ?usize = null,
        ll: ?usize = null,
        cub1: ?usize = null,
        cuf1: ?usize = null,
        cud1: ?usize = null,
        cuu1: ?usize = null,
        cub: ?usize = null,
        cuf: ?usize = null,
        cud: ?usize = null,
        cuu: ?usize = null,
        hpa: ?usize = null,
        vpa: ?usize = null,
    };

    /// Resolve every indexed capability from `term`. Absent and cancelled
    /// strings stay absent, as `stringBytes` reports them.
    pub fn fromTermtype(term: *const tt.Termtype, indices: Indices) CapsView {
        return .{
            .cup = stringAt(term, indices.cup),
            .home = stringAt(term, indices.home),
            .cr = stringAt(term, indices.cr),
            .ll = stringAt(term, indices.ll),
            .cub1 = stringAt(term, indices.cub1),
            .cuf1 = stringAt(term, indices.cuf1),
            .cud1 = stringAt(term, indices.cud1),
            .cuu1 = stringAt(term, indices.cuu1),
            .cub = stringAt(term, indices.cub),
            .cuf = stringAt(term, indices.cuf),
            .cud = stringAt(term, indices.cud),
            .cuu = stringAt(term, indices.cuu),
            .hpa = stringAt(term, indices.hpa),
            .vpa = stringAt(term, indices.vpa),
        };
    }

    fn stringAt(term: *const tt.Termtype, index: ?usize) ?[]const u8 {
        const i = index orelse return null;
        std.debug.assert(i < tt.STRCOUNT);
        return term.stringBytes(i);
    }
};

/// Sampled costs, in transmitted bytes, for the movement capabilities.
///
/// Mirrors the `_cup_cost`, `_cr_cost`, `_home_cost`, `_ll_cost`, `_cub_cost`
/// family of `SCREEN` fields in lib_mvcur.c. Padding is not included; `tputs`
/// interprets it at output time.
pub const CostTable = struct {
    cup: u32 = infinite,
    home: u32 = infinite,
    cr: u32 = infinite,
    ll: u32 = infinite,
    cub1: u32 = infinite,
    cuf1: u32 = infinite,
    cud1: u32 = infinite,
    cuu1: u32 = infinite,
    cub: u32 = infinite,
    cuf: u32 = infinite,
    cud: u32 = infinite,
    cuu: u32 = infinite,
    hpa: u32 = infinite,
    vpa: u32 = infinite,

    /// Sample every capability once, with the arguments `_nc_mvcur_init` uses.
    pub fn fromCaps(caps: CapsView) Error!CostTable {
        return .{
            .cup = try sampled(caps.cup, &.{ sample_param, sample_param }),
            .home = try sampled(caps.home, &.{}),
            .cr = try sampled(caps.cr, &.{}),
            .ll = try sampled(caps.ll, &.{}),
            .cub1 = try sampled(caps.cub1, &.{}),
            .cuf1 = try sampled(caps.cuf1, &.{}),
            .cud1 = try sampled(caps.cud1, &.{}),
            .cuu1 = try sampled(caps.cuu1, &.{}),
            .cub = try sampled(caps.cub, &.{sample_param}),
            .cuf = try sampled(caps.cuf, &.{sample_param}),
            .cud = try sampled(caps.cud, &.{sample_param}),
            .cuu = try sampled(caps.cuu, &.{sample_param}),
            .hpa = try sampled(caps.hpa, &.{sample_param}),
            .vpa = try sampled(caps.vpa, &.{sample_param}),
        };
    }
};

fn sampled(cap: ?[]const u8, params: []const i32) Error!u32 {
    const text = cap orelse return infinite;
    return expansionCost(text, params);
}

/// Byte length of `cap` expanded with `params`, excluding `$<...>` padding
/// directives. This is `_nc_msec_cost` with `_char_padding` 1 and the padding
/// term dropped: tputs owns padding.
pub fn expansionCost(cap: []const u8, params: []const i32) Error!u32 {
    std.debug.assert(params.len <= tparm.max_params);

    var values: [tparm.max_params]tparm.Value = @splat(.{ .number = 0 });
    for (params, 0..) |param, i| values[i] = .{ .number = param };

    var buffer: [max_expansion]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try tparm.expand(&writer, cap, values[0..params.len]);
    return @intCast(emittedLength(writer.buffered()));
}

/// Count bytes tputs would transmit, skipping padding directives.
///
/// The recognition rules match `tputs`: `$<` starts padding only when a digit
/// or '.' follows and a '>' appears later in the string.
fn emittedLength(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '$' and i + 1 < text.len and text[i + 1] == '<') {
            const rest = text[i + 2 ..];
            if (rest.len > 0 and (isDigit(rest[0]) or rest[0] == '.') and
                std.mem.indexOfScalar(u8, rest, '>') != null)
            {
                i += 2 + std.mem.indexOfScalar(u8, rest, '>').? + 1;
                continue;
            }
            // Not padding: both bytes are literal output.
            count += 2;
            i += 2;
            continue;
        }
        count += 1;
        i += 1;
    }
    return count;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

const testing = std.testing;

test "cost is the expanded byte length, padding excluded" {
    try testing.expectEqual(@as(u32, 2), try expansionCost("A$<5>B", &.{}));
    try testing.expectEqual(@as(u32, 1), try expansionCost("%p1%d", &.{7}));
    try testing.expectEqual(@as(u32, 2), try expansionCost("%p1%d", &.{42}));
    // "\x1b[%i%p1%d;%p2%dH" with (1, 2) expands to "\x1b[2;3H".
    try testing.expectEqual(@as(u32, 6), try expansionCost("\x1b[%i%p1%d;%p2%dH", &.{ 1, 2 }));
    // A lone '$<' is literal output.
    try testing.expectEqual(@as(u32, 2), try expansionCost("$<", &.{}));
    try testing.expectEqual(@as(u32, 3), try expansionCost("$<x", &.{}));
}

test "absent indices leave capabilities absent" {
    var term: tt.Termtype = .{};
    term.strings[10] = .{ .value = "\x1b[%i%p1%d;%p2%dH" };

    const caps = CapsView.fromTermtype(&term, .{ .cup = 10 });
    try testing.expectEqualStrings("\x1b[%i%p1%d;%p2%dH", caps.cup.?);
    try testing.expectEqual(@as(?[]const u8, null), caps.home);

    const costs = try CostTable.fromCaps(caps);
    try testing.expectEqual(@as(u32, 8), costs.cup);
    try testing.expectEqual(infinite, costs.home);
}

/// Standard string indices for the capabilities this slice samples. The
/// integrated build injects these from the generated caps table instead.
const system_indices: CapsView.Indices = .{
    .cr = 2,
    .hpa = 8,
    .cup = 10,
    .cud1 = 11,
    .home = 12,
    .cub1 = 14,
    .cuf1 = 17,
    .ll = 18,
    .cuu1 = 19,
    .cud = 107,
    .cub = 111,
    .cuf = 112,
    .cuu = 114,
    .vpa = 127,
};

fn systemCaps(arena: std.mem.Allocator, name: []const u8) !CapsView {
    const term = try setup_term.setupTerm(arena, testing.io, .empty, name);
    return CapsView.fromTermtype(&term, system_indices);
}

/// True when a root in the usual terminfo search path has `name` in either
/// leaf layout. Lets the comparison test skip cleanly on runners without a
/// system database instead of aborting in the fallback entry.
fn systemEntryExists(allocator: std.mem.Allocator, name: []const u8) !bool {
    for ([_][]const u8{ "/usr/share/terminfo", "/lib/terminfo" }) |root| {
        const path = try db.entryPath(allocator, root, name);
        defer allocator.free(path);
        std.Io.Dir.cwd().access(testing.io, path, .{}) catch continue;
        return true;
    }
    return false;
}

test "xterm-256color costs match the system terminfo entry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (!try systemEntryExists(arena, "xterm-256color")) return error.SkipZigTest;

    const caps = try systemCaps(arena, "xterm-256color");

    // Pin the strings so the expected integers document the real entry.
    // \x1b[%i%p1%d;%p2%dH with (23, 23) is "\x1b[24;24H": eight bytes.
    try testing.expectEqualStrings("\x1b[%i%p1%d;%p2%dH", caps.cup.?);
    try testing.expectEqualStrings("\x1b[H", caps.home.?);
    try testing.expectEqualStrings("\x1b[%p1%dC", caps.cuf.?);
    try testing.expectEqualStrings("\x1b[%i%p1%dG", caps.hpa.?);
    try testing.expectEqualStrings("\x1b[%i%p1%dd", caps.vpa.?);

    const costs = try CostTable.fromCaps(caps);
    try testing.expectEqual(@as(u32, 8), costs.cup);
    try testing.expectEqual(@as(u32, 3), costs.home);
    try testing.expectEqual(@as(u32, 1), costs.cr);
    try testing.expectEqual(@as(u32, 1), costs.cub1);
    try testing.expectEqual(@as(u32, 1), costs.cud1);
    try testing.expectEqual(@as(u32, 3), costs.cuf1);
    try testing.expectEqual(@as(u32, 3), costs.cuu1);
    try testing.expectEqual(@as(u32, 5), costs.cub);
    try testing.expectEqual(@as(u32, 5), costs.cuf);
    try testing.expectEqual(@as(u32, 5), costs.cud);
    try testing.expectEqual(@as(u32, 5), costs.cuu);
    try testing.expectEqual(@as(u32, 5), costs.hpa);
    try testing.expectEqual(@as(u32, 5), costs.vpa);
}

test "vt100 padding is not priced" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const caps = try systemCaps(arena_state.allocator(), "vt100");
    // Some vt100 entries pad cup with $<5>; the byte cost is the same either
    // way because tputs interprets the delay at output time.
    try testing.expectEqual(@as(u32, 8), try expansionCost(caps.cup.?, &.{ sample_param, sample_param }));
    const costs = try CostTable.fromCaps(caps);
    try testing.expectEqual(@as(u32, 8), costs.cup);
}

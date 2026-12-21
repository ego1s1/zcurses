//! Termcap compatibility shim over a parsed terminfo entry.
//!
//! Ports the typed lookup side of ncurses 6.4 `ncurses/tinfo/lib_termcap.c`
//! (`tgetflag`, `tgetnum`, `tgetstr`) and the `tgoto` entry point from
//! `ncurses/tinfo/lib_tgoto.c` on top of the merged `Termtype` reader. Values
//! are returned as Zig optionals instead of C's zero/-1 sentinels: null means
//! the capability is unknown, absent or cancelled.
//!
//! The hashed Berkeley DB backend (`make_hash.c`), the capability hash tables
//! (`comp_hash.c`/`MKcaptab.sh`) and the termcap source database parser
//! (`read_termcap.c`) are dropped by design, per the PR-019 decision in
//! `ZIG-REWRITE-PLAN.md`: compiled entries stay byte compatible with the
//! system terminfo format and the merged reader/db modules already cover
//! them. There is no runtime termcap file or hashed database search here.
//!
//! Termcap names are bound to `Termtype` slots through an injected `IndexMap`.
//! `standardMap()` merges the ncurses `Caps`/`Caps-ncurses` tables at comptime
//! (terminfo name, termcap code, type, index and `_nc_captoinfo` mode), so
//! callers can opt into the system naming without a runtime database while
//! tests inject their own small tables.

const std = @import("std");
const tt = @import("termtype.zig");
const tputs = @import("tputs.zig");

pub const Termtype = tt.Termtype;

/// Standard capability classification, matching the `Caps` type column.
pub const CapKind = enum { boolean, number, string };

/// One termcap name bound to a slot in a `Termtype`.
pub const Binding = struct {
    /// Termcap code, e.g. "cm" (`Caps` column 4).
    termcap: []const u8,
    /// Terminfo short name, e.g. "cup" (`Caps` column 2).
    name: []const u8,
    kind: CapKind,
    /// Slot inside the matching `Termtype` array.
    index: u16,
    /// `_nc_captoinfo` mode from `MKparametrized.sh`: 1 translates `%`
    /// directives and padding, 0 only padding, -1 neither (acs_* strings
    /// and label_format).
    parameterized: i8 = 0,
};

/// A termcap name that translates to another name, or is ignored when `to`
/// is null. Mirrors the `capalias` lines of `Caps-ncurses`.
pub const Alias = struct {
    from: []const u8,
    to: ?[]const u8,
};

/// Injected termcap naming: bindings plus optional aliases.
pub const IndexMap = struct {
    bindings: []const Binding,
    aliases: []const Alias = &.{},
};

const max_bindings = 600;
const max_aliases = 64;

const Data = struct {
    bindings: [max_bindings]Binding = undefined,
    binding_count: usize = 0,
    aliases: [max_aliases]Alias = undefined,
    alias_count: usize = 0,
    bool_names: [tt.BOOLCOUNT][]const u8 = @splat(""),
    num_names: [tt.NUMCOUNT][]const u8 = @splat(""),
    str_names: [tt.STRCOUNT][]const u8 = @splat(""),
};

const caps_sources = .{
    @embedFile("../gen/caps/Caps"),
    @embedFile("../gen/caps/Caps-ncurses"),
};

fn hasParameterMarker(line: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < line.len) : (i += 1) {
        if (line[i] == '#' and line[i + 1] >= '0' and line[i + 1] <= '9') return true;
    }
    return false;
}

fn buildData() Data {
    @setEvalBranchQuota(2_000_000);
    var merged: Data = .{};
    var counts = [3]u16{ 0, 0, 0 };

    inline for (caps_sources) |source| {
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;

            var fields = std.mem.tokenizeAny(u8, line, " \t\r");
            const first = fields.next() orelse continue;

            if (std.mem.eql(u8, first, "capalias")) {
                const from = fields.next() orelse continue;
                const to = fields.next() orelse continue;
                if (merged.alias_count >= max_aliases) @compileError("too many termcap aliases");
                merged.aliases[merged.alias_count] = .{
                    .from = from,
                    .to = if (std.mem.eql(u8, to, "IGNORE")) null else to,
                };
                merged.alias_count += 1;
                continue;
            }
            if (std.mem.eql(u8, first, "infoalias") or
                std.mem.eql(u8, first, "used_by") or
                std.mem.eql(u8, first, "userdef"))
            {
                continue;
            }

            const short = fields.next() orelse continue;
            const type_name = fields.next() orelse continue;
            const kind: CapKind = if (std.mem.eql(u8, type_name, "bool"))
                .boolean
            else if (std.mem.eql(u8, type_name, "num"))
                .number
            else if (std.mem.eql(u8, type_name, "str"))
                .string
            else
                continue;
            const termcap = fields.next() orelse continue;

            const slot = &counts[@backingInt(kind)];
            const index = slot.*;
            slot.* += 1;

            switch (kind) {
                .boolean => {
                    if (index >= tt.BOOLCOUNT) @compileError("Caps has more booleans than termtype.zig");
                    merged.bool_names[index] = short;
                },
                .number => {
                    if (index >= tt.NUMCOUNT) @compileError("Caps has more numbers than termtype.zig");
                    merged.num_names[index] = short;
                },
                .string => {
                    if (index >= tt.STRCOUNT) @compileError("Caps has more strings than termtype.zig");
                    merged.str_names[index] = short;
                },
            }

            if (std.mem.eql(u8, termcap, "-")) continue;
            if (merged.binding_count >= max_bindings) @compileError("too many termcap bindings");
            var parameterized: i8 = 0;
            if (kind == .string) {
                parameterized = if (hasParameterMarker(line)) 1 else 0;
                if (std.mem.startsWith(u8, first, "acs_") or
                    std.mem.eql(u8, first, "label_format"))
                {
                    parameterized = -1;
                }
            }
            merged.bindings[merged.binding_count] = .{
                .termcap = termcap,
                .name = short,
                .kind = kind,
                .index = index,
                .parameterized = parameterized,
            };
            merged.binding_count += 1;
        }
    }

    if (counts[0] != tt.BOOLCOUNT or counts[1] != tt.NUMCOUNT or
        counts[2] != tt.STRCOUNT)
    {
        @compileError("Caps counts drifted from termtype.zig");
    }
    return merged;
}

const data = buildData();

/// All termcap names merged from `Caps` and `Caps-ncurses`, in source order.
/// Duplicate codes keep every row; lookups take the last one, like
/// `_nc_find_entry`.
pub const standard_bindings: []const Binding = data.bindings[0..data.binding_count];

/// `capalias` rows merged from `Caps-ncurses`.
pub const standard_aliases: []const Alias = data.aliases[0..data.alias_count];

/// The standard `Caps` naming as an injected map.
pub fn standardMap() IndexMap {
    return .{ .bindings = standard_bindings, .aliases = standard_aliases };
}

/// Terminfo short name for a standard capability slot, if the merged table
/// defines one.
pub fn capName(kind: CapKind, index: u16) ?[]const u8 {
    const name = switch (kind) {
        .boolean => if (index < tt.BOOLCOUNT) data.bool_names[index] else return null,
        .number => if (index < tt.NUMCOUNT) data.num_names[index] else return null,
        .string => if (index < tt.STRCOUNT) data.str_names[index] else return null,
    };
    return if (name.len == 0) null else name;
}

/// Follow `capalias` rows until a known termcap name is reached.
fn canonicalName(map: IndexMap, name_in: []const u8) ?[]const u8 {
    var name = name_in;
    var hops: usize = 0;
    while (hops < 8) : (hops += 1) {
        for (map.bindings) |binding| {
            if (std.mem.eql(u8, binding.termcap, name)) return name;
        }
        var next: ?[]const u8 = null;
        var aliased = false;
        for (map.aliases) |alias| {
            if (std.mem.eql(u8, alias.from, name)) {
                aliased = true;
                next = alias.to;
            }
        }
        if (!aliased) return null;
        name = next orelse return null;
    }
    return null;
}

/// Last binding for `name` regardless of type, after alias resolution.
pub fn lookupIn(map: IndexMap, name: []const u8) ?Binding {
    const canonical = canonicalName(map, name) orelse return null;
    var found: ?Binding = null;
    for (map.bindings) |binding| {
        if (std.mem.eql(u8, binding.termcap, canonical)) found = binding;
    }
    return found;
}

/// Last binding for `name` with the requested type, after alias resolution.
pub fn lookupTypedIn(map: IndexMap, name: []const u8, kind: CapKind) ?Binding {
    const canonical = canonicalName(map, name) orelse return null;
    var found: ?Binding = null;
    for (map.bindings) |binding| {
        if (binding.kind == kind and std.mem.eql(u8, binding.termcap, canonical)) {
            found = binding;
        }
    }
    return found;
}

/// `lookupIn` against the standard merged naming.
pub fn lookup(name: []const u8) ?Binding {
    return lookupIn(standardMap(), name);
}

/// `lookupTypedIn` against the standard merged naming.
pub fn lookupTyped(name: []const u8, kind: CapKind) ?Binding {
    return lookupTypedIn(standardMap(), name, kind);
}

/// A terminfo entry read through termcap names.
pub const Termcap = struct {
    term: *const Termtype,
    map: IndexMap,

    pub fn init(term: *const Termtype, map: IndexMap) Termcap {
        return .{ .term = term, .map = map };
    }

    pub fn initStandard(term: *const Termtype) Termcap {
        return .{ .term = term, .map = standardMap() };
    }

    /// Boolean capability: null when unknown, absent or cancelled.
    pub fn flag(self: Termcap, name: []const u8) ?bool {
        const binding = lookupTypedIn(self.map, name, .boolean) orelse return null;
        return switch (self.term.booleans[binding.index]) {
            .on => true,
            .off => false,
            else => null,
        };
    }

    /// Numeric capability: null when unknown, absent or cancelled.
    pub fn number(self: Termcap, name: []const u8) ?i32 {
        const binding = lookupTypedIn(self.map, name, .number) orelse return null;
        const value = self.term.numbers[binding.index];
        // tgetnum accepts only VALID_NUMERIC (non-negative) values.
        if (value < 0) return null;
        return value;
    }

    /// String capability: null when unknown, absent or cancelled.
    pub fn string(self: Termcap, name: []const u8) ?[]const u8 {
        const binding = lookupTypedIn(self.map, name, .string) orelse return null;
        return self.term.strings[binding.index].bytes();
    }
};

/// Cursor addressing through the merged `tputs` tgoto logic.
pub fn tgoto(
    writer: *std.Io.Writer,
    cap: []const u8,
    x: i32,
    y: i32,
    options: tputs.TgotoOptions,
) tputs.TgotoError!void {
    return tputs.tgoto(writer, cap, x, y, options);
}

const testing = std.testing;

test "standard naming maps termcap codes to terminfo slots" {
    const cm = lookup("cm") orelse return error.TestExpectedBinding;
    try testing.expectEqualStrings("cup", cm.name);
    try testing.expectEqual(CapKind.string, cm.kind);
    try testing.expectEqual(@as(u16, 10), cm.index);
    try testing.expectEqual(@as(i8, 1), cm.parameterized);

    const am = lookup("am") orelse return error.TestExpectedBinding;
    try testing.expectEqualStrings("am", am.name);
    try testing.expectEqual(CapKind.boolean, am.kind);
    try testing.expectEqual(@as(u16, 1), am.index);

    const co = lookup("co") orelse return error.TestExpectedBinding;
    try testing.expectEqualStrings("cols", co.name);
    try testing.expectEqual(CapKind.number, co.kind);
    try testing.expectEqual(@as(u16, 0), co.index);

    // acs_* strings suppress both padding and % translation.
    const acs = lookup("ac") orelse return error.TestExpectedBinding;
    try testing.expectEqual(@as(i8, -1), acs.parameterized);
}

test "duplicate codes resolve last for the plain lookup and typed for getters" {
    // "ma" is both max_attributes (number) and arrow_key_map (string); the
    // string row comes last, matching _nc_find_entry's last-wins scan.
    const ma = lookup("ma") orelse return error.TestExpectedBinding;
    try testing.expectEqual(CapKind.string, ma.kind);
    const typed = lookupTyped("ma", .number) orelse return error.TestExpectedBinding;
    try testing.expectEqualStrings("ma", typed.name);
    try testing.expectEqual(CapKind.number, typed.kind);
}

test "capalias rows resolve to their target" {
    // Caps-ncurses: capalias sb sr BSD scroll text down.
    const sb = lookup("sb") orelse return error.TestExpectedBinding;
    const sr = lookup("sr") orelse return error.TestExpectedBinding;
    try testing.expectEqualStrings(sr.name, sb.name);
    try testing.expectEqual(sr.index, sb.index);
    try testing.expect(lookup("zz") == null);
}

test "typed getters read a Termtype through an injected map" {
    var term: Termtype = .{
        .names = "demo",
    };
    term.booleans[0] = .off;
    term.booleans[1] = .on;
    term.booleans[2] = .cancelled;
    term.numbers[0] = 80;
    term.numbers[2] = tt.CANCELLED_NUMERIC;
    term.strings[10] = .{ .value = "\x1b[%i%p1%d;%p2%dH" };

    const tc = Termcap.initStandard(&term);
    try testing.expectEqual(false, tc.flag("bw").?);
    try testing.expectEqual(true, tc.flag("am").?);
    try testing.expect(tc.flag("xsb") == null); // cancelled
    try testing.expect(tc.flag("zz") == null); // unknown
    try testing.expectEqual(@as(i32, 80), tc.number("co").?);
    try testing.expect(tc.number("li") == null); // cancelled
    try testing.expectEqualStrings("\x1b[%i%p1%d;%p2%dH", tc.string("cm").?);
    try testing.expect(tc.string("bl") == null); // absent

    // An injected map overrides the standard naming.
    const small = [_]Binding{
        .{ .termcap = "xx", .name = "am", .kind = .boolean, .index = 1 },
    };
    const custom = Termcap.init(&term, .{ .bindings = &small });
    try testing.expectEqual(true, custom.flag("xx").?);
    try testing.expect(custom.flag("am") == null);
}

test "tgoto delegates to the merged tputs logic" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tgoto(&out.writer, "\x1b[%i%p1%d;%p2%dH", 10, 5, .{});
    try testing.expectEqualStrings("\x1b[6;11H", out.written());

    var termcap_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer termcap_out.deinit();
    try tgoto(&termcap_out.writer, "<%i%d;%d>", 10, 5, .{});
    try testing.expectEqualStrings("<6;11>", termcap_out.written());
}

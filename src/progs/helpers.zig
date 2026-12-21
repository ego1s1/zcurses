//! Small helpers shared by the ncurses programs.
//!
//! Ports the pieces of `progs/transform.c` (`same_program`), `progs/clear_cmd.c`
//! (the clear command) and `progs/tparm_type.c` (the parameter kinds tput
//! hands to tparm) that the tput slice needs, over the merged tinfo modules.

const std = @import("std");
const tt = @import("../tinfo/termtype.zig");
const parse = @import("../tinfo/parse.zig");
const setup = @import("../tinfo/setup.zig");
const clear = @import("clear.zig");

/// Port of `same_program`: compare two program names after trimming an
/// optional ignored suffix.
pub fn sameProgram(a: []const u8, b: []const u8) bool {
    return sameProgramSuffix(a, b, "");
}

/// `same_program` with ncurses' SUFFIX_IGNORED as an explicit parameter.
/// The suffix is compared case-insensitively, as `trim_suffix` does.
pub fn sameProgramSuffix(a: []const u8, b: []const u8, suffix: []const u8) bool {
    const len_a = trimmedLength(a, suffix);
    const len_b = trimmedLength(b, suffix);
    return len_a == len_b and std.mem.eql(u8, a[0..len_a], b[0..len_b]);
}

/// `trim_suffix`: drop `suffix` from the end when the tail matches.
fn trimmedLength(text: []const u8, suffix: []const u8) usize {
    if (suffix.len == 0 or text.len <= suffix.len) return text.len;
    const tail = text[text.len - suffix.len ..];
    for (tail, suffix) |a, b| {
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return text.len;
    }
    return text.len - suffix.len;
}

/// Port of `_nc_rootname` on this platform: the last path component.
pub fn rootName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// One capability slot in a terminal entry.
pub const Cap = struct {
    kind: parse.CapKind,
    index: usize,
    /// True when the slot lives in the extended capability section.
    extended: bool = false,
};

/// Look up a capability by short or long name: the standard table first,
/// then the extended names in tigetflag, tigetnum, tigetstr order.
pub fn lookupCap(entry: *const tt.Termtype, name: []const u8) ?Cap {
    if (parse.lookupCap(name)) |cap| {
        return .{ .kind = cap.kind, .index = cap.index };
    }
    const ext = entry.extended orelse return null;
    if (findExtendedName(ext, name, 0, ext.bool_count)) |index| {
        return .{ .kind = .boolean, .index = index, .extended = true };
    }
    if (findExtendedName(ext, name, ext.bool_count, ext.num_count)) |index| {
        return .{ .kind = .number, .index = index, .extended = true };
    }
    const first_string = ext.bool_count + ext.num_count;
    if (findExtendedName(ext, name, first_string, ext.str_count)) |index| {
        return .{ .kind = .string, .index = index, .extended = true };
    }
    return null;
}

/// Search `count` names starting at combined name index `first`.
fn findExtendedName(ext: tt.Extended, wanted: []const u8, first: usize, count: usize) ?usize {
    for (0..count) |index| {
        const name = ext.name(first + index).bytes() orelse continue;
        if (std.mem.eql(u8, name, wanted)) return index;
    }
    return null;
}

/// Port of `clear_cmd` over the merged clear slice: write clear_screen and,
/// unless `legacy`, the E3 scrollback clear. `term` overrides $TERM.
pub fn clearCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: setup.Env,
    term: ?[]const u8,
    legacy: bool,
    writer: *std.Io.Writer,
) clear.ClearError!void {
    try clear.clearTerminal(allocator, io, env, .{ .term = term, .legacy = legacy }, writer);
}

/// How tput passes parameters to tparm, from `progs/tparm_type.c`.
pub const ParamType = enum { numbers, num_str, num_str_str };

/// Classify the capabilities whose parameters mix numbers and strings.
pub fn tparmType(name: []const u8) ParamType {
    const Row = struct { kind: ParamType, names: []const []const u8 };
    const rows = [_]Row{
        .{ .kind = .num_str, .names = &.{ "pkey_key", "pfkey", "pk" } },
        .{ .kind = .num_str, .names = &.{ "pkey_local", "pfloc", "pl" } },
        .{ .kind = .num_str, .names = &.{ "pkey_xmit", "pfx", "px" } },
        .{ .kind = .num_str, .names = &.{ "plab_norm", "pln", "pn" } },
        .{ .kind = .num_str_str, .names = &.{ "pkey_plab", "pfxl", "xl" } },
    };
    for (rows) |row| {
        for (row.names) |alias| {
            if (std.mem.eql(u8, name, alias)) return row.kind;
        }
    }
    return .numbers;
}

const testing = std.testing;

test "sameProgram compares names and trims an ignored suffix" {
    try testing.expect(sameProgram("tput", "tput"));
    try testing.expect(!sameProgram("tput", "clear"));
    try testing.expect(!sameProgram("tput", "Tput"));
    try testing.expect(sameProgramSuffix("tput.exe", "tput", ".exe"));
    // Only the suffix comparison ignores case.
    try testing.expect(!sameProgramSuffix("TPUT.EXE", "tput", ".exe"));
    try testing.expect(!sameProgramSuffix("tput.exe", "tput", ""));
    // The suffix must be shorter than the name.
    try testing.expect(!sameProgramSuffix(".exe", "tput", ".exe"));
}

test "rootName keeps the last path component" {
    try testing.expectEqualStrings("tput", rootName("/usr/bin/tput"));
    try testing.expectEqualStrings("tput", rootName("tput"));
    try testing.expectEqualStrings("", rootName("/usr/bin/"));
}

test "lookupCap finds standard names by short and long form" {
    const entry: tt.Termtype = .{};
    const cols = lookupCap(&entry, "cols").?;
    try testing.expectEqual(parse.CapKind.number, cols.kind);
    try testing.expectEqual(@as(usize, 0), cols.index);
    try testing.expect(!cols.extended);
    try testing.expectEqual(cols.index, lookupCap(&entry, "columns").?.index);
    try testing.expectEqual(parse.CapKind.string, lookupCap(&entry, "cup").?.kind);
    try testing.expect(lookupCap(&entry, "zz_nonexistent") == null);
}

fn putU16(buffer: []u8, at: *usize, value: u16) void {
    buffer[at.*] = @truncate(value);
    buffer[at.* + 1] = @truncate(value >> 8);
    at.* += 2;
}

test "lookupCap falls back to extended names" {
    var offsets: [8]u8 = undefined;
    var at: usize = 0;
    putU16(&offsets, &at, 0); // string 0 at table offset 0
    putU16(&offsets, &at, 0); // boolean 0 name at names offset 0
    putU16(&offsets, &at, 3); // number 0 name at names offset 3
    putU16(&offsets, &at, 6); // string 0 name at names offset 6
    const entry: tt.Termtype = .{
        .extended = .{
            .bool_count = 1,
            .num_count = 1,
            .str_count = 1,
            .raw_offsets = &offsets,
            .string_table = "extvalue\x00",
            .names_table = "eb\x00en\x00es\x00",
            .str_limit = "extvalue\x00eb\x00en\x00es\x00".len,
        },
    };
    const boolean = lookupCap(&entry, "eb").?;
    try testing.expectEqual(parse.CapKind.boolean, boolean.kind);
    try testing.expect(boolean.extended);
    try testing.expectEqual(parse.CapKind.number, lookupCap(&entry, "en").?.kind);
    const string = lookupCap(&entry, "es").?;
    try testing.expectEqual(parse.CapKind.string, string.kind);
    try testing.expectEqualStrings("extvalue", entry.extended.?.string(string.index).bytes().?);
}

test "tparmType classifies the pkey capabilities" {
    try testing.expectEqual(ParamType.num_str, tparmType("pkey_key"));
    try testing.expectEqual(ParamType.num_str, tparmType("pfkey"));
    try testing.expectEqual(ParamType.num_str, tparmType("plab_norm"));
    try testing.expectEqual(ParamType.num_str_str, tparmType("pkey_plab"));
    try testing.expectEqual(ParamType.num_str_str, tparmType("pfxl"));
    try testing.expectEqual(ParamType.numbers, tparmType("cup"));
    try testing.expectEqual(ParamType.numbers, tparmType("bold"));
}

//! Terminfo database search paths and entry codec.
//!
//! Ports the search order of ncurses `ncurses/tinfo/db_iterator.c` (the
//! DBDIRS values assigned at lines 329-342 and enumerated in
//! `include/term_entry.h`): $TERMINFO, $HOME/.terminfo, $TERMINFO_DIRS, the
//! compiled-in TERMINFO_DIRS and the compiled-in TERMINFO. Also ports the
//! filesystem leaf layout and name checks from `make_dir_filename` and
//! `_nc_read_entry2` in `ncurses/tinfo/read_entry.c`, and the quick-dump
//! decoder from `decode_quickdump` there.
//!
//! Everything here is I/O free except the leaf existence probe in
//! `entryPath`: `searchList` only assembles and deduplicates the ordered list
//! of places to look, and `setup.zig` performs the reads.

const std = @import("std");
const tt = @import("termtype.zig");

/// The largest compiled entry ncurses reads (MAX_ENTRY_SIZE2).
pub const MAX_ENTRY_SIZE = tt.MAX_ENTRY_SIZE2;

/// Compiled-in TERMINFO. Build wiring replaces this with the configured
/// value during integration; until then it matches ncurses' usual install
/// location on this platform.
pub const default_terminfo: []const u8 = "/usr/share/terminfo";

/// Compiled-in TERMINFO_DIRS, already split into entries. Debian and Ubuntu
/// keep the base database in /lib/terminfo (historically searched before
/// /usr/share/terminfo), so include it ahead of the compiled-in TERMINFO.
pub const default_dirs: []const []const u8 = &.{"/lib/terminfo"};

/// Per-call override of the compiled-in values, used by tests and, later, by
/// build wiring.
pub const Config = struct {
    terminfo: []const u8 = default_terminfo,
    dirs: []const []const u8 = default_dirs,
};

pub const Var = struct {
    name: []const u8,
    value: []const u8,
};

/// Environment lookup used by the search list.
///
/// Tests inject `pairs`; an application passes its `environ_map` as `map`.
/// No code here calls libc `getenv`.
pub const Env = union(enum) {
    /// No variables are visible.
    empty,
    /// A process environment map, such as `std.process.Init.environ_map`.
    map: *const std.process.Environ.Map,
    /// A borrowed list of name/value pairs, searched in order.
    pairs: []const Var,

    pub fn get(self: Env, name: []const u8) ?[]const u8 {
        switch (self) {
            .empty => {},
            .map => |map| return map.get(name),
            .pairs => |pairs| {
                for (pairs) |pair| {
                    if (std.mem.eql(u8, pair.name, name)) return pair.value;
                }
            },
        }
        return null;
    }
};

/// One place the database search visits.
pub const Target = union(enum) {
    /// A terminfo directory; entries live at `<dir>/<leaf>/<name>` where the
    /// leaf is layout-dependent (see `LeafLayout`).
    dir: []const u8,
    /// A "hex:" or "b64:" encoded compiled entry from an environment value.
    quickdump: []const u8,
};

/// The ordered, deduplicated database search list. Owns its text.
pub const SearchList = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    items: []Target,

    pub fn deinit(self: *SearchList) void {
        self.allocator.free(self.storage);
        self.allocator.free(self.items);
        self.* = undefined;
    }
};

/// Build the search list with the compiled-in defaults.
pub fn searchList(allocator: std.mem.Allocator, env: Env) !SearchList {
    return searchListConfig(allocator, env, .{});
}

/// Build the search list in DBDIRS order, mirroring `_nc_first_db`.
///
/// Order: $TERMINFO, $HOME/.terminfo, each $TERMINFO_DIRS element (an empty
/// element means the compiled-in TERMINFO), the compiled-in TERMINFO_DIRS
/// entries and the compiled-in TERMINFO. Values are trimmed of newlines,
/// tabs and backslash-newline continuations as `trim_formatting` does, and
/// duplicates keep their first occurrence.
pub fn searchListConfig(
    allocator: std.mem.Allocator,
    env: Env,
    config: Config,
) !SearchList {
    var raw: std.ArrayList([]const u8) = .empty;
    defer raw.deinit(allocator);

    var joined_home: ?[]u8 = null;
    defer if (joined_home) |path| allocator.free(path);

    if (env.get("TERMINFO")) |value| {
        if (value.len != 0) try raw.append(allocator, value);
    }
    if (env.get("HOME")) |home| {
        joined_home = try std.fmt.allocPrint(allocator, "{s}/.terminfo", .{home});
        try raw.append(allocator, joined_home.?);
    }
    if (env.get("TERMINFO_DIRS")) |value| {
        if (value.len != 0) try appendDirs(allocator, &raw, value, config.terminfo);
    }
    for (config.dirs) |dir| {
        if (dir.len != 0) try raw.append(allocator, dir);
    }
    if (config.terminfo.len != 0) try raw.append(allocator, config.terminfo);

    // Copy every surviving value into one owned buffer, trimming as we go.
    // Offsets are recorded instead of slices because the buffer may move.
    const Pending = struct { start: usize, end: usize, quickdump: bool };
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(allocator);
    var storage: std.ArrayList(u8) = .empty;
    errdefer storage.deinit(allocator);

    for (raw.items) |value| {
        const start = storage.items.len;
        try appendTrimmed(allocator, &storage, value);
        if (storage.items.len == start) continue;
        try pending.append(allocator, .{
            .start = start,
            .end = storage.items.len,
            .quickdump = isQuickDump(storage.items[start..]),
        });
    }

    const storage_slice = try storage.toOwnedSlice(allocator);
    errdefer allocator.free(storage_slice);

    var items: std.ArrayList(Target) = .empty;
    errdefer items.deinit(allocator);
    for (pending.items) |entry| {
        const text = storage_slice[entry.start..entry.end];
        try items.append(allocator, if (entry.quickdump)
            .{ .quickdump = text }
        else
            .{ .dir = text });
    }

    // Eliminate duplicates, keeping the first occurrence as the C iterator
    // does after building its blob.
    var kept: usize = 0;
    for (items.items) |item| {
        var duplicate = false;
        for (items.items[0..kept]) |previous| {
            if (std.mem.eql(u8, targetText(previous), targetText(item))) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) {
            items.items[kept] = item;
            kept += 1;
        }
    }
    items.shrinkRetainingCapacity(kept);

    return .{
        .allocator = allocator,
        .storage = storage_slice,
        .items = try items.toOwnedSlice(allocator),
    };
}

fn targetText(target: Target) []const u8 {
    return switch (target) {
        .dir => |value| value,
        .quickdump => |value| value,
    };
}

/// Append the colon-separated elements of a TERMINFO_DIRS value.
///
/// A colon directly after a "hex" or "b64" prefix belongs to the quick-dump
/// value, matching the special case in `_nc_first_db`.
fn appendDirs(
    allocator: std.mem.Allocator,
    raw: *std.ArrayList([]const u8),
    value: []const u8,
    compiled_terminfo: []const u8,
) !void {
    var start: usize = 0;
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        if (value[index] != ':') continue;
        if (index - start == 3 and isQuickDump(value[start..])) continue;
        try appendSegment(allocator, raw, value[start..index], compiled_terminfo);
        start = index + 1;
    }
    try appendSegment(allocator, raw, value[start..], compiled_terminfo);
}

fn appendSegment(
    allocator: std.mem.Allocator,
    raw: *std.ArrayList([]const u8),
    segment: []const u8,
    compiled_terminfo: []const u8,
) !void {
    if (segment.len == 0) {
        // An empty element means the compiled-in TERMINFO.
        if (compiled_terminfo.len != 0) try raw.append(allocator, compiled_terminfo);
    } else {
        try raw.append(allocator, segment);
    }
}

/// Port of `trim_formatting`: drop newlines, tabs and the backslash before a
/// newline, so multi-line quick-dump values can be scripted.
fn appendTrimmed(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: []const u8,
) !void {
    var index: usize = 0;
    while (index < value.len) : (index += 1) {
        const ch = value[index];
        if (ch == '\\' and index + 1 < value.len and value[index + 1] == '\n') {
            index += 1;
            continue;
        }
        if (ch == '\n' or ch == '\t') continue;
        try out.append(allocator, ch);
    }
}

/// True when `value` carries a quick-dump encoded entry.
pub fn isQuickDump(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "hex:") or
        std.mem.startsWith(u8, value, "b64:");
}

pub const NameError = error{ InvalidName, NameTooLong };

/// Port of the name checks in `_nc_read_entry2` plus the length check in
/// `_nc_setupterm`: reject empty names, the "." and ".." segments, and names
/// containing a path separator ('/'), the terminfo path separator (':') or a
/// NUL, so a name can never escape its leaf directory.
pub fn validateName(name: []const u8) NameError!void {
    if (name.len > tt.MAX_NAME_SIZE) return error.NameTooLong;
    if (name.len == 0) return error.InvalidName;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.InvalidName;
    }
    for (name) |ch| {
        if (ch == '/' or ch == ':' or ch == 0) return error.InvalidName;
    }
}

/// Leaf layout of a terminfo database directory. ncurses selects one at
/// build time with `MIXEDCASE_FILENAMES` (`curses.priv.h`): the letter leaf on
/// filesystems with mixed-case names, the hexadecimal leaf otherwise.
pub const LeafLayout = enum {
    /// Two lowercase hexadecimal digits of the first name byte: "78/xterm".
    /// This is the layout this port writes and the one macOS ships.
    hex,
    /// The first name byte as one character: "x/xterm". Debian and Ubuntu
    /// packages install the database this way.
    letter,
};

/// Build the path for `name` inside `dir` using an explicit leaf `layout`.
pub fn entryPathLayout(
    allocator: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
    layout: LeafLayout,
) ![]u8 {
    std.debug.assert(name.len > 0);
    const first = name[0];
    return switch (layout) {
        .hex => blk: {
            const digits = "0123456789abcdef";
            break :blk std.fmt.allocPrint(allocator, "{s}/{c}{c}/{s}", .{
                dir, digits[first >> 4], digits[first & 0xf], name,
            });
        },
        .letter => std.fmt.allocPrint(allocator, "{s}/{c}/{s}", .{ dir, first, name }),
    };
}

/// Build the filesystem path for `name` inside `dir`, probing the leaf
/// layouts per directory in the order this port prefers: the hexadecimal
/// leaf first, then the single-letter leaf. ncurses commits to one layout at
/// build time, so one binary could not read both a macOS (hex) and a
/// Debian/Ubuntu (letter) database; probing both keeps the written layout
/// first while accepting the distro one as a fallback. When neither leaf
/// exists the hexadecimal path is returned so writers create that layout.
pub fn entryPath(
    allocator: std.mem.Allocator,
    dir: []const u8,
    name: []const u8,
) ![]u8 {
    // Callers such as setup and tic have no Io to pass through, and a plain
    // access syscall needs nothing but the calling thread, so the global
    // single-threaded instance is enough here.
    const io = std.Io.Threaded.global_single_threaded.io();
    const hex = try entryPathLayout(allocator, dir, name, .hex);
    if (pathExists(io, hex)) return hex;

    const letter = try entryPathLayout(allocator, dir, name, .letter);
    if (pathExists(io, letter)) {
        allocator.free(hex);
        return letter;
    }
    allocator.free(letter);
    return hex;
}

fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Port of `decode_quickdump` from read_entry.c: decode a "hex:" or "b64:"
/// value into `target`. Returns the number of bytes written, or zero on a
/// malformed value or when the output would not fit, matching the C
/// function's failure convention. `target` should be MAX_ENTRY_SIZE bytes.
pub fn decodeQuickDump(target: []u8, source: []const u8) usize {
    var written: usize = 0;
    if (std.mem.startsWith(u8, source, "b64:")) {
        var rest = source[4..];
        while (rest.len != 0) {
            var bits: [4]u8 = undefined;
            const count = lookupB64(&bits, &rest) orelse return 0;
            if (written + count >= target.len) return 0;
            target[written] = (bits[0] << 2) | (bits[1] >> 4);
            if (bits[2] < 64) {
                target[written + 1] = (bits[1] << 4) | (bits[2] >> 2);
                if (bits[3] < 64) {
                    target[written + 2] = (bits[2] << 6) | bits[3];
                }
            }
            written += count;
        }
    } else if (std.mem.startsWith(u8, source, "hex:")) {
        var rest = source[4..];
        while (rest.len != 0) {
            const byte = decodeHex(&rest) orelse return 0;
            if (written >= target.len) return 0;
            target[written] = byte;
            written += 1;
        }
    } else {
        return 0;
    }
    return written;
}

/// Port of `lookup_b64`: reads one quartet, accepting the RFC 3548 and the
/// URL/filename-safe alphabets. Returns the number of data bytes (3, 2 or 1)
/// or null on an invalid character.
fn lookupB64(bits: *[4]u8, source: *[]const u8) ?u8 {
    var count: u8 = 3;
    for (0..4) |index| {
        // The C code reads the terminating NUL and rejects it.
        const ch: u8 = if (source.len != 0) next: {
            const value = source.*[0];
            source.* = source.*[1..];
            break :next value;
        } else 0;

        bits[index] = if (ch >= 'A' and ch <= 'Z')
            ch - 'A'
        else if (ch >= 'a' and ch <= 'z')
            26 + (ch - 'a')
        else if (ch >= '0' and ch <= '9')
            52 + (ch - '0')
        else if (ch == '-' or ch == '+')
            62
        else if (ch == '_' or ch == '/')
            63
        else if (ch == '=') padding: {
            count -= 1;
            break :padding 64;
        } else return null;
    }
    return count;
}

/// Port of `decode_hex`: reads exactly two hexadecimal digits.
fn decodeHex(source: *[]const u8) ?u8 {
    var result: u8 = 0;
    for (0..2) |_| {
        const ch: u8 = if (source.len != 0) next: {
            const value = source.*[0];
            source.* = source.*[1..];
            break :next value;
        } else 0;

        result <<= 4;
        const nibble: u8 = if (ch >= '0' and ch <= '9')
            ch - '0'
        else if (ch >= 'A' and ch <= 'F')
            ch - 'A' + 10
        else if (ch >= 'a' and ch <= 'f')
            ch - 'a' + 10
        else
            return null;
        result |= nibble;
    }
    return result;
}

const testing = std.testing;

fn expectList(list: *const SearchList, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, list.items.len);
    for (expected, list.items) |want, item| {
        try testing.expectEqualStrings(want, targetText(item));
    }
}

test "search order is TERMINFO, HOME, TERMINFO_DIRS, compiled dirs, compiled TERMINFO" {
    const env: Env = .{ .pairs = &.{
        .{ .name = "TERMINFO", .value = "/env/terminfo" },
        .{ .name = "HOME", .value = "/home/user" },
        .{ .name = "TERMINFO_DIRS", .value = "/env/dirs-a:/env/dirs-b" },
    } };
    var list = try searchList(testing.allocator, env);
    defer list.deinit();

    try expectList(&list, &.{
        "/env/terminfo",
        "/home/user/.terminfo",
        "/env/dirs-a",
        "/env/dirs-b",
        "/lib/terminfo",
        default_terminfo,
    });
}

test "unset variables leave only the compiled defaults" {
    var list = try searchList(testing.allocator, .empty);
    defer list.deinit();

    try expectList(&list, &.{ "/lib/terminfo", default_terminfo });
}

test "an empty TERMINFO_DIRS element means the compiled TERMINFO" {
    const env: Env = .{ .pairs = &.{
        .{ .name = "TERMINFO_DIRS", .value = ":/one:" },
    } };
    var list = try searchList(testing.allocator, env);
    defer list.deinit();

    // The trailing empty element duplicates the first compiled default.
    try expectList(&list, &.{ default_terminfo, "/one", "/lib/terminfo" });
}

test "duplicate directories keep the first occurrence" {
    const env: Env = .{ .pairs = &.{
        .{ .name = "TERMINFO", .value = "/same" },
        .{ .name = "TERMINFO_DIRS", .value = "/same:/other" },
    } };
    var list = try searchList(testing.allocator, env);
    defer list.deinit();

    try expectList(&list, &.{ "/same", "/other", "/lib/terminfo", default_terminfo });
}

test "TERMINFO_DIRS values are trimmed of formatting characters" {
    const env: Env = .{ .pairs = &.{
        .{ .name = "TERMINFO_DIRS", .value = "/one\\\n:/two\t" },
    } };
    var list = try searchList(testing.allocator, env);
    defer list.deinit();

    try expectList(&list, &.{ "/one", "/two", "/lib/terminfo", default_terminfo });
}

test "quick-dump values keep the colon after their prefix" {
    const env: Env = .{ .pairs = &.{
        .{ .name = "TERMINFO_DIRS", .value = "hex:1a01:/plain:b64:AAA=" },
    } };
    var list = try searchList(testing.allocator, env);
    defer list.deinit();

    try testing.expectEqual(@as(usize, 5), list.items.len);
    try testing.expectEqualStrings("hex:1a01", list.items[0].quickdump);
    try testing.expectEqualStrings("/plain", list.items[1].dir);
    try testing.expectEqualStrings("b64:AAA=", list.items[2].quickdump);
    try testing.expectEqualStrings("/lib/terminfo", list.items[3].dir);
    try testing.expectEqualStrings(default_terminfo, list.items[4].dir);
}

test "entry names are validated like _nc_read_entry2" {
    try validateName("xterm");
    try validateName("xterm-256color");
    try validateName("a.b");

    try testing.expectError(error.InvalidName, validateName(""));
    try testing.expectError(error.InvalidName, validateName("."));
    try testing.expectError(error.InvalidName, validateName(".."));
    try testing.expectError(error.InvalidName, validateName("dir/xterm"));
    try testing.expectError(error.InvalidName, validateName("/xterm"));
    try testing.expectError(error.InvalidName, validateName("xterm/"));
    try testing.expectError(error.InvalidName, validateName("x:y"));
    try testing.expectError(error.InvalidName, validateName("x\x00y"));

    const too_long: [tt.MAX_NAME_SIZE + 1]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, validateName(&too_long));
    const at_limit: [tt.MAX_NAME_SIZE]u8 = @splat('a');
    try validateName(&at_limit);
}

test "entry paths prefer the hexadecimal leaf and fall back to the letter leaf" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    // Both layouts for the same name: the hexadecimal leaf wins.
    try tmp.dir.createDirPath(io, "both/78");
    try tmp.dir.createDirPath(io, "both/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "both/78/xterm", .data = "hex" });
    try tmp.dir.writeFile(io, .{ .sub_path = "both/x/xterm", .data = "letter" });
    // Only the letter layout, as Debian and Ubuntu install it.
    try tmp.dir.createDirPath(io, "letter/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "letter/x/xterm", .data = "letter" });
    // Only the hexadecimal layout, as macOS installs it.
    try tmp.dir.createDirPath(io, "hex/78");
    try tmp.dir.writeFile(io, .{ .sub_path = "hex/78/xterm", .data = "hex" });
    // Neither layout: writers get the hexadecimal path.
    try tmp.dir.createDirPath(io, "empty");
    // Layouts are probed per name, not per directory.
    try tmp.dir.createDirPath(io, "mixed/61");
    try tmp.dir.createDirPath(io, "mixed/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "mixed/61/ansi", .data = "hex" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mixed/x/ansi", .data = "letter" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mixed/x/xterm", .data = "letter" });

    const base = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(base);

    const Case = struct { sub: []const u8, name: []const u8, want: []const u8 };
    const cases = [_]Case{
        .{ .sub = "both", .name = "xterm", .want = "78/xterm" },
        .{ .sub = "letter", .name = "xterm", .want = "x/xterm" },
        .{ .sub = "hex", .name = "xterm", .want = "78/xterm" },
        .{ .sub = "empty", .name = "xterm", .want = "78/xterm" },
        .{ .sub = "mixed", .name = "ansi", .want = "61/ansi" },
        .{ .sub = "mixed", .name = "xterm", .want = "x/xterm" },
    };
    for (cases) |case| {
        const dir = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ base, case.sub });
        defer testing.allocator.free(dir);
        const want = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dir, case.want });
        defer testing.allocator.free(want);

        const path = try entryPath(testing.allocator, dir, case.name);
        defer testing.allocator.free(path);
        try testing.expectEqualStrings(want, path);
    }
}

test "explicit leaf layouts build both path shapes" {
    const hex = try entryPathLayout(testing.allocator, "/db", "xterm", .hex);
    defer testing.allocator.free(hex);
    try testing.expectEqualStrings("/db/78/xterm", hex);

    const letter = try entryPathLayout(testing.allocator, "/db", "xterm", .letter);
    defer testing.allocator.free(letter);
    try testing.expectEqualStrings("/db/x/xterm", letter);

    const ansi = try entryPathLayout(testing.allocator, "/db", "ansi", .hex);
    defer testing.allocator.free(ansi);
    try testing.expectEqualStrings("/db/61/ansi", ansi);

    const linux = try entryPathLayout(testing.allocator, "/db", "linux", .letter);
    defer testing.allocator.free(linux);
    try testing.expectEqualStrings("/db/l/linux", linux);
}

test "quick-dump hex decoding" {
    var target: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), decodeQuickDump(&target, "hex:1a01ff"));
    try testing.expectEqualSlices(u8, &.{ 0x1a, 0x01, 0xff }, target[0..3]);

    // Uppercase digits are accepted.
    try testing.expectEqual(@as(usize, 1), decodeQuickDump(&target, "hex:0A"));
    try testing.expectEqual(@as(u8, 0x0a), target[0]);

    // Malformed: odd digit count, non-hex digit, or missing prefix.
    try testing.expectEqual(@as(usize, 0), decodeQuickDump(&target, "hex:1"));
    try testing.expectEqual(@as(usize, 0), decodeQuickDump(&target, "hex:zz"));
    try testing.expectEqual(@as(usize, 0), decodeQuickDump(&target, "1a01"));
}

test "quick-dump base64 decoding" {
    var target: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), decodeQuickDump(&target, "b64:GgH/"));
    try testing.expectEqualSlices(u8, &.{ 0x1a, 0x01, 0xff }, target[0..3]);

    // Padding yields one or two bytes.
    try testing.expectEqual(@as(usize, 1), decodeQuickDump(&target, "b64:AA=="));
    try testing.expectEqual(@as(usize, 2), decodeQuickDump(&target, "b64:AAA="));

    // Both the RFC 3548 and the URL/filename-safe alphabets decode.
    try testing.expectEqual(@as(usize, 3), decodeQuickDump(&target, "b64:-_8A"));
    try testing.expectEqual(@as(usize, 3), decodeQuickDump(&target, "b64:+/8A"));

    // Malformed: incomplete quartet or invalid alphabet.
    try testing.expectEqual(@as(usize, 0), decodeQuickDump(&target, "b64:AA"));
    try testing.expectEqual(@as(usize, 0), decodeQuickDump(&target, "b64:!!!!"));
}

test "quick-dump decoding fails when the target is too small" {
    var target: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), decodeQuickDump(&target, "hex:0011223344"));
    try testing.expectEqual(@as(usize, 0), decodeQuickDump(&target, "b64:AAAAAA=="));
}

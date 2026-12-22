//! No-I/O reader for compiled terminfo entries.
//!
//! Ports `_nc_read_termtype` from ncurses `ncurses/tinfo/read_entry.c`
//! (lines 267-547) including both magics, even-boundary padding, absent and
//! cancelled sentinels, trimming to the full standard arrays, and extended
//! capabilities. The parser never allocates and never touches the filesystem.

const std = @import("std");
const tt = @import("termtype.zig");
const db = @import("db.zig");

pub const Termtype = tt.Termtype;
pub const Magic = tt.Magic;
pub const String = tt.String;

pub const ParseError = error{
    /// The input ends before a required section is complete.
    Truncated,
    /// The first little-endian short is neither MAGIC nor MAGIC2.
    InvalidMagic,
    /// A header count is negative or otherwise impossible.
    InvalidHeader,
    /// A section exceeds ncurses' maximum entry size.
    EntryTooLarge,
    /// The entry declares more standard capabilities than the fixed arrays
    /// from the generated header can hold.
    UnsupportedCount,
    /// The extended header or section is malformed.
    InvalidExtended,
};

const header_size = 12;

fn headerShort(bytes: []const u8, index: usize) i16 {
    return @bitCast(tt.readU16(bytes[index * 2 ..][0..2]));
}

/// Parse one compiled terminfo entry from `bytes`.
///
/// All slices in the returned Termtype borrow from `bytes`.
pub fn parseEntry(bytes: []const u8) ParseError!Termtype {
    if (bytes.len < header_size) return error.Truncated;

    const magic: Magic = switch (tt.readU16(bytes[0..2])) {
        tt.MAGIC => .magic1,
        tt.MAGIC2 => .magic2,
        else => return error.InvalidMagic,
    };

    const name_size_i = headerShort(bytes, 1);
    const bool_count_i = headerShort(bytes, 2);
    const num_count_i = headerShort(bytes, 3);
    const str_count_i = headerShort(bytes, 4);
    const str_size_i = headerShort(bytes, 5);
    if (name_size_i < 0 or bool_count_i < 0 or num_count_i < 0 or
        str_count_i < 0 or str_size_i < 0)
    {
        return error.InvalidHeader;
    }

    const name_size: usize = @intCast(name_size_i);
    const bool_count: usize = @intCast(bool_count_i);
    const num_count: usize = @intCast(num_count_i);
    const str_count: usize = @intCast(str_count_i);
    const str_size: usize = @intCast(str_size_i);

    if (bool_count > tt.BOOLCOUNT or num_count > tt.NUMCOUNT or
        str_count > tt.STRCOUNT)
    {
        return error.UnsupportedCount;
    }

    const max_entry_size = magic.maxEntrySize();
    if (str_count * 2 >= max_entry_size) return error.EntryTooLarge;

    var result: Termtype = .{
        .bool_count = bool_count,
        .num_count = num_count,
        .str_count = str_count,
        // ncurses pads the standard slots past the header count with FALSE.
        .booleans = @splat(.off),
    };

    var offset: usize = header_size;

    // Names section. ncurses reads at most MAX_NAME_SIZE bytes, then forces a
    // NUL terminator in its copy.
    const want_names = @min(tt.MAX_NAME_SIZE, name_size);
    if (offset + want_names > bytes.len) return error.Truncated;
    const name_bytes = bytes[offset .. offset + want_names];
    result.names = if (std.mem.indexOfScalar(u8, name_bytes, 0)) |nul|
        name_bytes[0..nul]
    else
        name_bytes;
    offset += want_names;

    // Booleans. ncurses reads the raw signed-char bytes, keeping TRUE, FALSE
    // and the cancelled/absent sentinels.
    if (offset + bool_count > bytes.len) return error.Truncated;
    for (0..bool_count) |i| {
        result.booleans[i] = tt.decodeBoolean(bytes[offset + i]);
    }
    offset += bool_count;

    // Alignment pad: numbers start on an even offset from the start of the
    // names section, using the declared (untrimmed) name_size + bool_count.
    if ((name_size + bool_count) % 2 != 0) {
        if (offset < bytes.len) offset += 1;
    }

    // Numbers.
    const num_size = magic.numberSize();
    const numbers_len = num_count * num_size;
    if (offset + numbers_len > bytes.len) return error.Truncated;
    for (0..num_count) |i| {
        const raw = bytes[offset + i * num_size ..][0..num_size];
        result.numbers[i] = tt.decodeNumber(raw);
    }
    offset += numbers_len;

    // Strings: offsets then table. ncurses skips both when str_count is zero.
    if (str_count > 0) {
        const offsets_len = str_count * 2;
        if (offset + offsets_len > bytes.len) return error.Truncated;
        const offsets_at = offset;
        offset += offsets_len;

        if (offset + str_size > bytes.len) return error.Truncated;
        const table = bytes[offset .. offset + str_size];
        offset += str_size;

        for (0..str_count) |i| {
            const raw = bytes[offsets_at + i * 2 ..][0..2];
            result.strings[i] = tt.decodeString(raw, table);
        }
    }

    // Pad before the extended header, based on the declared str_size.
    if (str_size % 2 != 0) {
        if (offset < bytes.len) offset += 1;
    }

    if (try parseExtended(bytes, offset, magic)) |ext| {
        result.extended = ext;
    }

    return result;
}

fn parseExtended(bytes: []const u8, header_at: usize, magic: Magic) ParseError!?tt.Extended {
    // ncurses only treats this as an extended header when five shorts are
    // present and at least one is positive (`valid_shorts`). A short or
    // all-nonpositive tail is simply an entry without extensions.
    if (header_at + 10 > bytes.len) return null;

    const fields_at = bytes[header_at .. header_at + 10];
    const eb_i: i16 = @bitCast(tt.readU16(fields_at[0..2]));
    const en_i: i16 = @bitCast(tt.readU16(fields_at[2..4]));
    const es_i: i16 = @bitCast(tt.readU16(fields_at[4..6]));
    const eu_i: i16 = @bitCast(tt.readU16(fields_at[6..8]));
    const el_i: i16 = @bitCast(tt.readU16(fields_at[8..10]));

    if (!(eb_i > 0 or en_i > 0 or es_i > 0 or eu_i > 0 or el_i > 0)) {
        return null;
    }
    if (eb_i < 0 or en_i < 0 or es_i < 0 or eu_i < 0 or el_i < 0) {
        return error.InvalidExtended;
    }

    const eb: usize = @intCast(eb_i);
    const en: usize = @intCast(en_i);
    const es: usize = @intCast(es_i);
    const eu: usize = @intCast(eu_i);
    const el: usize = @intCast(el_i);
    const need = eb + en + es;
    const max_entry_size = magic.maxEntrySize();

    if (need >= max_entry_size / 2 or
        eu >= max_entry_size or
        el >= max_entry_size)
    {
        return error.EntryTooLarge;
    }

    var offset = header_at + 10;

    // Extended booleans.
    if (offset + eb > bytes.len) return error.Truncated;
    const raw_booleans = bytes[offset .. offset + eb];
    offset += eb;

    if (eb % 2 != 0) {
        if (offset < bytes.len) offset += 1;
    }

    // Extended numbers.
    const num_size = magic.numberSize();
    const ext_numbers_len = en * num_size;
    if (offset + ext_numbers_len > bytes.len) return error.Truncated;
    const raw_numbers = bytes[offset .. offset + ext_numbers_len];
    offset += ext_numbers_len;

    if (es + need >= max_entry_size / 2) return error.EntryTooLarge;

    // Extended string offsets plus the offsets of all extended names.
    const offset_count = es + need;
    const raw_offsets_len = offset_count * 2;
    if ((es != 0 or need != 0) and offset + raw_offsets_len > bytes.len) {
        return error.Truncated;
    }
    const raw_offsets = if (es != 0 or need != 0)
        bytes[offset .. offset + raw_offsets_len]
    else
        &.{};
    offset += if (es != 0 or need != 0) raw_offsets_len else 0;

    // Extended string table.
    if (offset + el > bytes.len) return error.Truncated;
    const string_table = bytes[offset .. offset + el];

    // Names live after the valid extended string values. This matches the
    // `base` accumulator in read_entry.c.
    var base: usize = 0;
    for (0..es) |i| {
        const decoded = tt.decodeString(raw_offsets[i * 2 ..][0..2], string_table);
        switch (decoded) {
            .value => |value| base += value.len + 1,
            else => {},
        }
    }
    const names_table = if (base <= string_table.len)
        string_table[base..]
    else
        string_table[string_table.len..];

    return .{
        .magic = magic,
        .bool_count = eb,
        .num_count = en,
        .str_count = es,
        .str_usage = eu,
        .str_limit = el,
        .raw_booleans = raw_booleans,
        .raw_numbers = raw_numbers,
        .raw_offsets = raw_offsets,
        .string_table = string_table,
        .names_table = names_table,
    };
}

const testing = std.testing;

const Builder = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,

    fn add(self: *Builder, data: []const u8) void {
        @memcpy(self.buf[self.len..][0..data.len], data);
        self.len += data.len;
    }

    fn byte(self: *Builder, value: u8) void {
        self.buf[self.len] = value;
        self.len += 1;
    }

    fn putU16(self: *Builder, value: u16) void {
        self.byte(@truncate(value));
        self.byte(@truncate(value >> 8));
    }

    fn putI16(self: *Builder, value: i16) void {
        self.putU16(@bitCast(value));
    }

    fn putU32(self: *Builder, value: u32) void {
        self.byte(@truncate(value));
        self.byte(@truncate(value >> 8));
        self.byte(@truncate(value >> 16));
        self.byte(@truncate(value >> 24));
    }

    fn putI32(self: *Builder, value: i32) void {
        self.putU32(@bitCast(value));
    }

    fn bytes(self: *const Builder) []const u8 {
        return self.buf[0..self.len];
    }
};

fn expectStringValue(actual: String, expected: []const u8) !void {
    switch (actual) {
        .value => |value| try testing.expectEqualStrings(expected, value),
        else => return error.TestExpectedStringValue,
    }
}

fn expectAbsentString(actual: String) !void {
    if (std.meta.activeTag(actual) != .absent) return error.TestExpectedAbsentString;
}

fn expectCancelledString(actual: String) !void {
    if (std.meta.activeTag(actual) != .cancelled) return error.TestExpectedCancelledString;
}

/// Resolve a system database entry over the usual roots, or skip when the
/// runner has no terminfo database for it. Debian and Ubuntu keep entries in
/// /lib/terminfo and, on newer releases, /usr/share/terminfo; macOS uses the
/// latter. The caller owns the returned path.
fn systemEntryPath(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    for ([_][]const u8{ "/usr/share/terminfo", "/lib/terminfo" }) |root| {
        const path = try db.entryPath(allocator, root, name);
        std.Io.Dir.cwd().access(testing.io, path, .{}) catch {
            allocator.free(path);
            continue;
        };
        return path;
    }
    return error.SkipZigTest;
}

test "golden parse of system xterm entry" {
    const path = try systemEntryPath(testing.allocator, "xterm");
    defer testing.allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(bytes);

    const entry = try parseEntry(bytes);

    try testing.expect(std.mem.startsWith(u8, entry.names, "xterm"));
    try testing.expectEqualStrings("xterm|xterm terminal emulator (X Window System)", entry.names);

    // Values cross-checked against `infocmp -1 xterm`.
    try testing.expectEqual(tt.Boolean.on, entry.booleans[1]); // auto_right_margin (am)
    try testing.expectEqual(tt.Boolean.on, entry.booleans[4]); // eat_newline_glitch (xenl)
    try testing.expectEqual(@as(i32, 80), entry.numbers[0]); // columns (cols)
    try testing.expectEqual(@as(i32, 8), entry.numbers[13]); // max_colors (colors)
    try expectStringValue(entry.strings[10], "\x1b[%i%p1%d;%p2%dH"); // cursor_address (cup)
    try expectStringValue(entry.strings[5], "\x1b[H\x1b[2J"); // clear_screen (clear)

    // Trimmed counts pad with defaults to the full header arrays.
    try testing.expectEqual(@as(usize, 38), entry.bool_count);
    try testing.expectEqual(@as(usize, 15), entry.num_count);
    try testing.expectEqual(@as(usize, 413), entry.str_count);
    for (entry.booleans[38..]) |value| try testing.expectEqual(tt.Boolean.off, value);
    for (entry.numbers[15..]) |value| try testing.expectEqual(@as(i32, -1), value);
    try expectAbsentString(entry.strings[413]);

    // Extended capabilities from the same entry.
    const ext = entry.extended orelse return error.TestExpectedExtended;
    try testing.expectEqual(@as(usize, 3), ext.bool_count);
    try testing.expectEqual(@as(usize, 1), ext.num_count);
    try testing.expectEqual(@as(usize, 64), ext.str_count);
    try testing.expectEqual(@as(usize, 132), ext.str_usage);
    try testing.expectEqual(@as(usize, 762), ext.str_limit);
    try testing.expect(ext.boolean(0));
    try testing.expect(!ext.boolean(1));
    try testing.expect(ext.boolean(2));
    try testing.expectEqual(@as(i32, -1), ext.number(0)); // U8 is absent
    try expectStringValue(ext.string(0), "\x1b]112\x07");
    try expectStringValue(ext.string(1), "\x1b]12;%p1%s\x07");
    try expectAbsentString(ext.string(2));
    try expectStringValue(ext.name(0), "AX");
    try expectStringValue(ext.name(1), "G0");
    try expectStringValue(ext.name(2), "XT");
    try expectStringValue(ext.name(67), "kc2");
}

test "synthetic MAGIC2 entry covers padding, 32-bit numbers and sentinels" {
    var b: Builder = .{};
    b.putU16(tt.MAGIC2);
    b.putI16(8); // name_size: "m2|demo\0"
    b.putI16(3); // bool_count
    b.putI16(4); // num_count
    b.putI16(4); // str_count
    b.putI16(12); // str_size: "hello\0world\0"
    b.add("m2|demo\x00");
    b.add(&[_]u8{ 1, 0, 1 });
    b.byte(0xaa); // even_boundary(name_size + bool_count)
    try testing.expectEqual(@as(usize, 12 + 8 + 3 + 1), b.len);
    b.putI32(80);
    b.putI32(70_000);
    b.putI32(-1);
    b.putI32(-2);
    b.putU16(0);
    b.putU16(0xffff);
    b.putU16(0xfffe);
    b.putU16(6);
    b.add("hello\x00world\x00");
    b.add(&[_]u8{ 0xde, 0xad, 0xbe }); // fewer than 10 tail bytes: no ext

    const entry = try parseEntry(b.bytes());
    try testing.expectEqualStrings("m2|demo", entry.names);
    try testing.expectEqual(@as(usize, 3), entry.bool_count);
    try testing.expectEqual(@as(usize, 4), entry.num_count);
    try testing.expectEqual(@as(usize, 4), entry.str_count);
    try testing.expectEqualSlices(tt.Boolean, &[_]tt.Boolean{ .on, .off, .on }, entry.booleans[0..3]);
    for (entry.booleans[3..]) |value| try testing.expectEqual(tt.Boolean.off, value);
    try testing.expectEqualSlices(i32, &[_]i32{ 80, 70_000, -1, -2 }, entry.numbers[0..4]);
    for (entry.numbers[4..]) |value| try testing.expectEqual(@as(i32, -1), value);
    try expectStringValue(entry.strings[0], "hello");
    try expectAbsentString(entry.strings[1]);
    try expectCancelledString(entry.strings[2]);
    try expectStringValue(entry.strings[3], "world");
    try expectAbsentString(entry.strings[4]);
    try testing.expect(entry.extended == null);
}

test "synthetic extended section covers pad rules, names and sentinels" {
    var b: Builder = .{};
    b.putU16(tt.MAGIC);
    b.putI16(9); // "ext|demo\0"
    b.putI16(1); // bool_count
    b.putI16(1); // num_count
    b.putI16(1); // str_count
    b.putI16(3); // str_size: "ok\0" (odd, so a pad precedes the ext header)
    b.add("ext|demo\x00");
    b.byte(1); // bool
    // name_size 9 + bool_count 1 = 10, even: no pad.
    b.putI16(7); // number
    b.putU16(0); // string offset
    b.add("ok\x00");
    b.byte(0xaa); // even_boundary(str_size)

    // Extended header: 3 bools, 2 numbers, 3 strings, usage 8, limit 32.
    b.putI16(3);
    b.putI16(2);
    b.putI16(3);
    b.putI16(8);
    b.putI16(32);
    b.add(&[_]u8{ 1, 0, 1 }); // extended booleans
    b.byte(0xbb); // even_boundary(ext_bool_count)
    b.putI16(1234);
    b.putI16(-2);
    // Three extended string offsets: "one", absent, "two".
    b.putI16(0);
    b.putI16(-1);
    b.putI16(4);
    // Eight extended names: 3 bools, 2 numbers, 3 strings.
    const name_offsets = [_]i16{ 0, 3, 6, 9, 12, 15, 18, 21 };
    for (name_offsets) |value| b.putI16(value);
    // String table: "one\0two\0" (8 bytes), then names (24 bytes).
    b.add("one\x00two\x00");
    b.add("b1\x00b2\x00b3\x00n1\x00n2\x00s1\x00s2\x00s3\x00");

    const entry = try parseEntry(b.bytes());
    try testing.expectEqualStrings("ext|demo", entry.names);
    try testing.expectEqual(tt.Boolean.on, entry.booleans[0]);
    try testing.expectEqual(@as(i32, 7), entry.numbers[0]);
    try expectStringValue(entry.strings[0], "ok");
    try testing.expectEqualSlices(tt.Boolean, &[_]tt.Boolean{ .off, .off }, entry.booleans[1..3]);

    const ext = entry.extended orelse return error.TestExpectedExtended;
    try testing.expectEqual(@as(usize, 3), ext.bool_count);
    try testing.expectEqual(@as(usize, 2), ext.num_count);
    try testing.expectEqual(@as(usize, 3), ext.str_count);
    try testing.expectEqual(@as(usize, 8), ext.str_usage);
    try testing.expectEqual(@as(usize, 32), ext.str_limit);
    try testing.expectEqual(@as(usize, 8), ext.nameCount());
    try testing.expectEqualSlices(bool, &[_]bool{ true, false, true }, &[_]bool{ ext.boolean(0), ext.boolean(1), ext.boolean(2) });
    try testing.expectEqual(@as(i32, 1234), ext.number(0));
    try testing.expectEqual(@as(i32, -2), ext.number(1));
    try expectStringValue(ext.string(0), "one");
    try expectAbsentString(ext.string(1));
    try expectStringValue(ext.string(2), "two");
    try expectStringValue(ext.name(0), "b1");
    try expectStringValue(ext.name(2), "b3");
    try expectStringValue(ext.name(3), "n1");
    try expectStringValue(ext.name(4), "n2");
    try expectStringValue(ext.name(5), "s1");
    try expectStringValue(ext.name(7), "s3");
}

test "MAGIC (16-bit) entry trims zero counts and decodes numeric sentinels" {
    var b: Builder = .{};
    b.putU16(tt.MAGIC);
    b.putI16(2); // "t\0"
    b.putI16(0);
    b.putI16(3);
    b.putI16(0);
    b.putI16(0);
    b.add("t\x00");
    b.putI16(-1);
    b.putI16(-2);
    b.putI16(300);

    const entry = try parseEntry(b.bytes());
    try testing.expectEqualStrings("t", entry.names);
    try testing.expectEqual(@as(usize, 0), entry.bool_count);
    try testing.expectEqual(@as(usize, 3), entry.num_count);
    try testing.expectEqual(@as(usize, 0), entry.str_count);
    for (entry.booleans) |value| try testing.expectEqual(tt.Boolean.off, value);
    try testing.expectEqualSlices(i32, &[_]i32{ -1, -2, 300 }, entry.numbers[0..3]);
    for (entry.numbers[3..]) |value| try testing.expectEqual(@as(i32, -1), value);
    for (entry.strings) |value| try expectAbsentString(value);
    try testing.expect(entry.extended == null);
}

test "standard boolean bytes decode to typed states" {
    var b: Builder = .{};
    b.putU16(tt.MAGIC);
    b.putI16(2); // "t\0"
    b.putI16(5); // bool_count
    b.putI16(0);
    b.putI16(0);
    b.putI16(0);
    b.add("t\x00");
    b.add(&[_]u8{ 0, 1, 0xfe, 0xff, 2 });
    b.byte(0xaa); // even_boundary(name_size + bool_count)

    const entry = try parseEntry(b.bytes());
    try testing.expectEqual(tt.Boolean.off, entry.booleans[0]);
    try testing.expectEqual(tt.Boolean.on, entry.booleans[1]);
    try testing.expectEqual(tt.Boolean.cancelled, entry.booleans[2]);
    try testing.expectEqual(tt.Boolean.absent, entry.booleans[3]);
    // VALID_BOOLEAN rejects 2; ncurses' writer would normalize it to FALSE.
    try testing.expectEqual(tt.Boolean.off, entry.booleans[4]);
    // Slots past the header count are padded with FALSE, like read_entry.c.
    for (entry.booleans[5..]) |value| try testing.expectEqual(tt.Boolean.off, value);
    try testing.expect(entry.extended == null);
}

test "extended header with nonpositive fields is not an extension" {
    var b: Builder = .{};
    b.putU16(tt.MAGIC);
    b.putI16(2);
    b.putI16(0);
    b.putI16(0);
    b.putI16(0);
    b.putI16(0);
    b.add("t\x00");
    for (0..5) |_| b.putI16(0);

    const entry = try parseEntry(b.bytes());
    try testing.expect(entry.extended == null);
}

test "rejects malformed entries" {
    try testing.expectError(error.Truncated, parseEntry(&[_]u8{ 0x1a, 0x01 }));

    var bad_magic: Builder = .{};
    bad_magic.putU16(0x1234);
    for (0..5) |_| bad_magic.putI16(0);
    try testing.expectError(error.InvalidMagic, parseEntry(bad_magic.bytes()));

    var negative: Builder = .{};
    negative.putU16(tt.MAGIC);
    negative.putI16(-1);
    for (0..4) |_| negative.putI16(0);
    try testing.expectError(error.InvalidHeader, parseEntry(negative.bytes()));

    var too_many: Builder = .{};
    too_many.putU16(tt.MAGIC);
    too_many.putI16(2);
    too_many.putI16(45); // > BOOLCOUNT
    too_many.putI16(0);
    too_many.putI16(0);
    too_many.putI16(0);
    too_many.add("t\x00");
    try testing.expectError(error.UnsupportedCount, parseEntry(too_many.bytes()));

    var truncated: Builder = .{};
    truncated.putU16(tt.MAGIC);
    truncated.putI16(2);
    truncated.putI16(0);
    truncated.putI16(1);
    truncated.putI16(0);
    truncated.putI16(0);
    truncated.add("t\x00");
    truncated.byte(0x01); // only one byte of a needed short
    try testing.expectError(error.Truncated, parseEntry(truncated.bytes()));

    var bad_ext: Builder = .{};
    bad_ext.putU16(tt.MAGIC);
    bad_ext.putI16(2);
    bad_ext.putI16(0);
    bad_ext.putI16(0);
    bad_ext.putI16(0);
    bad_ext.putI16(0);
    bad_ext.add("t\x00");
    bad_ext.putI16(1);
    bad_ext.putI16(-1);
    bad_ext.putI16(0);
    bad_ext.putI16(0);
    bad_ext.putI16(0);
    try testing.expectError(error.InvalidExtended, parseEntry(bad_ext.bytes()));
}

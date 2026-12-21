//! In-core form of a compiled terminfo entry, shaped after TERMTYPE2.
//!
//! The parser in `read.zig` fills this value without doing any I/O and
//! without allocating: names, string values and extended raw sections are
//! plain slices borrowed from the caller's input buffer.

const std = @import("std");

/// Standard capability counts from ncurses' generated `term.h`
/// (build-wide/include/term.h: BOOLCOUNT, NUMCOUNT, STRCOUNT).
pub const BOOLCOUNT = 44;
pub const NUMCOUNT = 39;
pub const STRCOUNT = 414;

/// Limits from ncurses' `include/tic.h`.
pub const MAX_NAME_SIZE = 512;
pub const MAX_ENTRY_SIZE1 = 4096;
pub const MAX_ENTRY_SIZE2 = 32768;

/// Compiled entry magics, written in C as octal 0432 and 01036.
pub const MAGIC: u16 = 0o432;
pub const MAGIC2: u16 = 0o1036;

/// Numeric sentinels from `include/tic.h`.
pub const ABSENT_NUMERIC: i32 = -1;
pub const CANCELLED_NUMERIC: i32 = -2;

/// Compiled string offset sentinels (`IS_NEG1` and `IS_NEG2`).
pub const ABSENT_OFFSET: u16 = 0xffff;
pub const CANCELLED_OFFSET: u16 = 0xfffe;

/// Standard boolean capability state.
///
/// ncurses stores standard booleans in a signed char (`NCURSES_SBOOL`), so a
/// compiled byte carries more than true and false: 0 is `FALSE`, 1 is `TRUE`,
/// 254 is `CANCELLED_BOOLEAN` and 255 is `ABSENT_BOOLEAN` (`include/tic.h`).
/// `on` and `off` are the only values `VALID_BOOLEAN` accepts.
pub const Boolean = enum(u8) {
    /// C's `FALSE` (0).
    off = 0,
    /// C's `TRUE` (1).
    on = 1,
    /// C's `CANCELLED_BOOLEAN` (254), from a source `@` cancellation.
    cancelled = 0xfe,
    /// C's `ABSENT_BOOLEAN` (255).
    absent = 0xff,

    pub fn isTrue(self: Boolean) bool {
        return self == .on;
    }

    /// The canonical compiled byte for this state: 0, 1, 254 or 255.
    pub fn raw(self: Boolean) u8 {
        return @backingInt(self);
    }
};

pub const ABSENT_BOOLEAN: Boolean = .absent;
pub const CANCELLED_BOOLEAN: Boolean = .cancelled;

/// Decode one compiled standard-boolean byte the way ncurses keeps it.
///
/// `read_entry.c` reads the bytes verbatim into `TERMTYPE.Booleans`. Only 0
/// and 1 pass `VALID_BOOLEAN` (`include/tic.h`); 254 and 255 keep their
/// cancelled and absent sentinels. Other nonzero bytes are malformed:
/// `write_entry.c` writes `TRUE` only for exactly 1 and `FALSE` for
/// everything else, so they decode as `off`.
pub fn decodeBoolean(byte: u8) Boolean {
    return switch (byte) {
        0 => .off,
        1 => .on,
        0xfe => .cancelled,
        0xff => .absent,
        else => .off,
    };
}

pub const Magic = enum(u16) {
    /// SVr2 format, 16-bit numbers.
    magic1 = MAGIC,
    /// ncurses 6.1 format, 32-bit numbers.
    magic2 = MAGIC2,

    pub fn numberSize(self: Magic) usize {
        return switch (self) {
            .magic1 => 2,
            .magic2 => 4,
        };
    }

    pub fn maxEntrySize(self: Magic) usize {
        return switch (self) {
            .magic1 => MAX_ENTRY_SIZE1,
            .magic2 => MAX_ENTRY_SIZE2,
        };
    }
};

/// A capability string. Valid values borrow from the input buffer; the other
/// two states preserve ncurses' absent and cancelled distinctions.
pub const String = union(enum) {
    absent,
    cancelled,
    value: []const u8,

    pub fn isValid(self: String) bool {
        return switch (self) {
            .value => true,
            else => false,
        };
    }

    pub fn bytes(self: String) ?[]const u8 {
        return switch (self) {
            .value => |v| v,
            else => null,
        };
    }
};

pub const ABSENT_STRING: String = .absent;
pub const CANCELLED_STRING: String = .cancelled;

/// Extended capability section, decoded on demand from borrowed raw bytes.
///
/// `raw_numbers` and `raw_offsets` stay in the input's little-endian format;
/// the accessors convert them using the entry magic.
pub const Extended = struct {
    magic: Magic = .magic1,
    bool_count: usize = 0,
    num_count: usize = 0,
    str_count: usize = 0,
    str_usage: usize = 0,
    str_limit: usize = 0,
    raw_booleans: []const u8 = &.{},
    raw_numbers: []const u8 = &.{},
    raw_offsets: []const u8 = &.{},
    /// The extended string table, borrowed from the input.
    string_table: []const u8 = &.{},
    /// The names region at the end of the extended string table. Names
    /// offsets are relative to this region.
    names_table: []const u8 = &.{},

    pub fn nameCount(self: Extended) usize {
        return self.bool_count + self.num_count + self.str_count;
    }

    pub fn boolean(self: Extended, index: usize) bool {
        return self.raw_booleans[index] != 0;
    }

    pub fn number(self: Extended, index: usize) i32 {
        const size = self.magic.numberSize();
        return decodeNumber(self.raw_numbers[index * size ..][0..size]);
    }

    pub fn string(self: Extended, index: usize) String {
        const offset = self.raw_offsets[index * 2 ..][0..2];
        return decodeString(offset, self.string_table);
    }

    pub fn name(self: Extended, index: usize) String {
        const at = (self.str_count + index) * 2;
        const offset = self.raw_offsets[at..][0..2];
        return decodeString(offset, self.names_table);
    }
};

pub const Termtype = struct {
    /// Term names without the trailing NUL, borrowed from the input.
    names: []const u8 = &.{},
    bool_count: usize = 0,
    num_count: usize = 0,
    str_count: usize = 0,
    /// Standard capabilities. Arrays are always the full header sizes;
    /// positions past the entry's trimmed counts hold the defaults below.
    booleans: [BOOLCOUNT]Boolean = @splat(ABSENT_BOOLEAN),
    numbers: [NUMCOUNT]i32 = @splat(ABSENT_NUMERIC),
    strings: [STRCOUNT]String = @splat(ABSENT_STRING),
    extended: ?Extended = null,

    pub fn stringBytes(self: *const Termtype, index: usize) ?[]const u8 {
        return self.strings[index].bytes();
    }
};

pub fn readU16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

pub fn readU32(bytes: []const u8) u32 {
    return @as(u32, bytes[0]) |
        (@as(u32, bytes[1]) << 8) |
        (@as(u32, bytes[2]) << 16) |
        (@as(u32, bytes[3]) << 24);
}

pub fn decodeNumber(raw: []const u8) i32 {
    if (raw.len == 2) {
        const value: i16 = @bitCast(readU16(raw));
        return @as(i32, value);
    }
    return @bitCast(readU32(raw));
}

pub fn decodeString(offset_bytes: []const u8, table: []const u8) String {
    const raw = readU16(offset_bytes);
    if (raw == ABSENT_OFFSET) return ABSENT_STRING;
    if (raw == CANCELLED_OFFSET) return CANCELLED_STRING;

    const signed: i16 = @bitCast(raw);
    if (signed < 0) return ABSENT_STRING;

    const start: usize = @intCast(signed);
    if (start >= table.len) return ABSENT_STRING;

    const tail = table[start..];
    const end = std.mem.indexOfScalar(u8, tail, 0) orelse return ABSENT_STRING;
    return .{ .value = tail[0..end] };
}

test "Termtype uses the generated header counts" {
    try std.testing.expectEqual(44, BOOLCOUNT);
    try std.testing.expectEqual(39, NUMCOUNT);
    try std.testing.expectEqual(414, STRCOUNT);
    try std.testing.expectEqual(@as(usize, BOOLCOUNT), @sizeOf(@TypeOf(@as(Termtype, undefined).booleans)) / @sizeOf(Boolean));
    try std.testing.expectEqual(@as(usize, NUMCOUNT), @sizeOf(@TypeOf(@as(Termtype, undefined).numbers)) / @sizeOf(i32));
    try std.testing.expectEqual(@as(usize, STRCOUNT), @sizeOf(@TypeOf(@as(Termtype, undefined).strings)) / @sizeOf(String));

    const tt: Termtype = .{};
    try std.testing.expectEqualSlices(Boolean, &@as([BOOLCOUNT]Boolean, @splat(ABSENT_BOOLEAN)), &tt.booleans);
    try std.testing.expectEqualSlices(i32, &@as([NUMCOUNT]i32, @splat(ABSENT_NUMERIC)), &tt.numbers);
    try std.testing.expect(tt.strings[0] == .absent);
    try std.testing.expect(tt.strings[STRCOUNT - 1] == .absent);
}

test "decodeBoolean keeps the sentinel bytes ncurses stores" {
    try std.testing.expectEqual(Boolean.off, decodeBoolean(0));
    try std.testing.expectEqual(Boolean.on, decodeBoolean(1));
    try std.testing.expectEqual(Boolean.cancelled, decodeBoolean(254));
    try std.testing.expectEqual(Boolean.absent, decodeBoolean(255));
    // VALID_BOOLEAN rejects anything past 1.
    try std.testing.expectEqual(Boolean.off, decodeBoolean(2));
    try std.testing.expectEqual(Boolean.off, decodeBoolean(0x80));

    try std.testing.expect(Boolean.on.isTrue());
    try std.testing.expect(!Boolean.off.isTrue());
    try std.testing.expect(!Boolean.cancelled.isTrue());
    try std.testing.expect(!Boolean.absent.isTrue());
    try std.testing.expectEqual(@as(u8, 254), Boolean.cancelled.raw());
}

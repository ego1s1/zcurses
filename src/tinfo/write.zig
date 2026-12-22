//! No-I/O writer for compiled terminfo entries.
//!
//! Ports the entry-object half of `_nc_write_object` from ncurses
//! `ncurses/tinfo/write_entry.c` (lines 625-934): header, names, booleans
//! with the even-boundary pad, numbers with per-entry magic selection,
//! string offsets and table, trimming counts to the last meaningful entry,
//! and the extended section.
//!
//! The writer takes the reader-shaped `Termtype` and writes into a
//! caller-provided buffer. It never allocates and never touches the
//! filesystem, mirroring the reader's no-I/O, no-allocation design.

const std = @import("std");
const tt = @import("termtype.zig");

pub const Termtype = tt.Termtype;
pub const Magic = tt.Magic;
pub const String = tt.String;
pub const Extended = tt.Extended;

pub const WriteError = error{
    /// `Termtype.names` is empty.
    NoTerminalName,
    /// `Termtype.names` exceeds ncurses' `MAX_NAME_SIZE`.
    NameTooLong,
    /// The caller's output buffer cannot hold the entry.
    BufferTooSmall,
    /// The extended section is malformed or has an invalid capability name.
    InvalidExtended,
    /// A string offset or extended count does not fit its on-disk short.
    EntryTooLarge,
};

const Sink = struct {
    out: []u8,
    len: usize = 0,

    fn bytes(self: *Sink, data: []const u8) WriteError!void {
        if (data.len > self.out.len - self.len) return error.BufferTooSmall;
        @memcpy(self.out[self.len..][0..data.len], data);
        self.len += data.len;
    }

    fn byte(self: *Sink, value: u8) WriteError!void {
        if (self.len >= self.out.len) return error.BufferTooSmall;
        self.out[self.len] = value;
        self.len += 1;
    }

    fn putU16(self: *Sink, value: u16) WriteError!void {
        try self.byte(@truncate(value));
        try self.byte(@truncate(value >> 8));
    }

    fn putI16(self: *Sink, value: i16) WriteError!void {
        try self.putU16(@bitCast(value));
    }

    /// ncurses' `even_boundary`: pad with a NUL when `total` is odd.
    fn padEven(self: *Sink, total: usize) WriteError!void {
        if (total % 2 != 0) try self.byte(0);
    }
};

fn writeNumber(sink: *Sink, value: i32, magic: Magic) WriteError!void {
    const raw: u32 = @bitCast(value);
    for (0..magic.numberSize()) |i| {
        try sink.byte(@truncate(raw >> @intCast(8 * i)));
    }
}

fn extBoolean(ext: Extended, index: usize) WriteError!u8 {
    if (index >= ext.raw_booleans.len) return error.InvalidExtended;
    return ext.raw_booleans[index];
}

fn validateExtended(ext: Extended) WriteError!void {
    const short_max = std.math.maxInt(i16);
    if (ext.bool_count > short_max or
        ext.num_count > short_max or
        ext.str_count > short_max)
    {
        return error.InvalidExtended;
    }

    const raw_num_size = ext.magic.numberSize();
    if (ext.raw_booleans.len < ext.bool_count) return error.InvalidExtended;
    if (ext.raw_numbers.len < ext.num_count * raw_num_size) {
        return error.InvalidExtended;
    }

    const total = ext.bool_count + ext.num_count + ext.str_count;
    const offset_count = ext.str_count + total;
    if (ext.raw_offsets.len < offset_count * 2) return error.InvalidExtended;
}

/// Mirrors ncurses' `extended_object`: at least one extended capability is
/// present. Cancelled numbers and strings count as present; booleans count
/// only when their raw byte equals `TRUE` (1).
fn hasExtended(ext: Extended) WriteError!bool {
    for (0..ext.bool_count) |i| {
        if (try extBoolean(ext, i) == 1) return true;
    }
    for (0..ext.num_count) |i| {
        if (ext.number(i) != tt.ABSENT_NUMERIC) return true;
    }
    for (0..ext.str_count) |i| {
        if (std.meta.activeTag(ext.string(i)) != .absent) return true;
    }
    return false;
}

fn writeExtended(sink: *Sink, ext: Extended, str_size: usize, magic: Magic) WriteError!void {
    try validateExtended(ext);
    if (!try hasExtended(ext)) return;

    const total = ext.bool_count + ext.num_count + ext.str_count;
    const offset_limit = magic.maxEntrySize() / 2;
    if (total >= offset_limit or ext.str_count + total >= offset_limit) {
        return error.EntryTooLarge;
    }

    // C pads before the extended header using the standard string table size.
    try sink.padEven(str_size);

    var ext_size: usize = 0;
    for (0..ext.str_count) |i| {
        switch (ext.string(i)) {
            .value => |v| ext_size += v.len + 1,
            else => {},
        }
    }
    for (0..total) |i| {
        switch (ext.name(i)) {
            .value => |v| ext_size += v.len + 1,
            else => return error.InvalidExtended,
        }
    }

    const short_max = std.math.maxInt(i16);
    if (ext_size > short_max or ext.str_usage > short_max) {
        return error.EntryTooLarge;
    }

    try sink.putU16(@intCast(ext.bool_count));
    try sink.putU16(@intCast(ext.num_count));
    try sink.putU16(@intCast(ext.str_count));
    // The header's string-usage field is metadata rather than layout. System
    // entries on this host use the older value (all extended string and name
    // slots), while ncurses 6.4 counts only valid strings; preserving the
    // reader's stored value keeps both conventions byte-identical.
    try sink.putU16(@intCast(ext.str_usage));
    try sink.putU16(@intCast(ext_size));

    try sink.bytes(ext.raw_booleans[0..ext.bool_count]);
    try sink.padEven(ext.bool_count);

    for (0..ext.num_count) |i| {
        try writeNumber(sink, ext.number(i), magic);
    }

    var string_running: usize = 0;
    for (0..ext.str_count) |i| {
        switch (ext.string(i)) {
            .absent => try sink.putI16(-1),
            .cancelled => try sink.putI16(-2),
            .value => |v| {
                if (string_running > short_max) return error.EntryTooLarge;
                try sink.putI16(@intCast(string_running));
                string_running += v.len + 1;
            },
        }
    }
    var name_running: usize = 0;
    for (0..total) |i| {
        const v = switch (ext.name(i)) {
            .value => |value| value,
            else => return error.InvalidExtended,
        };
        if (name_running > short_max) return error.EntryTooLarge;
        try sink.putI16(@intCast(name_running));
        name_running += v.len + 1;
    }

    for (0..ext.str_count) |i| {
        switch (ext.string(i)) {
            .value => |v| {
                try sink.bytes(v);
                try sink.byte(0);
            },
            else => {},
        }
    }
    for (0..total) |i| {
        const v = switch (ext.name(i)) {
            .value => |value| value,
            else => return error.InvalidExtended,
        };
        try sink.bytes(v);
        try sink.byte(0);
    }
}

/// Write one compiled terminfo entry into `out`, returning the written slice.
pub fn writeEntry(entry: *const Termtype, out: []u8) WriteError![]const u8 {
    if (entry.names.len == 0) return error.NoTerminalName;
    if (entry.names.len > tt.MAX_NAME_SIZE) return error.NameTooLong;
    const namelen = entry.names.len + 1;

    var boolmax: usize = 0;
    for (0..tt.BOOLCOUNT) |i| {
        if (entry.booleans[i].isTrue()) boolmax = i + 1;
    }

    var need_ints = false;
    var nummax: usize = 0;
    for (0..tt.NUMCOUNT) |i| {
        if (entry.numbers[i] != tt.ABSENT_NUMERIC) {
            nummax = i + 1;
            if (entry.numbers[i] > std.math.maxInt(i16)) need_ints = true;
        }
    }
    const magic: Magic = if (need_ints) .magic2 else .magic1;

    var strmax: usize = 0;
    for (0..tt.STRCOUNT) |i| {
        if (std.meta.activeTag(entry.strings[i]) != .absent) strmax = i + 1;
    }

    const short_max = std.math.maxInt(i16);
    var str_size: usize = 0;
    for (0..strmax) |i| {
        switch (entry.strings[i]) {
            .value => |v| {
                str_size += v.len + 1;
                if (str_size > short_max) return error.EntryTooLarge;
            },
            else => {},
        }
    }

    var sink: Sink = .{ .out = out };
    try sink.putU16(@backingInt(magic));
    try sink.putU16(@intCast(@min(namelen, tt.MAX_NAME_SIZE + 1)));
    try sink.putU16(@intCast(boolmax));
    try sink.putU16(@intCast(nummax));
    try sink.putU16(@intCast(strmax));
    try sink.putU16(@intCast(str_size));

    try sink.bytes(entry.names);
    try sink.byte(0);

    // ncurses writes standard booleans as TRUE/FALSE (1/0), regardless of
    // any in-memory absent/cancelled state (write_entry.c).
    for (0..boolmax) |i| {
        try sink.byte(if (entry.booleans[i].isTrue()) 1 else 0);
    }
    try sink.padEven(namelen + boolmax);

    for (0..nummax) |i| {
        try writeNumber(&sink, entry.numbers[i], magic);
    }

    var nextfree: usize = 0;
    for (0..strmax) |i| {
        switch (entry.strings[i]) {
            .absent => try sink.putI16(-1),
            .cancelled => try sink.putI16(-2),
            .value => |v| {
                try sink.putI16(@intCast(nextfree));
                nextfree += v.len + 1;
            },
        }
    }

    for (0..strmax) |i| {
        switch (entry.strings[i]) {
            .value => |v| {
                try sink.bytes(v);
                try sink.byte(0);
            },
            else => {},
        }
    }

    if (entry.extended) |ext| {
        try writeExtended(&sink, ext, str_size, magic);
    }

    return out[0..sink.len];
}

const testing = std.testing;
const reader = @import("read.zig");
const db = @import("db.zig");

/// Resolve a system database entry over the usual roots, or skip when the
/// runner has no terminfo database for it. The caller owns the returned path.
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

test "system entries rewrite byte-identically" {
    const names = [_][]const u8{
        "xterm",
        "xterm-256color",
        "vt100",
        "screen",
        "linux",
        "tmux-256color",
    };
    var buf: [tt.MAX_ENTRY_SIZE2]u8 = undefined;

    for (names) |name| {
        const path = systemEntryPath(testing.allocator, name) catch return error.SkipZigTest;
        defer testing.allocator.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            testing.io,
            path,
            testing.allocator,
            .limited(1 << 20),
        ) catch return error.SkipZigTest;
        defer testing.allocator.free(bytes);

        const entry = try reader.parseEntry(bytes);
        const out = try writeEntry(&entry, &buf);
        try testing.expectEqual(bytes.len, out.len);
        try testing.expectEqualSlices(u8, bytes, out);
    }
}

test "synthetic MAGIC2 entry selects 32-bit magic and preserves sentinels" {
    var entry: Termtype = .{ .names = "synth|test" };
    entry.booleans[0] = .on;
    entry.booleans[37] = .on;
    entry.numbers[0] = 80;
    entry.numbers[1] = 70_000; // forces MAGIC2
    entry.numbers[2] = tt.CANCELLED_NUMERIC;
    entry.strings[0] = .{ .value = "hello" };
    entry.strings[1] = .cancelled;
    entry.strings[2] = .absent;
    entry.strings[3] = .{ .value = "world" };

    var buf: [tt.MAX_ENTRY_SIZE2]u8 = undefined;
    const out = try writeEntry(&entry, &buf);

    try testing.expectEqual(@as(u8, 0x1e), out[0]);
    try testing.expectEqual(@as(u8, 0x02), out[1]);

    const parsed = try reader.parseEntry(out);
    try testing.expectEqualStrings("synth|test", parsed.names);
    try testing.expectEqual(@as(usize, 38), parsed.bool_count);
    try testing.expectEqual(@as(usize, 3), parsed.num_count);
    try testing.expectEqual(@as(usize, 4), parsed.str_count);
    try testing.expectEqual(tt.Boolean.on, parsed.booleans[0]);
    try testing.expectEqual(tt.Boolean.on, parsed.booleans[37]);
    try testing.expectEqual(@as(i32, 80), parsed.numbers[0]);
    try testing.expectEqual(@as(i32, 70_000), parsed.numbers[1]);
    try testing.expectEqual(@as(i32, -2), parsed.numbers[2]);
    try testing.expectEqualStrings("hello", parsed.strings[0].bytes().?);
    try testing.expect(parsed.strings[1] == .cancelled);
    try testing.expect(parsed.strings[2] == .absent);
    try testing.expectEqualStrings("world", parsed.strings[3].bytes().?);
}

test "standard boolean sentinels round trip with C normalization" {
    // TRUE, CANCELLED, ABSENT, FALSE, TRUE: a compiled entry as ncurses
    // keeps it after reading raw signed-char boolean bytes.
    const input = [_]u8{
        // magic1, name_size 2, bool_count 5, num_count 0, str_count 0,
        // str_size 0.
        0x1a, 0x01, 0x02, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        't',  0,    1,    0xfe, 0xff, 0,    1,
        0, // even_boundary(name_size + bool_count)
    };

    const parsed = try reader.parseEntry(&input);
    try testing.expectEqual(tt.Boolean.on, parsed.booleans[0]);
    try testing.expectEqual(tt.Boolean.cancelled, parsed.booleans[1]);
    try testing.expectEqual(tt.Boolean.absent, parsed.booleans[2]);
    try testing.expectEqual(tt.Boolean.off, parsed.booleans[3]);
    try testing.expectEqual(tt.Boolean.on, parsed.booleans[4]);

    var buf: [tt.MAX_ENTRY_SIZE2]u8 = undefined;
    const out = try writeEntry(&parsed, &buf);

    // write_entry.c writes TRUE only for exactly TRUE and FALSE for every
    // other state, with boolmax at the last TRUE.
    const expected = [_]u8{
        0x1a, 0x01, 0x02, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        't',  0,    1,    0,    0,    0,    1,    0,
    };
    try testing.expectEqualSlices(u8, &expected, out);
}

test "trims counts to the last meaningful capability" {
    var entry: Termtype = .{ .names = "trim" };
    entry.booleans[5] = .on;
    entry.numbers[2] = -2; // cancelled still counts as written
    entry.strings[1] = .cancelled; // cancelled still counts as written

    var buf: [tt.MAX_ENTRY_SIZE2]u8 = undefined;
    const out = try writeEntry(&entry, &buf);
    const parsed = try reader.parseEntry(out);

    try testing.expectEqual(@as(usize, 6), parsed.bool_count);
    try testing.expectEqual(@as(usize, 3), parsed.num_count);
    try testing.expectEqual(@as(usize, 2), parsed.str_count);
    try testing.expectEqual(@as(i32, -2), parsed.numbers[2]);
    try testing.expect(parsed.strings[1] == .cancelled);
}

test "writer rejects empty names and small buffers" {
    var empty: Termtype = .{};
    var buf: [tt.MAX_ENTRY_SIZE2]u8 = undefined;
    try testing.expectError(error.NoTerminalName, writeEntry(&empty, &buf));

    var entry: Termtype = .{ .names = "x" };
    entry.numbers[0] = 80;
    var small: [8]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, writeEntry(&entry, &small));
}

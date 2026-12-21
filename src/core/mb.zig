//! Multibyte and wide character conversion: `_nc_mbtowc` and `_nc_wctomb`.
//! Mirrors the UTF-8 fallbacks in ncurses/widechar/widechars.c, which ncurses
//! substitutes for the system mbtowc and wctomb where the C library's
//! wide-character functions do not work. The configured `wchar_t` is 32-bit,
//! so one code point maps to one wide character.

const std = @import("std");

/// C `wchar_t` on the configured target (int on Darwin and Linux).
pub const wchar_t = c_int;

/// Longest UTF-8 encoding of one code point.
pub const max_bytes: usize = 4;

/// One decoded wide character.
pub const WideChar = struct {
    /// Code point stored in C `*pwc`.
    value: wchar_t,
    /// Input bytes consumed, the positive C return value.
    len: u3,
};

/// Decode failures; C `_nc_mbtowc` returns -1 for both.
pub const MbtowcError = error{
    /// Not valid UTF-8: bad lead byte, continuation or code point.
    InvalidUtf8,
    /// The input ends before the sequence is complete.
    Truncated,
};

/// C `_nc_mbtowc`: decode one wide character from at most `s.len` bytes.
/// Returns null for empty input, matching C's 0 return.
pub fn mbtowc(s: []const u8) MbtowcError!?WideChar {
    if (s.len == 0) return null;

    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return error.InvalidUtf8;
    if (s.len < len) return error.Truncated;

    const value: u21 = switch (len) {
        1 => s[0],
        2 => std.unicode.utf8Decode2(s[0..2].*) catch return error.InvalidUtf8,
        3 => std.unicode.utf8Decode3(s[0..3].*) catch return error.InvalidUtf8,
        4 => blk: {
            // utf8ByteSequenceLength accepts F5..F7 lead bytes, which
            // utf8Decode4 asserts against.
            if (s[0] > 0xF4) return error.InvalidUtf8;
            break :blk std.unicode.utf8Decode4(s[0..4].*) catch return error.InvalidUtf8;
        },
        else => unreachable,
    };
    return .{ .value = @intCast(value), .len = len };
}

/// Encode failures; C `_nc_wctomb` returns -1 for an invalid value and the
/// port adds NoSpace for a short output buffer.
pub const WctombError = error{
    /// Not a Unicode scalar value: negative, above U+10FFFF or a surrogate.
    InvalidWideChar,
    /// `out` is shorter than the encoded sequence.
    NoSpace,
};

/// C `_nc_wctomb`: encode one wide character as UTF-8 into `out`.
/// Returns the number of bytes written.
pub fn wctomb(out: []u8, wc: wchar_t) WctombError!u3 {
    const cp = std.math.cast(u21, wc) orelse return error.InvalidWideChar;
    const len = std.unicode.utf8CodepointSequenceLength(cp) catch return error.InvalidWideChar;
    if (out.len < len) return error.NoSpace;
    return std.unicode.utf8Encode(cp, out) catch return error.InvalidWideChar;
}

test "mbtowc and wctomb round trip ASCII two three and four byte input" {
    const Sample = struct { cp: u21, text: []const u8 };
    const samples = [_]Sample{
        .{ .cp = 'A', .text = "A" },
        .{ .cp = 0xE9, .text = "\xC3\xA9" }, // e acute
        .{ .cp = 0x6F22, .text = "\xE6\xBC\xA2" }, // CJK han
        .{ .cp = 0x1F600, .text = "\xF0\x9F\x98\x80" }, // emoji
    };
    for (samples) |sample| {
        var buf: [max_bytes]u8 = undefined;
        const written = try wctomb(&buf, @intCast(sample.cp));
        try std.testing.expectEqual(@as(u3, @intCast(sample.text.len)), written);
        try std.testing.expectEqualStrings(sample.text, buf[0..written]);

        const decoded = (try mbtowc(buf[0..written])) orelse unreachable;
        try std.testing.expectEqual(@as(wchar_t, @intCast(sample.cp)), decoded.value);
        try std.testing.expectEqual(written, decoded.len);

        // Trailing bytes after the sequence are not consumed.
        var padded: [max_bytes + 1]u8 = undefined;
        @memcpy(padded[0..written], buf[0..written]);
        padded[written] = 'z';
        const first = (try mbtowc(&padded)) orelse unreachable;
        try std.testing.expectEqual(written, first.len);
        try std.testing.expectEqual(decoded.value, first.value);
    }
}

test "mbtowc rejects invalid UTF-8" {
    const invalid = [_][]const u8{
        "\x80", // bare continuation
        "\xC0\xAF", // overlong
        "\xED\xA0\x80", // surrogate
        "\xF5\x80\x80\x80", // lead byte above the U+10FFFF range
        "\xE6\x28\xA2", // bad continuation
        "\xFF", // not a lead byte
    };
    for (invalid) |bytes| {
        try std.testing.expectError(error.InvalidUtf8, mbtowc(bytes));
    }

    const truncated = [_][]const u8{
        "\xE6",
        "\xE6\xBC",
        "\xF0\x9F\x98",
    };
    for (truncated) |bytes| {
        try std.testing.expectError(error.Truncated, mbtowc(bytes));
    }

    // Empty input is C's 0 return, not an error.
    try std.testing.expectEqual(@as(?WideChar, null), try mbtowc(""));
}

test "wctomb rejects non-scalar values and short buffers" {
    var buf: [max_bytes]u8 = undefined;
    try std.testing.expectError(error.InvalidWideChar, wctomb(&buf, -1));
    try std.testing.expectError(error.InvalidWideChar, wctomb(&buf, 0x110000));
    try std.testing.expectError(error.InvalidWideChar, wctomb(&buf, 0xD800));
    try std.testing.expectError(error.NoSpace, wctomb(buf[0..1], 0x6F22));

    // NUL is a normal one-byte character.
    try std.testing.expectEqual(@as(u3, 1), try wctomb(&buf, 0));
    try std.testing.expectEqual(@as(u8, 0), buf[0]);
}

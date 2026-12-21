//! Wide-character cell conversion: `setcchar` and `getcchar`, plus the
//! continuation-cell tags stored in a cell's attribute word.
//! Mirrors ncurses/widechar/lib_cchar.c and the WidecExt, SetAttr and SetPair
//! macros in ncurses/curses.priv.h (CCHARW_MAX=5, NCURSES_EXT_COLORS enabled).

const std = @import("std");
const attr = @import("attr.zig");
const cell = @import("cell.zig");

pub const cchar_t = cell.cchar_t;
pub const wchar_t = cell.wchar_t;
pub const attr_t = attr.attr_t;

/// C `NCURSES_PAIRS_T` (short in the configured build).
pub const pair_t = i16;

/// Configured CCHARW_MAX.
pub const CCHARW_MAX: usize = cell.default_ccharw_max;

/// Width of one wide character: C `_nc_wacs_width`, which is `wcwidth` on
/// POSIX. No width table is part of this slice, so the caller supplies the
/// policy; tests use a small deterministic table.
pub const WidthFn = *const fn (wchar_t) c_int;

/// Errors of the wide-cell conversions. Each variant is one C ERR branch.
pub const CcharError = error{
    /// setcchar: the first character of a multi-character string has
    /// negative width.
    NegativeWidth,
    /// setcchar or getcchar: the color pair number is negative.
    NegativePair,
    /// getcchar: the output buffer cannot hold the wide string and its NUL.
    BufferTooSmall,
};

/// C `WidecExt`: the continuation tag in the low character bits of a cell.
pub fn widecExt(c: cchar_t) u8 {
    return @truncate(c.attr & attr.A_CHARTEXT);
}

/// C `isWidecBase`: tag 1 marks the base cell of a wide character.
pub fn isWidecBase(c: cchar_t) bool {
    return widecExt(c) == 1;
}

/// C `isWidecExt`: tags 2 through 31 mark the continuation cells.
pub fn isWidecExt(c: cchar_t) bool {
    const tag = widecExt(c);
    return tag > 1 and tag < 32;
}

/// C `SetWidecExt`: tag a cell as the base (ext 0) or the ext-th continuation
/// cell of a wide character. The stored tag is ext + 1.
pub fn setWidecExt(c: *cchar_t, ext: u8) void {
    c.attr = (c.attr & ~@as(attr_t, attr.A_CHARTEXT)) | (@as(attr_t, ext) + 1);
}

/// C `SetAttr`: replace the attribute flags, keeping the continuation tag.
pub fn setAttr(c: *cchar_t, a: attr_t) void {
    c.attr = (a & attr.A_ATTRIBUTES) | @as(attr_t, widecExt(c.*));
}

/// C `SetPair`: store the pair in ext_color and mirror it in the color field.
/// As in C, the mirror caps above 255 and keeps the low byte of the value, so
/// negative pairs mirror their two's complement byte.
pub fn setPair(c: *cchar_t, pair: i32) void {
    c.ext_color = pair;
    const capped: i32 = @min(pair, 255);
    const mirror: u8 = @truncate(@as(u32, @bitCast(capped)));
    c.attr = (c.attr & ~attr.A_COLOR) | attr.ColorPair(mirror);
}

/// C `GetPair`: ext_color when set, otherwise the attr color field.
pub fn getPair(c: cchar_t) i32 {
    return if (c.ext_color != 0) c.ext_color else @as(i32, attr.PairNumber(c.attr));
}

/// C `limit_PAIRS`: clamp to the NCURSES_PAIRS_T range (-32767..32767).
pub fn limitPairs(n: i32) pair_t {
    const max: i32 = std.math.maxInt(pair_t);
    if (n > max) return @intCast(max);
    if (n < -max) return @intCast(-max);
    return @intCast(n);
}

/// C `setcchar`: build a wide cell from a NUL-terminated wide string.
/// At most CCHARW_MAX characters are stored, and everything from the first
/// following spacing character on is dropped, so only the base and its
/// non-spacing marks remain. Attributes go to the cell's attribute word and
/// the pair to ext_color, mirrored in the color field. C's `opts` extended
/// pair is passed as `pair`.
pub fn setcchar(
    wcval: *cchar_t,
    wch: []const wchar_t,
    attrs: attr_t,
    pair: i32,
    width: WidthFn,
) CcharError!void {
    const full_len = nulLen(wch);
    if (full_len > 1 and width(wch[0]) < 0) return error.NegativeWidth;
    if (pair < 0) return error.NegativePair;

    var len: usize = @min(full_len, CCHARW_MAX);
    var i: usize = 1;
    while (i < len) : (i += 1) {
        if (width(wch[i]) != 0) {
            len = i;
            break;
        }
    }

    wcval.* = std.mem.zeroes(cchar_t);
    if (len != 0) {
        setAttr(wcval, attrs);
        setPair(wcval, pair);
        @memcpy(wcval.chars[0..len], wch[0..len]);
    }
}

/// C `getcchar(wcval, NULL, ...)`: required wide buffer length. A cell whose
/// string is shorter than CCHARW_MAX needs len + 1 for the NUL; a full cell
/// reports exactly CCHARW_MAX even though getcchar then needs one more.
pub fn getccharLen(wcval: *const cchar_t) usize {
    const len = nulLen(&wcval.chars);
    return if (len < CCHARW_MAX) len + 1 else CCHARW_MAX;
}

pub const GetccharResult = struct {
    /// Wide characters written, excluding the NUL.
    len: usize,
    /// Attribute word stored in the cell (A_ATTRIBUTES).
    attrs: attr_t,
    /// Color pair clamped to NCURSES_PAIRS_T.
    pair: pair_t,
    /// Color pair as stored, before clamping (C extended pair).
    ext_pair: i32,
};

/// C `getcchar`: copy the cell's wide string into `wch` with a terminating
/// NUL and report its attributes and pair. `wch.len` must be at least
/// `getccharLen` (CCHARW_MAX + 1 for a full cell). The C branch that rejects
/// null attrs/pair out parameters is not representable; C's `opts` extended
/// pair is returned as `ext_pair`. On error.NegativePair, as in C, the string
/// has already been written.
pub fn getcchar(wcval: *const cchar_t, wch: []wchar_t) CcharError!GetccharResult {
    const len = nulLen(&wcval.chars);
    if (wch.len < len + 1) return error.BufferTooSmall;

    const ext_pair = getPair(wcval.*);
    const pair = limitPairs(ext_pair);
    @memcpy(wch[0..len], wcval.chars[0..len]);
    wch[len] = 0;

    if (pair < 0) return error.NegativePair;
    return .{
        .len = len,
        .attrs = attr.AttrOf(wcval.attr),
        .pair = pair,
        .ext_pair = ext_pair,
    };
}

/// Length of a NUL-terminated wide string inside a slice: C `wcslen`, or
/// `wcsnlen` when the slice is the CCHARW_MAX cell field.
fn nulLen(chars: []const wchar_t) usize {
    return std.mem.indexOfScalar(wchar_t, chars, 0) orelse chars.len;
}

/// Deterministic stand-in for wcwidth: control characters are -1, combining
/// marks are 0, CJK ideographs are 2, everything else is 1.
fn testWidth(ch: wchar_t) c_int {
    if (ch == 0) return 0;
    if (ch < 0x20 or (ch >= 0x7f and ch < 0xa0)) return -1;
    if (ch >= 0x0300 and ch <= 0x036f) return 0;
    if (ch >= 0x4e00 and ch <= 0x9fff) return 2;
    return 1;
}

test "setcchar truncates at the first following spacing character" {
    var c: cchar_t = undefined;

    // Base plus two combining marks, then a spacing character: 'b' and the
    // mark after it are dropped.
    const mixed = [_]wchar_t{ 'a', 0x0301, 0x0302, 'b', 0x0303 };
    try setcchar(&c, &mixed, attr.A_BOLD, 1, testWidth);
    try std.testing.expectEqual(@as(wchar_t, 'a'), c.chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 0x0301), c.chars[1]);
    try std.testing.expectEqual(@as(wchar_t, 0x0302), c.chars[2]);
    try std.testing.expectEqual(@as(wchar_t, 0), c.chars[3]);
    try std.testing.expectEqual(@as(wchar_t, 0), c.chars[4]);

    // Only the base is kept when the next character is already spacing.
    try setcchar(&c, &[_]wchar_t{ 'x', 'y' }, 0, 0, testWidth);
    try std.testing.expectEqual(@as(wchar_t, 'x'), c.chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 0), c.chars[1]);

    // A spacing base is still accepted on its own.
    try setcchar(&c, &[_]wchar_t{0x6f22}, 0, 0, testWidth);
    try std.testing.expectEqual(@as(wchar_t, 0x6f22), c.chars[0]);
}

test "setcchar stores at most CCHARW_MAX characters" {
    var c: cchar_t = undefined;
    const long = [_]wchar_t{ 'a', 0x0301, 0x0302, 0x0303, 0x0304, 0x0305, 'z' };
    try setcchar(&c, &long, 0, 0, testWidth);
    try std.testing.expectEqual(@as(wchar_t, 'a'), c.chars[0]);
    try std.testing.expectEqual(@as(wchar_t, 0x0304), c.chars[4]);
    // No NUL fits, so the length query reports the full CCHARW_MAX.
    try std.testing.expectEqual(CCHARW_MAX, getccharLen(&c));
}

test "five character grapheme round trips through setcchar and getcchar" {
    const grapheme = [_]wchar_t{ 'e', 0x0301, 0x0302, 0x0303, 0x0304 };
    var c: cchar_t = undefined;
    try setcchar(&c, &grapheme, attr.A_BOLD | attr.A_UNDERLINE, 7, testWidth);

    try std.testing.expectEqual(CCHARW_MAX, getccharLen(&c));
    var out: [CCHARW_MAX + 1]wchar_t = undefined;
    const got = try getcchar(&c, &out);
    try std.testing.expectEqual(@as(usize, CCHARW_MAX), got.len);
    try std.testing.expectEqualSlices(wchar_t, &grapheme, out[0..CCHARW_MAX]);
    try std.testing.expectEqual(@as(wchar_t, 0), out[CCHARW_MAX]);
    try std.testing.expectEqual(@as(pair_t, 7), got.pair);
}

test "setcchar stores attributes and pair, getcchar returns them" {
    const flags = attr.A_BOLD | attr.A_UNDERLINE | attr.A_REVERSE;
    var c: cchar_t = undefined;
    try setcchar(&c, &[_]wchar_t{'Q'}, flags, 42, testWidth);

    // Same result as C SetAttr followed by SetPair.
    try std.testing.expectEqual(flags | attr.ColorPair(42), c.attr);
    try std.testing.expectEqual(@as(c_int, 42), c.ext_color);

    var out: [CCHARW_MAX + 1]wchar_t = undefined;
    const got = try getcchar(&c, &out);
    try std.testing.expectEqual(flags | attr.ColorPair(42), got.attrs);
    try std.testing.expectEqual(@as(pair_t, 42), got.pair);
    try std.testing.expectEqual(@as(i32, 42), got.ext_pair);
}

test "extended pair keeps ext_color and clamps the attr field" {
    var c: cchar_t = undefined;
    try setcchar(&c, &[_]wchar_t{'Q'}, 0, 70000, testWidth);
    try std.testing.expectEqual(@as(c_int, 70000), c.ext_color);
    try std.testing.expectEqual(attr.ColorPair(255), c.attr);

    var out: [CCHARW_MAX + 1]wchar_t = undefined;
    const got = try getcchar(&c, &out);
    try std.testing.expectEqual(@as(i32, 70000), got.ext_pair);
    try std.testing.expectEqual(@as(pair_t, 32767), got.pair);
}

test "setcchar rejects negative pair and negative leading width" {
    var c: cchar_t = std.mem.zeroes(cchar_t);
    c.chars[0] = 'k';

    try std.testing.expectError(
        error.NegativePair,
        setcchar(&c, &[_]wchar_t{'a'}, 0, -1, testWidth),
    );
    // Rejections leave the cell untouched.
    try std.testing.expectEqual(@as(wchar_t, 'k'), c.chars[0]);

    // A control character alone is accepted, as in C.
    try setcchar(&c, &[_]wchar_t{0x01}, 0, 0, testWidth);
    try std.testing.expectEqual(@as(wchar_t, 0x01), c.chars[0]);

    try std.testing.expectError(
        error.NegativeWidth,
        setcchar(&c, &[_]wchar_t{ 0x01, 'a' }, 0, 0, testWidth),
    );
    try std.testing.expectEqual(@as(wchar_t, 0x01), c.chars[0]);
}

test "setcchar with an empty wide string writes a zero cell" {
    var c: cchar_t = .{
        .attr = attr.A_BOLD,
        .chars = .{ 'x', 0, 0, 0, 0 },
        .ext_color = 9,
    };
    try setcchar(&c, &[_]wchar_t{0}, attr.A_BOLD, 9, testWidth);
    try std.testing.expectEqual(std.mem.zeroes(cchar_t), c);
}

test "getcchar length query and NUL termination" {
    var c: cchar_t = undefined;
    try setcchar(&c, &[_]wchar_t{ 'a', 0x0301 }, 0, 0, testWidth);

    // Two stored characters need length 3 (2 + NUL).
    try std.testing.expectEqual(@as(usize, 3), getccharLen(&c));
    var too_small: [2]wchar_t = undefined;
    try std.testing.expectError(error.BufferTooSmall, getcchar(&c, &too_small));

    var out: [3]wchar_t = undefined;
    const got = try getcchar(&c, &out);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(@as(wchar_t, 'a'), out[0]);
    try std.testing.expectEqual(@as(wchar_t, 0x0301), out[1]);
    try std.testing.expectEqual(@as(wchar_t, 0), out[2]);

    // Empty cell: length 1, just the NUL.
    const empty = std.mem.zeroes(cchar_t);
    try std.testing.expectEqual(@as(usize, 1), getccharLen(&empty));
    var one: [1]wchar_t = undefined;
    const empty_got = try getcchar(&empty, &one);
    try std.testing.expectEqual(@as(usize, 0), empty_got.len);
    try std.testing.expectEqual(@as(wchar_t, 0), one[0]);

    // Full cell: the length query reports CCHARW_MAX but the NUL needs one
    // more slot.
    var full: cchar_t = undefined;
    try setcchar(&full, &[_]wchar_t{ 'a', 0x0301, 0x0302, 0x0303, 0x0304 }, 0, 0, testWidth);
    try std.testing.expectEqual(CCHARW_MAX, getccharLen(&full));
    var five: [CCHARW_MAX]wchar_t = undefined;
    try std.testing.expectError(error.BufferTooSmall, getcchar(&full, &five));
    var six: [CCHARW_MAX + 1]wchar_t = undefined;
    _ = try getcchar(&full, &six);
    try std.testing.expectEqual(@as(wchar_t, 0), six[CCHARW_MAX]);
}

test "getcchar reports a negative clamped pair after copying" {
    var c = std.mem.zeroes(cchar_t);
    c.ext_color = -5;
    var out: [CCHARW_MAX + 1]wchar_t = undefined;
    try std.testing.expectError(error.NegativePair, getcchar(&c, &out));
    try std.testing.expectEqual(@as(wchar_t, 0), out[0]);
}

test "continuation tags mark base and extension cells" {
    var base = std.mem.zeroes(cchar_t);
    setWidecExt(&base, 0);
    try std.testing.expectEqual(@as(u8, 1), widecExt(base));
    try std.testing.expect(isWidecBase(base));
    try std.testing.expect(!isWidecExt(base));

    var first_ext = std.mem.zeroes(cchar_t);
    setWidecExt(&first_ext, 1);
    try std.testing.expectEqual(@as(u8, 2), widecExt(first_ext));
    try std.testing.expect(isWidecExt(first_ext));
    try std.testing.expect(!isWidecBase(first_ext));

    var last_ext = std.mem.zeroes(cchar_t);
    setWidecExt(&last_ext, 30);
    try std.testing.expectEqual(@as(u8, 31), widecExt(last_ext));
    try std.testing.expect(isWidecExt(last_ext));

    // Tag 32 is outside the extension range, as in C.
    var beyond = std.mem.zeroes(cchar_t);
    setWidecExt(&beyond, 31);
    try std.testing.expectEqual(@as(u8, 32), widecExt(beyond));
    try std.testing.expect(!isWidecExt(beyond));

    // Re-tagging replaces the old tag and keeps attribute flags.
    var tagged = std.mem.zeroes(cchar_t);
    tagged.attr = attr.A_BOLD;
    setWidecExt(&tagged, 2);
    try std.testing.expectEqual(attr.A_BOLD | 3, tagged.attr);
    setWidecExt(&tagged, 0);
    try std.testing.expectEqual(attr.A_BOLD | 1, tagged.attr);

    // SetAttr preserves the tag, as the C macro does.
    setAttr(&tagged, attr.A_UNDERLINE);
    try std.testing.expectEqual(attr.A_UNDERLINE | 1, tagged.attr);
    try std.testing.expect(isWidecBase(tagged));
}

test "get pair prefers ext_color and falls back to the attr field" {
    var c = std.mem.zeroes(cchar_t);
    c.attr = attr.ColorPair(9);
    try std.testing.expectEqual(@as(i32, 9), getPair(c));
    c.ext_color = 300;
    try std.testing.expectEqual(@as(i32, 300), getPair(c));

    // SetPair mirrors the low byte of the pair into the attr color field.
    setPair(&c, 70000);
    try std.testing.expectEqual(@as(i32, 70000), c.ext_color);
    try std.testing.expectEqual(@as(u8, 255), attr.PairNumber(c.attr));
    setPair(&c, -5);
    try std.testing.expectEqual(@as(i32, -5), getPair(c));
    try std.testing.expectEqual(@as(u8, 0xFB), attr.PairNumber(c.attr));
}

test "limit pairs clamps like LIMIT_TYPED" {
    try std.testing.expectEqual(@as(pair_t, 0), limitPairs(0));
    try std.testing.expectEqual(@as(pair_t, 32767), limitPairs(32767));
    try std.testing.expectEqual(@as(pair_t, 32767), limitPairs(32768));
    try std.testing.expectEqual(@as(pair_t, -32767), limitPairs(-32767));
    try std.testing.expectEqual(@as(pair_t, -32767), limitPairs(-32768));
    try std.testing.expectEqual(@as(pair_t, -32767), limitPairs(-70000));
}

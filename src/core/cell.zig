//! Cell domain for ncurses: `cchar_t` layout with compile-time CCHARW_MAX.
//! Mirrors include/curses.h.in and the configured build-wide/include/curses.h
//! (CCHARW_MAX=5, NCURSES_EXT_COLORS enabled, NCURSES_CH_T=cchar_t).

const std = @import("std");
const attr = @import("attr.zig");

pub const chtype = attr.chtype;
pub const attr_t = attr.attr_t;

/// C `wchar_t` on the configured target (int on Darwin and Linux).
pub const wchar_t = c_int;

/// Measured CCHARW_MAX from build-wide/include/curses.h.
pub const default_ccharw_max: usize = 5;

/// `cchar_t` layout with `ccharw_max` wide character slots.
pub fn CcharT(comptime ccharw_max: usize) type {
    if (ccharw_max == 0) @compileError("CCHARW_MAX must be at least 1");
    return extern struct {
        attr: attr_t,
        chars: [ccharw_max]wchar_t,
        ext_color: c_int,
    };
}

/// Configured wide cell (CCHARW_MAX = default_ccharw_max, ext colors on).
pub const cchar_t = CcharT(default_ccharw_max);

/// ncurses internal cell alias (NCURSES_CH_T expands to cchar_t).
pub const NCURSES_CH_T = cchar_t;

test "chtype pack and unpack round trip" {
    const attrs: attr_t = attr.A_BOLD | attr.A_UNDERLINE | attr.A_REVERSE;
    const pair: u8 = 42;
    const ch: u8 = 'A';

    const packed_cell = attr.Pack(ch, attrs, pair);
    try std.testing.expectEqual(ch, attr.CharOf(packed_cell));
    try std.testing.expectEqual(attrs | attr.ColorPair(pair), attr.AttrOf(packed_cell));
    try std.testing.expectEqual(pair, attr.PairNumber(packed_cell));

    const unpacked = attr.Unpack(packed_cell);
    try std.testing.expectEqual(
        attr.Unpacked{ .ch = ch, .attrs = attrs | attr.ColorPair(pair), .pair = pair },
        unpacked,
    );
    try std.testing.expectEqual(packed_cell, attr.Pack(unpacked.ch, unpacked.attrs, unpacked.pair));

    // Unpack followed by Pack reproduces every boundary word bit for bit.
    const samples = [_]chtype{
        0,
        0xFFFFFFFF,
        0xDEADBEEF,
        attr.A_CHARTEXT | attr.A_NORMAL,
        attr.A_ITALIC | attr.ColorPair(255),
    };
    for (samples) |word| {
        const u = attr.Unpack(word);
        try std.testing.expectEqual(word, attr.Pack(u.ch, u.attrs, u.pair));
        try std.testing.expectEqual(word, attr.ColorPair(attr.PairNumber(word)) |
            attr.CharOf(word) | (attr.AttrOf(word) & attr.flag_mask));
    }
}

test "pair mask tests" {
    try std.testing.expectEqual(@as(chtype, 0x000000FF), attr.A_CHARTEXT);
    try std.testing.expectEqual(@as(chtype, 0x0000FF00), attr.A_COLOR);
    try std.testing.expectEqual(@as(chtype, 0xFFFFFF00), attr.A_ATTRIBUTES);
    try std.testing.expectEqual(@as(chtype, 0), attr.A_NORMAL);
    try std.testing.expectEqual(@as(chtype, 1 << 16), attr.A_STANDOUT);
    try std.testing.expectEqual(@as(chtype, 1 << 31), attr.A_ITALIC);

    // COLOR_PAIR keeps only the eight-bit pair field.
    try std.testing.expectEqual(@as(chtype, 0), attr.ColorPair(0));
    try std.testing.expectEqual(@as(chtype, 0x00000100), attr.ColorPair(1));
    try std.testing.expectEqual(@as(chtype, 0x0000FF00), attr.ColorPair(255));

    // PAIR_NUMBER masks off character and attribute bits.
    const noisy: chtype = attr.A_BOLD | attr.A_CHARTEXT | 0x0000AB00;
    try std.testing.expectEqual(@as(u8, 0xAB), attr.PairNumber(noisy));
    try std.testing.expectEqual(@as(u8, 0xFF), attr.PairNumber(0xFFFFFFFF));
    try std.testing.expectEqual(@as(u8, 0xFF), attr.PairNumber(attr.A_ATTRIBUTES));
    try std.testing.expectEqual(@as(u8, 0), attr.PairNumber(attr.flag_mask));
    try std.testing.expectEqual(@as(chtype, 0), attr.ColorPair(0xAB) & attr.flag_mask);
}

test "cell layout matches generated curses.h" {
    try std.testing.expectEqual(@as(usize, 5), default_ccharw_max);
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(chtype));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(attr_t));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(wchar_t));
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(cchar_t));
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(NCURSES_CH_T));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(cchar_t, "attr"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(cchar_t, "chars"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(cchar_t, "ext_color"));

    // The wide character count is a comptime parameter.
    const Wide9 = CcharT(9);
    try std.testing.expectEqual(@as(usize, 44), @sizeOf(Wide9));

    std.debug.print(
        "zig sizeof(cchar_t)={d} sizeof(chtype)={d} sizeof(attr_t)={d} sizeof(wchar_t)={d} CCHARW_MAX={d}\n",
        .{ @sizeOf(cchar_t), @sizeOf(chtype), @sizeOf(attr_t), @sizeOf(wchar_t), default_ccharw_max },
    );
}

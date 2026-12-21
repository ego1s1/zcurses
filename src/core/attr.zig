//! Attribute domain for ncurses cells: `chtype` bit packing and attribute flags.
//! Derived from include/curses.h.in (NCURSES_ATTR_SHIFT, NCURSES_BITS, A_*,
//! COLOR_PAIR, PAIR_NUMBER).

/// Packed character, attribute flags and color pair word (C `chtype`).
pub const chtype = u32;

/// Attribute word stored on windows (C `attr_t`, same width as `chtype`).
pub const attr_t = chtype;

/// NCURSES_ATTR_SHIFT: attribute and color bits start above the character byte.
pub const attr_shift: u5 = 8;

fn bits(mask: chtype, shift: u5) chtype {
    return mask << (shift + attr_shift);
}

/// A_CHARTEXT: low character byte.
pub const char_mask: chtype = bits(1, 0) - 1;

/// A_COLOR: eight-bit color pair field.
pub const color_mask: chtype = bits((@as(chtype, 1) << 8) - 1, 0);

/// A_ATTRIBUTES: every non-character bit, including the color pair field.
pub const attributes_mask: chtype = bits(~@as(chtype, 0), 0);

/// Attribute flag bits only, excluding character and color pair fields.
pub const flag_mask: chtype = attributes_mask & ~color_mask;

pub const A_NORMAL: chtype = 0;
pub const A_ATTRIBUTES: chtype = attributes_mask;
pub const A_CHARTEXT: chtype = char_mask;
pub const A_COLOR: chtype = color_mask;
pub const A_STANDOUT: chtype = bits(1, 8);
pub const A_UNDERLINE: chtype = bits(1, 9);
pub const A_REVERSE: chtype = bits(1, 10);
pub const A_BLINK: chtype = bits(1, 11);
pub const A_DIM: chtype = bits(1, 12);
pub const A_BOLD: chtype = bits(1, 13);
pub const A_ALTCHARSET: chtype = bits(1, 14);
pub const A_INVIS: chtype = bits(1, 15);
pub const A_PROTECT: chtype = bits(1, 16);
pub const A_HORIZONTAL: chtype = bits(1, 17);
pub const A_LEFT: chtype = bits(1, 18);
pub const A_LOW: chtype = bits(1, 19);
pub const A_RIGHT: chtype = bits(1, 20);
pub const A_TOP: chtype = bits(1, 21);
pub const A_VERTICAL: chtype = bits(1, 22);
pub const A_ITALIC: chtype = bits(1, 23);

/// COLOR_PAIR(n): place an eight-bit pair number in the color field.
pub fn ColorPair(pair: u8) chtype {
    return @as(chtype, pair) << attr_shift;
}

/// Extract the low character byte (A_CHARTEXT).
pub fn CharOf(c: chtype) u8 {
    return @truncate(c & A_CHARTEXT);
}

/// Extract all non-character bits (A_ATTRIBUTES, including color pair bits).
pub fn AttrOf(c: chtype) attr_t {
    return c & A_ATTRIBUTES;
}

/// Extract the color pair field (PAIR_NUMBER).
pub fn PairNumber(c: chtype) u8 {
    return @truncate((c & A_COLOR) >> attr_shift);
}

pub const Unpacked = struct {
    ch: u8,
    attrs: attr_t,
    pair: u8,
};

/// Pack character, attributes and color pair into a `chtype`.
/// Color bits in `attrs` are dropped so `pair` supplies the color field.
pub fn Pack(ch: u8, attrs: attr_t, pair: u8) chtype {
    return (@as(chtype, ch) & A_CHARTEXT) |
        (attrs & flag_mask) |
        ColorPair(pair);
}

/// Split a `chtype` into its character, attribute word and pair number.
pub fn Unpack(c: chtype) Unpacked {
    return .{
        .ch = CharOf(c),
        .attrs = AttrOf(c),
        .pair = PairNumber(c),
    };
}

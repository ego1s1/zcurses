//! Compiled-in fallback terminal entries.
//!
//! Follows ncurses' `MKfallback.sh`: `FALLBACK` names the entries compiled
//! into the library, each entry carries its terminfo name list, and lookup
//! selects the first entry whose name list matches the requested name.
//! Real ncurses generates full entries with `infocmp -e` from the database;
//! this table is intentionally small and fills only the capabilities needed
//! to address and clear a screen, so it can be built without a terminfo
//! database at build time.
//!
//! The data here is independent of the in-core Termtype: consumers (see
//! `setup.zig`) materialize an entry into their own representation.

const std = @import("std");

/// Terminal types compiled in as fallbacks. Kept in sync with `entries`
/// below (checked by a test).
pub const FALLBACK = [_][]const u8{
    "xterm",
    "xterm-256color",
    "screen",
    "vt100",
    "linux",
    "ansi",
};

/// Capability indices into the generated `term.h` tables, named with the
/// terminfo short names.
pub const caps = struct {
    pub const booleans = struct {
        pub const am = 1; // auto_right_margin
        pub const xenl = 4; // eat_newline_glitch
    };
    pub const numbers = struct {
        pub const cols = 0;
        pub const lines = 2;
        pub const colors = 13;
        pub const pairs = 14;
    };
    pub const strings = struct {
        pub const bel = 1;
        pub const cr = 2;
        pub const clear = 5;
        pub const el = 6;
        pub const ed = 7;
        pub const cup = 10;
        pub const cud1 = 11;
        pub const civis = 13;
        pub const cub1 = 14;
        pub const cnorm = 16;
        pub const cuf1 = 17;
        pub const cuu1 = 19;
        pub const smcup = 28;
        pub const rmcup = 40;
        pub const kbs = 55;
        pub const rmkx = 88;
        pub const smkx = 89;
        pub const ht = 134;
    };
};

pub const BoolCap = struct { index: usize, value: bool = true };
pub const NumCap = struct { index: usize, value: i32 };
pub const StrCap = struct { index: usize, value: []const u8 };

/// One fallback entry: the terminfo name list plus selected capabilities.
pub const Entry = struct {
    names: []const u8,
    booleans: []const BoolCap = &.{},
    numbers: []const NumCap = &.{},
    strings: []const StrCap = &.{},
};

const ansi_cup = "\x1b[%i%p1%d;%p2%dH";

const xterm_strings = [_]StrCap{
    .{ .index = caps.strings.bel, .value = "\x07" },
    .{ .index = caps.strings.cr, .value = "\r" },
    .{ .index = caps.strings.clear, .value = "\x1b[H\x1b[2J" },
    .{ .index = caps.strings.el, .value = "\x1b[K" },
    .{ .index = caps.strings.ed, .value = "\x1b[J" },
    .{ .index = caps.strings.cup, .value = ansi_cup },
    .{ .index = caps.strings.cud1, .value = "\n" },
    .{ .index = caps.strings.civis, .value = "\x1b[?25l" },
    .{ .index = caps.strings.cub1, .value = "\x08" },
    .{ .index = caps.strings.cnorm, .value = "\x1b[?25h" },
    .{ .index = caps.strings.cuf1, .value = "\x1b[C" },
    .{ .index = caps.strings.cuu1, .value = "\x1b[A" },
    .{ .index = caps.strings.smcup, .value = "\x1b[?1049h" },
    .{ .index = caps.strings.rmcup, .value = "\x1b[?1049l" },
    .{ .index = caps.strings.kbs, .value = "\x7f" },
    .{ .index = caps.strings.rmkx, .value = "\x1b[?1l\x1b>" },
    .{ .index = caps.strings.smkx, .value = "\x1b[?1h\x1b=" },
    .{ .index = caps.strings.ht, .value = "\t" },
};

const screen_strings = [_]StrCap{
    .{ .index = caps.strings.bel, .value = "\x07" },
    .{ .index = caps.strings.cr, .value = "\r" },
    .{ .index = caps.strings.clear, .value = "\x1b[H\x1b[J" },
    .{ .index = caps.strings.el, .value = "\x1b[K" },
    .{ .index = caps.strings.ed, .value = "\x1b[J" },
    .{ .index = caps.strings.cup, .value = ansi_cup },
    .{ .index = caps.strings.cud1, .value = "\n" },
    .{ .index = caps.strings.civis, .value = "\x1b[?25l" },
    .{ .index = caps.strings.cub1, .value = "\x08" },
    .{ .index = caps.strings.cnorm, .value = "\x1b[?25h" },
    .{ .index = caps.strings.cuf1, .value = "\x1b[C" },
    .{ .index = caps.strings.cuu1, .value = "\x1b[A" },
    .{ .index = caps.strings.smcup, .value = "\x1b[?1049h" },
    .{ .index = caps.strings.rmcup, .value = "\x1b[?1049l" },
    .{ .index = caps.strings.kbs, .value = "\x7f" },
    .{ .index = caps.strings.rmkx, .value = "\x1b[?1l\x1b>" },
    .{ .index = caps.strings.smkx, .value = "\x1b[?1h\x1b=" },
    .{ .index = caps.strings.ht, .value = "\t" },
};

const vt100_strings = [_]StrCap{
    .{ .index = caps.strings.bel, .value = "\x07" },
    .{ .index = caps.strings.cr, .value = "\r" },
    .{ .index = caps.strings.clear, .value = "\x1b[H\x1b[2J" },
    .{ .index = caps.strings.el, .value = "\x1b[K" },
    .{ .index = caps.strings.ed, .value = "\x1b[J" },
    .{ .index = caps.strings.cup, .value = ansi_cup },
    .{ .index = caps.strings.cud1, .value = "\n" },
    .{ .index = caps.strings.civis, .value = "\x1b[?25l\x1b[?1c" },
    .{ .index = caps.strings.cub1, .value = "\x08" },
    .{ .index = caps.strings.cnorm, .value = "\x1b[?25h\x1b[?0c" },
    .{ .index = caps.strings.cuf1, .value = "\x1b[C" },
    .{ .index = caps.strings.cuu1, .value = "\x1b[A" },
    .{ .index = caps.strings.kbs, .value = "\x08" },
    .{ .index = caps.strings.rmkx, .value = "\x1b[?1l\x1b>" },
    .{ .index = caps.strings.smkx, .value = "\x1b[?1h\x1b=" },
    .{ .index = caps.strings.ht, .value = "\t" },
};

const linux_strings = [_]StrCap{
    .{ .index = caps.strings.bel, .value = "\x07" },
    .{ .index = caps.strings.cr, .value = "\r" },
    .{ .index = caps.strings.clear, .value = "\x1b[H\x1b[J" },
    .{ .index = caps.strings.el, .value = "\x1b[K" },
    .{ .index = caps.strings.ed, .value = "\x1b[J" },
    .{ .index = caps.strings.cup, .value = ansi_cup },
    .{ .index = caps.strings.cud1, .value = "\n" },
    .{ .index = caps.strings.civis, .value = "\x1b[?25l\x1b[?1c" },
    .{ .index = caps.strings.cub1, .value = "\x08" },
    .{ .index = caps.strings.cnorm, .value = "\x1b[?25h\x1b[?0c" },
    .{ .index = caps.strings.cuf1, .value = "\x1b[C" },
    .{ .index = caps.strings.cuu1, .value = "\x1b[A" },
    .{ .index = caps.strings.smcup, .value = "\x1b[?1049h" },
    .{ .index = caps.strings.rmcup, .value = "\x1b[?1049l" },
    .{ .index = caps.strings.kbs, .value = "\x7f" },
    .{ .index = caps.strings.ht, .value = "\t" },
};

const ansi_strings = [_]StrCap{
    .{ .index = caps.strings.bel, .value = "\x07" },
    .{ .index = caps.strings.cr, .value = "\r" },
    .{ .index = caps.strings.clear, .value = "\x1b[H\x1b[J" },
    .{ .index = caps.strings.el, .value = "\x1b[K" },
    .{ .index = caps.strings.ed, .value = "\x1b[J" },
    .{ .index = caps.strings.cup, .value = ansi_cup },
    .{ .index = caps.strings.cud1, .value = "\n" },
    .{ .index = caps.strings.cub1, .value = "\x08" },
    .{ .index = caps.strings.cuf1, .value = "\x1b[C" },
    .{ .index = caps.strings.cuu1, .value = "\x1b[A" },
    .{ .index = caps.strings.kbs, .value = "\x08" },
    .{ .index = caps.strings.ht, .value = "\t" },
};

/// The builtin entries, in `FALLBACK` order.
pub const entries = [_]Entry{
    .{
        .names = "xterm|xterm terminal emulator (X Window System)",
        .booleans = &.{ .{ .index = caps.booleans.am }, .{ .index = caps.booleans.xenl } },
        .numbers = &.{
            .{ .index = caps.numbers.cols, .value = 80 },
            .{ .index = caps.numbers.lines, .value = 24 },
            .{ .index = caps.numbers.colors, .value = 8 },
            .{ .index = caps.numbers.pairs, .value = 64 },
        },
        .strings = &xterm_strings,
    },
    .{
        .names = "xterm-256color|xterm with 256 colors",
        .booleans = &.{ .{ .index = caps.booleans.am }, .{ .index = caps.booleans.xenl } },
        .numbers = &.{
            .{ .index = caps.numbers.cols, .value = 80 },
            .{ .index = caps.numbers.lines, .value = 24 },
            .{ .index = caps.numbers.colors, .value = 256 },
            .{ .index = caps.numbers.pairs, .value = 65536 },
        },
        .strings = &xterm_strings,
    },
    .{
        .names = "screen|VT 100/ANSI X3.64 virtual terminal",
        .booleans = &.{.{ .index = caps.booleans.am }},
        .numbers = &.{
            .{ .index = caps.numbers.cols, .value = 80 },
            .{ .index = caps.numbers.lines, .value = 24 },
            .{ .index = caps.numbers.colors, .value = 8 },
            .{ .index = caps.numbers.pairs, .value = 64 },
        },
        .strings = &screen_strings,
    },
    .{
        .names = "vt100|vt100-am|dec vt100 (w/advanced video)",
        .booleans = &.{.{ .index = caps.booleans.am }},
        .numbers = &.{
            .{ .index = caps.numbers.cols, .value = 80 },
            .{ .index = caps.numbers.lines, .value = 24 },
        },
        .strings = &vt100_strings,
    },
    .{
        .names = "linux|linux console",
        .booleans = &.{.{ .index = caps.booleans.am }},
        .numbers = &.{
            .{ .index = caps.numbers.cols, .value = 80 },
            .{ .index = caps.numbers.lines, .value = 24 },
            .{ .index = caps.numbers.colors, .value = 8 },
            .{ .index = caps.numbers.pairs, .value = 64 },
        },
        .strings = &linux_strings,
    },
    .{
        .names = "ansi|ansi/pc-term compatible with color",
        .booleans = &.{.{ .index = caps.booleans.am }},
        .numbers = &.{
            .{ .index = caps.numbers.cols, .value = 80 },
            .{ .index = caps.numbers.lines, .value = 24 },
            .{ .index = caps.numbers.colors, .value = 8 },
            .{ .index = caps.numbers.pairs, .value = 64 },
        },
        .strings = &ansi_strings,
    },
};

/// Port of `_nc_name_match(names, name, "|")`: exact match against one of
/// the '|' separated aliases.
pub fn matchesName(names: []const u8, name: []const u8) bool {
    var aliases = std.mem.splitScalar(u8, names, '|');
    while (aliases.next()) |alias| {
        if (std.mem.eql(u8, alias, name)) return true;
    }
    return false;
}

/// The first fallback entry whose name list contains `name`, as
/// `_nc_fallback2` selects it.
pub fn lookup(name: []const u8) ?Entry {
    for (entries) |entry| {
        if (matchesName(entry.names, name)) return entry;
    }
    return null;
}

test "FALLBACK list matches the builtin entry order" {
    for (FALLBACK, entries) |want, spec| {
        const bar = std.mem.indexOfScalar(u8, spec.names, '|') orelse spec.names.len;
        try std.testing.expectEqualStrings(want, spec.names[0..bar]);
    }
}

test "every fallback name and alias resolves" {
    for (FALLBACK) |name| {
        try std.testing.expect(lookup(name) != null);
    }
    try std.testing.expect(lookup("vt100-am") != null);
    try std.testing.expect(lookup("no-such-term") == null);
}

test "fallback entries carry usable addressing capabilities" {
    const xterm = lookup("xterm") orelse return error.TestExpectedFallback;
    try std.testing.expect(xterm.booleans.len != 0);
    try std.testing.expectEqual(@as(usize, 4), xterm.numbers.len);

    var found_cup = false;
    var found_clear = false;
    for (xterm.strings) |cap| {
        if (cap.index == caps.strings.cup) {
            try std.testing.expectEqualStrings(ansi_cup, cap.value);
            found_cup = true;
        }
        if (cap.index == caps.strings.clear) found_clear = cap.value.len != 0;
    }
    try std.testing.expect(found_cup);
    try std.testing.expect(found_clear);
}

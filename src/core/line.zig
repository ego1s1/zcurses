//! Line storage for ncurses windows: the `struct ldat` row shape.
//! Mirrors ncurses/curses.priv.h (struct ldat, _NOCHANGE, _NEWINDEX) and
//! include/curses.h.in (the _NOCHANGE and _NEWINDEX markers and
//! NCURSES_SIZE_T, configured as short).

const std = @import("std");
const cell = @import("cell.zig");

/// Configured NCURSES_SIZE_T (short in build-wide/include/curses.h).
pub const NCURSES_SIZE_T = i16;

/// Marks an unchanged line in `firstchar` and `lastchar` (C `_NOCHANGE`).
pub const NOCHANGE: NCURSES_SIZE_T = -1;

/// Marks a line created by insertion or scroll in `oldindex` (C `_NEWINDEX`).
pub const NEWINDEX: NCURSES_SIZE_T = -1;

/// One ncurses screen row. `text` owns `width` cells unless this row is a
/// subwindow alias (added in a later PR).
pub const Ldat = struct {
    text: []cell.NCURSES_CH_T,
    firstchar: NCURSES_SIZE_T,
    lastchar: NCURSES_SIZE_T,
    oldindex: NCURSES_SIZE_T,

    /// Allocate a blank row of `width` cells at line index `index`.
    /// A new ncurses row is marked fully changed: firstchar 0, lastchar width-1.
    pub fn initBlank(
        allocator: std.mem.Allocator,
        width: usize,
        index: NCURSES_SIZE_T,
    ) !Ldat {
        if (width == 0 or width > @as(usize, @intCast(std.math.maxInt(NCURSES_SIZE_T)))) {
            return error.InvalidDimensions;
        }
        const text = try allocator.alloc(cell.NCURSES_CH_T, width);
        const blank = blankCell();
        for (text) |*slot| slot.* = blank;
        return .{
            .text = text,
            .firstchar = 0,
            .lastchar = @intCast(width - 1),
            .oldindex = index,
        };
    }

    /// Free the cell buffer owned by this row.
    pub fn deinit(self: *Ldat, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        self.text = &.{};
    }
};

/// C `ldat` spelling for callers that mirror the upstream struct name.
pub const ldat = Ldat;

/// BLANK_TEXT with BLANK_ATTR as written by SetChar in curses.priv.h:
/// a space in the first wide slot, A_NORMAL, zero ext_color.
pub fn blankCell() cell.NCURSES_CH_T {
    return .{
        .attr = 0,
        .chars = [_]cell.wchar_t{ ' ', 0, 0, 0, 0 },
        .ext_color = 0,
    };
}

test "ldat shape and markers match curses" {
    try std.testing.expectEqual(@as(NCURSES_SIZE_T, -1), NOCHANGE);
    try std.testing.expectEqual(@as(NCURSES_SIZE_T, -1), NEWINDEX);

    const row = try Ldat.initBlank(std.testing.allocator, 4, 2);
    defer {
        var r = row;
        r.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(usize, 4), row.text.len);
    try std.testing.expectEqual(@as(NCURSES_SIZE_T, 0), row.firstchar);
    try std.testing.expectEqual(@as(NCURSES_SIZE_T, 3), row.lastchar);
    try std.testing.expectEqual(@as(NCURSES_SIZE_T, 2), row.oldindex);
    for (row.text) |c| {
        try std.testing.expectEqual(blankCell(), c);
        try std.testing.expectEqual(@as(cell.wchar_t, ' '), c.chars[0]);
        try std.testing.expectEqual(@as(cell.attr_t, 0), c.attr);
    }
}

test "ldat rejects zero width" {
    try std.testing.expectError(
        error.InvalidDimensions,
        Ldat.initBlank(std.testing.allocator, 0, 0),
    );
}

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

/// Who owns a row's cell buffer. An owned row was allocated by
/// `initBlank` and is freed by `deinit`; a borrowed row is a slice of a
/// parent window row (C subwindow aliasing) and must never be freed.
pub const Storage = enum { owned, borrowed };

/// One ncurses screen row. `text` owns `width` cells for an owned row and
/// aliases the parent row for a borrowed one.
pub const Ldat = struct {
    text: []cell.NCURSES_CH_T,
    firstchar: NCURSES_SIZE_T,
    lastchar: NCURSES_SIZE_T,
    oldindex: NCURSES_SIZE_T,
    storage: Storage,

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
            .storage = .owned,
        };
    }

    /// Alias `text` without owning it, as a subwindow row does. The owning
    /// window must outlive this row. Like a new ncurses row it starts fully
    /// changed: firstchar 0, lastchar len-1.
    pub fn initBorrowed(text: []cell.NCURSES_CH_T, index: NCURSES_SIZE_T) Ldat {
        return .{
            .text = text,
            .firstchar = 0,
            .lastchar = if (text.len == 0) NOCHANGE else @intCast(text.len - 1),
            .oldindex = index,
            .storage = .borrowed,
        };
    }

    /// Free the cell buffer if this row owns it. Borrowed rows leave the
    /// parent's storage untouched.
    pub fn deinit(self: *Ldat, allocator: std.mem.Allocator) void {
        switch (self.storage) {
            .owned => allocator.free(self.text),
            .borrowed => {},
        }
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

test "borrowed rows alias parent text and never free it" {
    const owner = try Ldat.initBlank(std.testing.allocator, 4, 0);
    defer {
        var o = owner;
        o.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(Storage.owned, owner.storage);

    var alias = Ldat.initBorrowed(owner.text[1..3], 2);
    try std.testing.expectEqual(Storage.borrowed, alias.storage);
    try std.testing.expectEqual(@as(usize, 2), alias.text.len);
    try std.testing.expectEqual(owner.text[1..3].ptr, alias.text.ptr);
    try std.testing.expectEqual(@as(NCURSES_SIZE_T, 0), alias.firstchar);
    try std.testing.expectEqual(@as(NCURSES_SIZE_T, 1), alias.lastchar);
    try std.testing.expectEqual(@as(NCURSES_SIZE_T, 2), alias.oldindex);

    alias.text[0] = blankCell();
    alias.text[0].chars[0] = 'Q';
    try std.testing.expectEqual(@as(cell.wchar_t, 'Q'), owner.text[1].chars[0]);

    // Deinit of a borrowed row leaves the parent allocation alive: the
    // testing allocator would report the parent as leaked or double freed
    // if the alias freed it.
    alias.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), alias.text.len);
    try std.testing.expectEqual(@as(usize, 4), owner.text.len);
    try std.testing.expectEqual(@as(cell.wchar_t, 'Q'), owner.text[1].chars[0]);
}

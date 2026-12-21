//! Owned WINDOW storage for ncurses.
//! Mirrors the opaque WINDOW layout from include/curses.h.in and curses.priv.h:
//! cursor, maximum indices (size minus one), origin, flags, a parent back
//! pointer slot for later subwindow aliasing, and allocator owned ldat rows.
//!
//! Cell representation: rows store `cell.NCURSES_CH_T` (cchar_t, 28 bytes).
//! The configured wide build sets NCURSES_CH_T to cchar_t, so storing cchar_t
//! keeps rows byte-for-byte compatible with C cell storage and supports wide
//! characters and extended color pairs without a later container change.

const std = @import("std");
const attr = @import("attr.zig");
const cell = @import("cell.zig");
const line = @import("line.zig");

/// Window flag bits from include/curses.h.in.
pub const SUBWIN: u16 = 0x01;
pub const ENDLINE: u16 = 0x02;
pub const FULLWIN: u16 = 0x04;
pub const SCROLLWIN: u16 = 0x08;
pub const ISPAD: u16 = 0x10;
pub const HASMOVED: u16 = 0x20;
pub const WRAPPED: u16 = 0x40;

pub const CellError = error{OutOfBounds};

/// Owned window. Rows are `height` Ldat entries; `maxy` and `maxx` hold the
/// largest valid indices, which are size minus one.
pub const Window = struct {
    cury: line.NCURSES_SIZE_T = 0,
    curx: line.NCURSES_SIZE_T = 0,
    maxy: line.NCURSES_SIZE_T,
    maxx: line.NCURSES_SIZE_T,
    begy: line.NCURSES_SIZE_T = 0,
    begx: line.NCURSES_SIZE_T = 0,
    flags: u16 = 0,
    /// Slot for the parent back pointer used by subwindow aliasing.
    parent: ?*Window = null,
    /// Intrusive list links owned by the SCREEN registry.
    next: ?*Window = null,
    prev: ?*Window = null,
    /// Owned ldat rows.
    line: []line.Ldat,

    /// Number of rows (maxy + 1).
    pub fn height(self: *const Window) usize {
        return @intCast(self.maxy + 1);
    }

    /// Number of columns (maxx + 1).
    pub fn width(self: *const Window) usize {
        return @intCast(self.maxx + 1);
    }

    fn inBounds(self: *const Window, y: usize, x: usize) bool {
        if (self.maxy < 0 or self.maxx < 0) return false;
        return y <= @as(usize, @intCast(self.maxy)) and
            x <= @as(usize, @intCast(self.maxx));
    }

    /// Read a cell at row `y`, column `x`.
    pub fn getCell(self: *const Window, y: usize, x: usize) CellError!cell.NCURSES_CH_T {
        if (!self.inBounds(y, x)) return error.OutOfBounds;
        return self.line[y].text[x];
    }

    /// Write a cell at row `y`, column `x`.
    pub fn setCell(self: *Window, y: usize, x: usize, value: cell.NCURSES_CH_T) CellError!void {
        if (!self.inBounds(y, x)) return error.OutOfBounds;
        self.line[y].text[x] = value;
    }
};

/// Compute the _ENDLINE, _FULLWIN and _SCROLLWIN flags for a window on a
/// screen of `screen_lines` by `screen_columns`, matching _nc_makenew.
pub fn computeFlags(
    height: usize,
    width: usize,
    begy: line.NCURSES_SIZE_T,
    begx: line.NCURSES_SIZE_T,
    screen_lines: usize,
    screen_columns: usize,
) u16 {
    var flags: u16 = 0;
    if (begy < 0 or begx < 0) return 0;
    const top: usize = @intCast(begy);
    const left: usize = @intCast(begx);
    if (left + width == screen_columns) {
        flags |= ENDLINE;
        if (left == 0 and top == 0 and height == screen_lines) {
            flags |= FULLWIN;
        }
        if (top + height == screen_lines) {
            flags |= SCROLLWIN;
        }
    }
    return flags;
}

fn dimensionLimit(value: usize) bool {
    if (value == 0) return false;
    return value <= @as(usize, @intCast(std.math.maxInt(line.NCURSES_SIZE_T)));
}

/// Allocate an owned window with blank rows.
pub fn create(
    allocator: std.mem.Allocator,
    height: usize,
    width: usize,
    begy: line.NCURSES_SIZE_T,
    begx: line.NCURSES_SIZE_T,
    flags: u16,
) !*Window {
    if (!dimensionLimit(height) or !dimensionLimit(width)) {
        return error.InvalidDimensions;
    }
    if (begy < 0 or begx < 0) return error.InvalidOrigin;

    const win = try allocator.create(Window);
    errdefer allocator.destroy(win);

    const rows = try allocator.alloc(line.Ldat, height);
    var initialized: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < initialized) : (i += 1) {
            rows[i].deinit(allocator);
        }
        allocator.free(rows);
    }

    for (rows, 0..) |*row, i| {
        row.* = try line.Ldat.initBlank(allocator, width, @intCast(i));
        initialized += 1;
    }

    win.* = .{
        .cury = 0,
        .curx = 0,
        .maxy = @intCast(height - 1),
        .maxx = @intCast(width - 1),
        .begy = begy,
        .begx = begx,
        .flags = flags,
        .parent = null,
        .next = null,
        .prev = null,
        .line = rows,
    };
    return win;
}

/// Free a window, its owned rows' cell buffers and its row array.
pub fn destroy(self: *Window, allocator: std.mem.Allocator) void {
    for (self.line) |*row| row.deinit(allocator);
    allocator.free(self.line);
    allocator.destroy(self);
}

test "80 by 24 blank init" {
    const win = try create(std.testing.allocator, 80, 24, 0, 0, 0);
    defer destroy(win, std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 80), win.line.len);
    try std.testing.expectEqual(@as(usize, 80), win.height());
    try std.testing.expectEqual(@as(usize, 24), win.width());
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 79), win.maxy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 23), win.maxx);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.cury);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.curx);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.begy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.begx);
    try std.testing.expectEqual(@as(?*Window, null), win.parent);

    for (win.line, 0..) |row, y| {
        try std.testing.expectEqual(@as(usize, 24), row.text.len);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), row.firstchar);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 23), row.lastchar);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, @intCast(y)), row.oldindex);
        for (row.text) |c| {
            try std.testing.expectEqual(line.blankCell(), c);
        }
    }
}

test "max indices are size minus one, not size" {
    const win = try create(std.testing.allocator, 24, 80, 1, 2, 0);
    defer destroy(win, std.testing.allocator);

    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 23), win.maxy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 79), win.maxx);
    try std.testing.expect(win.maxy != 24);
    try std.testing.expect(win.maxx != 80);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), win.begy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), win.begx);

    try std.testing.expectError(error.OutOfBounds, win.getCell(24, 0));
    try std.testing.expectError(error.OutOfBounds, win.getCell(0, 80));
    try std.testing.expectError(error.OutOfBounds, win.setCell(24, 0, line.blankCell()));
    try std.testing.expectError(error.OutOfBounds, win.setCell(0, 80, line.blankCell()));

    var glyph = line.blankCell();
    glyph.chars[0] = 'Z';
    glyph.attr = attr.A_BOLD;
    glyph.ext_color = 7;
    try win.setCell(23, 79, glyph);
    try std.testing.expectEqual(glyph, try win.getCell(23, 79));
    try std.testing.expectEqual(line.blankCell(), try win.getCell(0, 0));
}

test "create rejects invalid dimensions and computeFlags matches makenew" {
    try std.testing.expectError(
        error.InvalidDimensions,
        create(std.testing.allocator, 0, 10, 0, 0, 0),
    );
    try std.testing.expectError(
        error.InvalidDimensions,
        create(std.testing.allocator, 10, 0, 0, 0, 0),
    );
    try std.testing.expectError(
        error.InvalidDimensions,
        create(std.testing.allocator, 10, 32768, 0, 0, 0),
    );

    try std.testing.expectEqual(
        ENDLINE | FULLWIN | SCROLLWIN,
        computeFlags(24, 80, 0, 0, 24, 80),
    );
    try std.testing.expectEqual(@as(u16, 0), computeFlags(4, 4, 0, 0, 24, 80));
    try std.testing.expectEqual(
        ENDLINE | SCROLLWIN,
        computeFlags(4, 80, 20, 0, 24, 80),
    );
    try std.testing.expectEqual(ENDLINE, computeFlags(4, 10, 0, 70, 24, 80));
}

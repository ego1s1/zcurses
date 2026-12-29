//! Box drawing for ncurses windows.
//! Mirrors the wborder() routine in ncurses/base/lib_box.c.
//!
//! The terminal ACS map (acs_map, initialized from terminfo in lib_acs.c) is
//! not part of the core yet, so wborder takes the line-drawing table from the
//! caller. `ascii_acs` is the portable fallback used before a terminal exists.

const std = @import("std");
const attr = @import("attr.zig");
const cell = @import("cell.zig");
const line = @import("line.zig");
const window = @import("window.zig");

pub const chtype = cell.chtype;

/// The six line-drawing characters a border needs (C ACS_VLINE, ACS_HLINE,
/// ACS_ULCORNER, ACS_URCORNER, ACS_LLCORNER, ACS_LRCORNER).
pub const Acs = struct {
    vline: chtype,
    hline: chtype,
    ulcorner: chtype,
    urcorner: chtype,
    llcorner: chtype,
    lrcorner: chtype,
};

/// Portable ASCII stand-in for a terminal ACS map.
pub const ascii_acs: Acs = .{
    .vline = '|',
    .hline = '-',
    .ulcorner = '+',
    .urcorner = '+',
    .llcorner = '+',
    .lrcorner = '+',
};

/// C's default border characters: the ACS codes tagged A_ALTCHARSET, which
/// the emitter translates through the terminal's acsc table (smacs mode).
pub const default_acs: Acs = .{
    .vline = 'x' | attr.A_ALTCHARSET, // ACS_VLINE
    .hline = 'q' | attr.A_ALTCHARSET, // ACS_HLINE
    .ulcorner = 'l' | attr.A_ALTCHARSET, // ACS_ULCORNER
    .urcorner = 'k' | attr.A_ALTCHARSET, // ACS_URCORNER
    .llcorner = 'm' | attr.A_ALTCHARSET, // ACS_LLCORNER
    .lrcorner = 'j' | attr.A_ALTCHARSET, // ACS_LRCORNER
};

/// Border characters; zero means "use the Acs default" as in C wborder.
pub const Border = struct {
    left: chtype = 0,
    right: chtype = 0,
    top: chtype = 0,
    bottom: chtype = 0,
    top_left: chtype = 0,
    top_right: chtype = 0,
    bottom_left: chtype = 0,
    bottom_right: chtype = 0,
};

/// C SetChar2 for a wide cell: keep the character byte and the attribute bits.
fn cellFromCh(ch: chtype) cell.NCURSES_CH_T {
    return .{
        .attr = attr.AttrOf(ch),
        .chars = [_]cell.wchar_t{ attr.CharOf(ch), 0, 0, 0, 0 },
        .ext_color = 0,
    };
}

fn pick(given: chtype, fallback: chtype) chtype {
    return if (given == 0) fallback else given;
}

/// Draw a box around `win`, writing edges and corners into the window buffer
/// and marking every row fully changed (firstchar 0, lastchar maxx), as C
/// wborder does. Rows and columns of size one collapse as in C: later writes
/// win, and the corners are written last.
pub fn wborder(win: *window.Window, acs: Acs, border: Border) !void {
    const wls = cellFromCh(pick(border.left, acs.vline));
    const wrs = cellFromCh(pick(border.right, acs.vline));
    const wts = cellFromCh(pick(border.top, acs.hline));
    const wbs = cellFromCh(pick(border.bottom, acs.hline));
    const wtl = cellFromCh(pick(border.top_left, acs.ulcorner));
    const wtr = cellFromCh(pick(border.top_right, acs.urcorner));
    const wbl = cellFromCh(pick(border.bottom_left, acs.llcorner));
    const wbr = cellFromCh(pick(border.bottom_right, acs.lrcorner));

    if (win.maxy < 0 or win.maxx < 0) return error.OutOfBounds;
    const endy: usize = @intCast(win.maxy);
    const endx: usize = @intCast(win.maxx);

    for (0..endx + 1) |i| {
        try win.setCell(0, i, wts);
        try win.setCell(endy, i, wbs);
    }
    try win.touchLine(0, 1);
    try win.touchLine(endy, 1);

    for (0..endy + 1) |i| {
        try win.setCell(i, 0, wls);
        try win.setCell(i, endx, wrs);
        try win.touchLine(i, 1);
    }

    try win.setCell(0, 0, wtl);
    try win.setCell(0, endx, wtr);
    try win.setCell(endy, 0, wbl);
    try win.setCell(endy, endx, wbr);
}

fn charAt(win: *window.Window, y: usize, x: usize) !cell.wchar_t {
    return (try win.getCell(y, x)).chars[0];
}

test "wborder sets corners and edges with dirty ranges" {
    const win = try window.create(std.testing.allocator, 5, 7, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    win.untouch();

    try wborder(win, ascii_acs, .{});

    // Corners.
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), try charAt(win, 0, 0));
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), try charAt(win, 0, 6));
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), try charAt(win, 4, 0));
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), try charAt(win, 4, 6));

    // Edges.
    for (1..6) |x| {
        try std.testing.expectEqual(@as(cell.wchar_t, '-'), try charAt(win, 0, x));
        try std.testing.expectEqual(@as(cell.wchar_t, '-'), try charAt(win, 4, x));
    }
    for (1..4) |y| {
        try std.testing.expectEqual(@as(cell.wchar_t, '|'), try charAt(win, y, 0));
        try std.testing.expectEqual(@as(cell.wchar_t, '|'), try charAt(win, y, 6));
    }

    // Interior untouched.
    for (1..4) |y| {
        for (1..6) |x| {
            try std.testing.expectEqual(@as(cell.wchar_t, ' '), try charAt(win, y, x));
        }
    }

    // Every row is fully dirty: firstchar 0, lastchar maxx.
    try std.testing.expect(win.isTouched());
    for (win.line) |row| {
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), row.firstchar);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 6), row.lastchar);
    }
}

test "wborder honors explicit characters over the acs defaults" {
    const win = try window.create(std.testing.allocator, 3, 3, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try wborder(win, ascii_acs, .{
        .top = 'T',
        .left = 'L',
        .bottom_right = 'R',
    });

    try std.testing.expectEqual(@as(cell.wchar_t, '+'), try charAt(win, 0, 0));
    try std.testing.expectEqual(@as(cell.wchar_t, 'T'), try charAt(win, 0, 1));
    try std.testing.expectEqual(@as(cell.wchar_t, 'L'), try charAt(win, 1, 0));
    try std.testing.expectEqual(@as(cell.wchar_t, 'R'), try charAt(win, 2, 2));
}

test "wborder on a one column window keeps the last write" {
    const win = try window.create(std.testing.allocator, 2, 1, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);

    try wborder(win, ascii_acs, .{});
    // Vertical edges overwrite the horizontal ones, then corners overwrite.
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), try charAt(win, 0, 0));
    try std.testing.expectEqual(@as(cell.wchar_t, '+'), try charAt(win, 1, 0));
}

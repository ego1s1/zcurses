//! WINDOW storage for ncurses: owned windows and subwindow aliasing.
//! Mirrors the opaque WINDOW layout from include/curses.h.in and curses.priv.h:
//! cursor, maximum indices (size minus one), origin, flags, parent/offset
//! fields for subwindows, and ldat rows.
//!
//! A window's rows are either owned (allocated here) or borrowed from a
//! parent window at a row/column offset (C _SUBWIN with _pary, _parx and
//! _parent). `Ownership` records which, and every `line.Ldat` records whether
//! its cell buffer is owned or borrowed, so a borrowed row can never be freed.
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
pub const TouchError = error{OutOfBounds};

/// Where a subwindow sits inside its parent (C _pary, _parx, _parent).
pub const Subwindow = struct {
    parent: *Window,
    /// Row of the parent's first aliased row (C _pary).
    pary: line.NCURSES_SIZE_T,
    /// Column offset into every aliased parent row (C _parx).
    parx: line.NCURSES_SIZE_T,
};

/// Row ownership of a window. An owned window holds allocator-owned ldat
/// rows; a subwindow borrows parent row storage and only owns its row array.
pub const Ownership = union(enum) {
    owned,
    subwindow: Subwindow,
};

/// A WINDOW. Rows are `height` Ldat entries; `maxy` and `maxx` hold the
/// largest valid indices, which are size minus one.
pub const Window = struct {
    cury: line.NCURSES_SIZE_T = 0,
    curx: line.NCURSES_SIZE_T = 0,
    maxy: line.NCURSES_SIZE_T,
    maxx: line.NCURSES_SIZE_T,
    begy: line.NCURSES_SIZE_T = 0,
    begx: line.NCURSES_SIZE_T = 0,
    flags: u16 = 0,
    /// C win->_regtop: first line of the scrolling region set by wsetscrreg.
    regtop: line.NCURSES_SIZE_T = 0,
    /// C win->_regbottom: last line of the scrolling region, inclusive.
    regbottom: line.NCURSES_SIZE_T = 0,
    /// C win->_scroll: set by scrollok, gates wscrl.
    scroll_ok: bool = false,
    /// C win->_delay: 0 polls once, negative blocks, positive waits that
    /// many milliseconds. Set by nodelay and wtimeout.
    delay: i32 = -1,
    /// C win->_use_keypad: process function keys into KEY_ symbols. The input
    /// shim in src/cabi/input.zig keeps its flag in a process-global context
    /// today, so nothing mirrors it here yet; is_keypad reports this field.
    use_keypad: bool = false,
    /// C win->_notimeout: no timeout on function-key sequences.
    notimeout: bool = false,
    /// Tab stop width used by addch's tab expansion. C keeps one TABSIZE per
    /// SCREEN; the merged tree stores it per window and set_tabsize updates
    /// every window of the current screen.
    tabsize: usize = 8,
    /// C win->_bkgd and _bkgrnd: the background cell held by the window.
    /// The C struct keeps a chtype and a cchar_t; one wide cell holds both
    /// views and the narrow chtype is derived from it. The merged erase
    /// paths do not consult it yet.
    background: cell.NCURSES_CH_T = line.blankCell(),
    /// C win->_attrs: current attribute word applied to new cells by
    /// render_char (base/addch.zig). May carry color-pair bits from
    /// attron(COLOR_PAIR(n)).
    attrs: attr.attr_t = attr.A_NORMAL,
    /// C win->_color: current color pair applied to new cells when nonzero.
    pair: i32 = 0,
    /// C win->_idlok: allow insert/delete-line optimization.
    idlok: bool = false,
    /// C win->_idcok: allow insert/delete-character optimization (C default
    /// is TRUE).
    idcok: bool = true,
    /// C win->_immed: refresh after every change.
    immedok: bool = false,
    /// C win->_sync: propagate changes to ancestors after every change.
    syncok: bool = false,
    /// Owned or borrowed row ownership; never inferred from flags.
    ownership: Ownership,
    /// Intrusive list links owned by the SCREEN registry.
    next: ?*Window = null,
    prev: ?*Window = null,
    /// Ldat rows, owned or aliased per row `storage`.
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

    /// C wsyncup: mark the region this window covers in every ancestor
    /// changed, so a parent refresh repaints over aliased subwindow rows.
    pub fn syncUp(self: *Window) void {
        var child = self;
        while (child.subwindow()) |sub| {
            const parent = sub.parent;
            const top: usize = @intCast(sub.pary);
            const left: i64 = sub.parx;
            const right: i64 = left + child.maxx;
            const last_x: i64 = @min(right, parent.maxx);
            var row: usize = 0;
            while (row <= @as(usize, @intCast(child.maxy))) : (row += 1) {
                const parent_row = top + row;
                if (parent_row > @as(usize, @intCast(parent.maxy))) break;
                const target = &parent.line[parent_row];
                if (last_x < left) continue;
                if (target.firstchar == line.NOCHANGE or target.firstchar > left) {
                    target.firstchar = @intCast(left);
                }
                if (target.lastchar == line.NOCHANGE or target.lastchar < last_x) {
                    target.lastchar = @intCast(last_x);
                }
            }
            child = parent;
        }
    }

    /// The parent reference of a subwindow (C win->_parent), if any.
    pub fn parentWindow(self: *const Window) ?*Window {
        return switch (self.ownership) {
            .owned => null,
            .subwindow => |sub| sub.parent,
        };
    }

    /// The parent offset record of a subwindow, if any.
    pub fn subwindow(self: *const Window) ?Subwindow {
        return switch (self.ownership) {
            .owned => null,
            .subwindow => |sub| sub,
        };
    }

    /// Whether this window borrows its rows from a parent (C IS_SUBWIN).
    pub fn isSubwindow(self: *const Window) bool {
        return switch (self.ownership) {
            .owned => false,
            .subwindow => true,
        };
    }

    /// C scrollok(win, bf): allow or forbid scrolling in this window.
    pub fn scrollok(self: *Window, enable: bool) void {
        self.scroll_ok = enable;
    }

    /// C is_scrollok(win): whether scrolling is allowed.
    pub fn isScrollok(self: *const Window) bool {
        return self.scroll_ok;
    }

    /// C wtouchln(win, y, n, changed): mark `n` rows starting at `y` changed
    /// (firstchar 0, lastchar maxx) or unchanged (both _NOCHANGE). The count
    /// is clamped at the last row, like the C loop, but `y` past it is an
    /// error (C ERR).
    pub fn wtouchln(self: *Window, y: usize, n: usize, changed: bool) TouchError!void {
        if (self.maxy < 0) return error.OutOfBounds;
        const last: usize = @intCast(self.maxy);
        if (y > last) return error.OutOfBounds;
        var i = y;
        const stop = y +| n;
        while (i < stop and i <= last) : (i += 1) {
            self.line[i].firstchar = if (changed) 0 else line.NOCHANGE;
            self.line[i].lastchar = if (changed) self.maxx else line.NOCHANGE;
        }
    }

    /// C touchline(win, y, n): mark `n` rows changed from `y`.
    pub fn touchLine(self: *Window, y: usize, n: usize) TouchError!void {
        return self.wtouchln(y, n, true);
    }

    /// Mark `n` rows unchanged from `y`.
    pub fn untouchLine(self: *Window, y: usize, n: usize) TouchError!void {
        return self.wtouchln(y, n, false);
    }

    /// C touchwin(win): mark every row changed.
    pub fn touch(self: *Window) void {
        for (self.line) |*row| {
            row.firstchar = 0;
            row.lastchar = self.maxx;
        }
    }

    /// C untouchwin(win): mark every row unchanged.
    pub fn untouch(self: *Window) void {
        for (self.line) |*row| {
            row.firstchar = line.NOCHANGE;
            row.lastchar = line.NOCHANGE;
        }
    }

    /// C is_linetouched(win, y): false out of range, true when the row's
    /// firstchar is not _NOCHANGE.
    pub fn isLineTouched(self: *const Window, y: usize) bool {
        if (self.maxy < 0 or y > @as(usize, @intCast(self.maxy))) return false;
        return self.line[y].firstchar != line.NOCHANGE;
    }

    /// C is_wintouched(win): whether any row is touched.
    pub fn isTouched(self: *const Window) bool {
        for (0..self.height()) |y| {
            if (self.isLineTouched(y)) return true;
        }
        return false;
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
        .regtop = 0,
        .regbottom = @intCast(height - 1),
        .ownership = .owned,
        .next = null,
        .prev = null,
        .line = rows,
    };
    return win;
}

/// Allocate a subwindow (C derwin): its rows alias `parent`'s rows starting
/// at parent row `begy` and column `begx`. A zero count means the rest of the
/// parent, as in C. The child owns only its row array; each row is borrowed.
pub fn derwin(
    parent: *Window,
    allocator: std.mem.Allocator,
    num_lines: usize,
    num_columns: usize,
    begy: i32,
    begx: i32,
) !*Window {
    if (begy < 0 or begx < 0) return error.InvalidArgument;
    const top: usize = @intCast(begy);
    const left: usize = @intCast(begx);
    const parent_height = parent.height();
    const parent_width = parent.width();
    if (top > parent_height or left > parent_width) return error.InvalidArgument;

    const rows_count = if (num_lines == 0) parent_height - top else num_lines;
    const cols_count = if (num_columns == 0) parent_width - left else num_columns;
    if (rows_count == 0 or cols_count == 0) return error.InvalidArgument;
    if (rows_count > parent_height - top or cols_count > parent_width - left) {
        return error.InvalidArgument;
    }

    const abs_y = @as(i32, parent.begy) + begy;
    const abs_x = @as(i32, parent.begx) + begx;
    const size_max = std.math.maxInt(line.NCURSES_SIZE_T);
    if (abs_y < 0 or abs_x < 0 or abs_y > size_max or abs_x > size_max) {
        return error.InvalidOrigin;
    }

    var flags: u16 = SUBWIN;
    if (parent.flags & ISPAD != 0) flags |= ISPAD;

    const win = try allocator.create(Window);
    errdefer allocator.destroy(win);

    const rows = try allocator.alloc(line.Ldat, rows_count);
    errdefer allocator.free(rows);

    for (rows, 0..) |*row, i| {
        const parent_row = parent.line[top + i].text;
        row.* = line.Ldat.initBorrowed(parent_row[left..][0..cols_count], @intCast(i));
    }

    win.* = .{
        .cury = 0,
        .curx = 0,
        .maxy = @intCast(rows_count - 1),
        .maxx = @intCast(cols_count - 1),
        .begy = @intCast(abs_y),
        .begx = @intCast(abs_x),
        .flags = flags,
        // C _nc_makenew carries the parent's rendition into the child.
        .attrs = parent.attrs,
        .pair = parent.pair,
        .background = parent.background,
        .regtop = 0,
        .regbottom = @intCast(rows_count - 1),
        .ownership = .{ .subwindow = .{
            .parent = parent,
            .pary = @intCast(top),
            .parx = @intCast(left),
        } },
        .next = null,
        .prev = null,
        .line = rows,
    };
    return win;
}

/// Create a subwindow at absolute screen coordinates (C subwin), by
/// translating them into offsets from `parent`'s origin and calling derwin.
pub fn subwin(
    parent: *Window,
    allocator: std.mem.Allocator,
    num_lines: usize,
    num_columns: usize,
    begy: i32,
    begx: i32,
) !*Window {
    return derwin(
        parent,
        allocator,
        num_lines,
        num_columns,
        begy - @as(i32, parent.begy),
        begx - @as(i32, parent.begx),
    );
}

/// Free a window, its owned rows' cell buffers and its row array. Borrowed
/// rows are left untouched (C _nc_freewin only frees text for non-subwindows).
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
    try std.testing.expectEqual(@as(?*Window, null), win.parentWindow());
    try std.testing.expect(!win.isSubwindow());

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

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

test "subwin aliases parent rows and child writes are visible in the parent" {
    const parent = try create(std.testing.allocator, 6, 8, 2, 3, 0);
    defer destroy(parent, std.testing.allocator);

    const child = try derwin(parent, std.testing.allocator, 3, 4, 1, 2);
    defer destroy(child, std.testing.allocator);

    try std.testing.expect(child.isSubwindow());
    try std.testing.expectEqual(parent, child.parentWindow().?);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), child.subwindow().?.pary);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), child.subwindow().?.parx);
    // Absolute origin is the parent's origin plus the offset.
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), child.begy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), child.begx);
    try std.testing.expectEqual(SUBWIN, child.flags & SUBWIN);
    try std.testing.expectEqual(@as(usize, 3), child.height());
    try std.testing.expectEqual(@as(usize, 4), child.width());

    // Each child row is the matching parent row offset by parx.
    for (0..3) |i| {
        try std.testing.expectEqual(parent.line[1 + i].text[2..6].ptr, child.line[i].text.ptr);
        try std.testing.expectEqual(@as(usize, 4), child.line[i].text.len);
        try std.testing.expectEqual(line.Storage.borrowed, child.line[i].storage);
    }
    for (parent.line) |row| {
        try std.testing.expectEqual(line.Storage.owned, row.storage);
    }

    // A child write lands in the parent buffer and vice versa.
    try child.setCell(1, 3, charCell('X'));
    try std.testing.expectEqual(charCell('X'), try parent.getCell(2, 5));
    try parent.setCell(1, 2, charCell('P'));
    try std.testing.expectEqual(charCell('P'), try child.getCell(0, 0));

    // The child's own indices bound it.
    try std.testing.expectError(error.OutOfBounds, child.getCell(3, 0));
    try std.testing.expectError(error.OutOfBounds, child.getCell(0, 4));
    try std.testing.expectError(error.OutOfBounds, child.setCell(0, 4, line.blankCell()));
}

test "derwin rejects out of bounds requests and zero means remaining" {
    const parent = try create(std.testing.allocator, 4, 5, 5, 7, 0);
    defer destroy(parent, std.testing.allocator);

    try std.testing.expectError(
        error.InvalidArgument,
        derwin(parent, std.testing.allocator, 5, 2, 0, 0),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        derwin(parent, std.testing.allocator, 2, 6, 0, 0),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        derwin(parent, std.testing.allocator, 2, 2, 3, 3),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        derwin(parent, std.testing.allocator, 2, 2, -1, 0),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        derwin(parent, std.testing.allocator, 2, 2, 0, -1),
    );
    // No rows or columns left after the offset is rejected like C's
    // dimension_limit(0) check.
    try std.testing.expectError(
        error.InvalidArgument,
        derwin(parent, std.testing.allocator, 0, 2, 4, 0),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        derwin(parent, std.testing.allocator, 2, 0, 0, 5),
    );

    const full = try derwin(parent, std.testing.allocator, 0, 0, 1, 1);
    defer destroy(full, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), full.height());
    try std.testing.expectEqual(@as(usize, 4), full.width());

    // subwin takes absolute coordinates and translates them to offsets.
    const sub = try subwin(parent, std.testing.allocator, 2, 2, 6, 8);
    defer destroy(sub, std.testing.allocator);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), sub.subwindow().?.pary);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), sub.subwindow().?.parx);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 6), sub.begy);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 8), sub.begx);
    try std.testing.expectError(
        error.InvalidArgument,
        subwin(parent, std.testing.allocator, 2, 2, 4, 8),
    );
}

test "touch and untouch follow the firstchar lastchar model" {
    const win = try create(std.testing.allocator, 4, 6, 0, 0, 0);
    defer destroy(win, std.testing.allocator);

    // A new window is fully changed.
    try std.testing.expect(win.isTouched());
    for (win.line) |row| {
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), row.firstchar);
        try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), row.lastchar);
    }

    win.untouch();
    try std.testing.expect(!win.isTouched());
    for (win.line) |row| {
        try std.testing.expectEqual(line.NOCHANGE, row.firstchar);
        try std.testing.expectEqual(line.NOCHANGE, row.lastchar);
    }
    try std.testing.expect(!win.isLineTouched(0));

    try win.touchLine(1, 2);
    try std.testing.expect(win.isLineTouched(1));
    try std.testing.expect(win.isLineTouched(2));
    try std.testing.expect(!win.isLineTouched(0));
    try std.testing.expect(!win.isLineTouched(3));
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.line[2].firstchar);
    try std.testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), win.line[2].lastchar);

    // The count clamps at the last row.
    win.untouch();
    try win.touchLine(3, 10);
    try std.testing.expect(win.isLineTouched(3));
    try std.testing.expect(!win.isLineTouched(2));

    try std.testing.expectError(error.OutOfBounds, win.touchLine(4, 1));
    try std.testing.expectError(error.OutOfBounds, win.untouchLine(4, 1));

    try win.untouchLine(1, 1);
    try std.testing.expect(!win.isLineTouched(1));
    // Out of range queries are false, never errors (C is_linetouched).
    try std.testing.expect(!win.isLineTouched(4));
}

test "destroying a subwindow leaves the parent rows intact" {
    const parent = try create(std.testing.allocator, 3, 3, 0, 0, 0);
    defer destroy(parent, std.testing.allocator);
    try parent.setCell(0, 0, charCell('A'));
    try parent.setCell(2, 2, charCell('Z'));

    const child = try derwin(parent, std.testing.allocator, 2, 2, 0, 0);
    try child.setCell(1, 1, charCell('B'));
    try std.testing.expectEqual(charCell('B'), try parent.getCell(1, 1));

    // The testing allocator fails on a double free or a leak here.
    destroy(child, std.testing.allocator);

    try std.testing.expectEqual(charCell('A'), try parent.getCell(0, 0));
    try std.testing.expectEqual(charCell('B'), try parent.getCell(1, 1));
    try std.testing.expectEqual(charCell('Z'), try parent.getCell(2, 2));
    try std.testing.expectEqual(@as(usize, 3), parent.line[0].text.len);
}

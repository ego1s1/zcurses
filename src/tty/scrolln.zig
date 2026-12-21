//! Scroll-region execution (`_nc_scrolln`).
//!
//! Ports `_nc_scrolln` and its helpers `scroll_csr_forward`,
//! `scroll_csr_backward` and `scroll_idl` from ncurses 6.4
//! `ncurses/tty/tty_update.c` (lines 1825-2139). The preference order is the
//! C one: a direct CSR scroll, the same scroll after setting the scroll
//! region, insert/delete line when `idlok` allows it, and finally a virtual
//! scroll of curscr through the merged `base/scroll.zig`. A scroll region
//! that was set is always reset to the full screen.
//!
//! Output goes through the merged `putchar.Emitter`, so the caller injects
//! the writer, cursor state, motion capabilities and their costs. Scroll
//! capabilities arrive in `Caps`. After the terminal has been scrolled (or
//! virtually scrolled), curscr is scrolled through `base/scroll.zig` and the
//! region is touched so the update repaints it.
//!
//! Not ported: the magic-cookie guard (`USE_XMC_SUPPORT`) and the
//! back-color-erase fill of shifted-in lines; the merged WINDOW carries no
//! background yet. Clearing the newly shifted-in text is ported locally
//! because `ClrToEOS`/`ClrToEOL` live in `update.zig` and `transform.zig`,
//! which this slice does not edit.

const std = @import("std");
const scroll = @import("../base/scroll.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");
const tparm = @import("../tinfo/tparm.zig");
const cost = @import("cost.zig");
const putchar = @import("putchar.zig");

pub const Error = putchar.Error;

/// Largest capability expansion, matching `OPT_SIZE` in lib_mvcur.c.
const max_expansion = 512;

/// Scroll capabilities and terminal behaviors.
///
/// Field names are terminfo short names. The caller resolves them from a
/// `Termtype` during integration; tests inject literals.
pub const Caps = struct {
    /// scroll_forward (ind): scroll up one line.
    scroll_forward: ?[]const u8 = null,
    /// scroll_reverse (ri): scroll down one line.
    scroll_reverse: ?[]const u8 = null,
    /// parm_index (indn): scroll up n lines.
    parm_index: ?[]const u8 = null,
    /// parm_rindex (rin): scroll down n lines.
    parm_rindex: ?[]const u8 = null,
    /// insert_line (il1).
    insert_line: ?[]const u8 = null,
    /// delete_line (dl1).
    delete_line: ?[]const u8 = null,
    /// parm_insert_line (il).
    parm_insert_line: ?[]const u8 = null,
    /// parm_delete_line (dl).
    parm_delete_line: ?[]const u8 = null,
    /// change_scroll_region (csr).
    change_scroll_region: ?[]const u8 = null,
    /// save_cursor (sc).
    save_cursor: ?[]const u8 = null,
    /// restore_cursor (rc).
    restore_cursor: ?[]const u8 = null,
    /// clr_eos (ed).
    clr_eos: ?[]const u8 = null,
    /// clr_eol (el).
    clr_eol: ?[]const u8 = null,
    /// Normalized cost of clr_eol (C `_el_cost`).
    el_cost: u32 = cost.infinite,
    /// C `_nc_sp_idlok`: allow insert/delete line for scrolling.
    idlok: bool = false,
    /// C non_dest_scroll_region: the region does not push lines off-screen.
    non_dest_scroll_region: bool = false,
    /// C memory_above: lines scrolled off the top are remembered.
    memory_above: bool = false,
    /// C memory_below: lines scrolled off the bottom are remembered.
    memory_below: bool = false,
};

/// Which path performed the scroll.
pub const Outcome = enum {
    /// A hardware scroll without changing the scroll region.
    direct,
    /// A hardware scroll after setting the scroll region to [top, bot].
    region,
    /// The insert/delete line fallback.
    idl,
    /// No hardware path: curscr was scrolled virtually and touched.
    virtual,
};

/// C `_nc_scrolln`: scroll the region [top, bot] by n lines. Positive n
/// scrolls up (forward), negative n scrolls down (backward); `maxy` is the
/// last line of the screen.
pub fn scrolln(
    em: *putchar.Emitter,
    curscr: *window.Window,
    caps: Caps,
    n: i32,
    top: i32,
    bot: i32,
    maxy: i32,
) Error!Outcome {
    const blank = line.blankCell();
    var outcome: Outcome = .virtual;
    var result = false;
    var cursor_saved = false;

    if (n > 0) {
        result = try scrollCsrForward(em, caps, n, top, bot, 0, maxy, blank);
        if (result) outcome = .direct;

        if (!result and caps.change_scroll_region != null) {
            if (((n == 1 and caps.scroll_forward != null) or caps.parm_index != null) and
                (em.cursor.row == bot or em.cursor.row == bot - 1) and
                caps.save_cursor != null and caps.restore_cursor != null)
            {
                cursor_saved = true;
                try em.putCap(caps.save_cursor.?, 1);
            }
            try putParm(em, caps.change_scroll_region.?, &.{ top, bot }, 1);
            if (cursor_saved) {
                try em.putCap(caps.restore_cursor.?, 1);
            } else {
                em.cursor.invalidate();
            }

            result = try scrollCsrForward(em, caps, n, top, bot, top, bot, blank);

            try putParm(em, caps.change_scroll_region.?, &.{ 0, maxy }, 1);
            em.cursor.invalidate();
            if (result) outcome = .region;
        }

        if (!result and caps.idlok) {
            result = try scrollIdl(em, caps, n, top, bot - n + 1, blank);
            if (result) outcome = .idl;
        }

        // Clear the newly shifted-in text.
        if (result and (caps.non_dest_scroll_region or (caps.memory_below and bot == maxy))) {
            if (bot == maxy and caps.clr_eos != null) {
                try em.goTo(bot - n + 1, 0);
                try clearToEos(em, caps, curscr, blank);
            } else {
                var i: i32 = 0;
                while (i < n) : (i += 1) {
                    try em.goTo(bot - i, 0);
                    try clearToEol(em, caps, curscr, blank, false);
                }
            }
        }
    } else {
        const backward: i32 = 0 -% n;
        result = try scrollCsrBackward(em, caps, backward, top, bot, 0, maxy, blank);
        if (result) outcome = .direct;

        if (!result and caps.change_scroll_region != null) {
            if (top != 0 and
                (em.cursor.row == top or em.cursor.row == top - 1) and
                caps.save_cursor != null and caps.restore_cursor != null)
            {
                cursor_saved = true;
                try em.putCap(caps.save_cursor.?, 1);
            }
            try putParm(em, caps.change_scroll_region.?, &.{ top, bot }, 1);
            if (cursor_saved) {
                try em.putCap(caps.restore_cursor.?, 1);
            } else {
                em.cursor.invalidate();
            }

            result = try scrollCsrBackward(em, caps, backward, top, bot, top, bot, blank);

            try putParm(em, caps.change_scroll_region.?, &.{ 0, maxy }, 1);
            em.cursor.invalidate();
            if (result) outcome = .region;
        }

        if (!result and caps.idlok) {
            result = try scrollIdl(em, caps, backward, bot + n + 1, top, blank);
            if (result) outcome = .idl;
        }

        // Clear the newly shifted-in text.
        if (result and (caps.non_dest_scroll_region or (caps.memory_above and top == 0))) {
            var i: i32 = 0;
            while (i < backward) : (i += 1) {
                try em.goTo(i + top, 0);
                try clearToEol(em, caps, curscr, blank, false);
            }
        }
    }

    // Mirror the terminal scroll into curscr, or perform it virtually when no
    // hardware path worked. Either way the region is touched for the update.
    scroll.scrollWindow(curscr, n, top, bot, blank);
    return outcome;
}

/// C `scroll_csr_forward`: try to scroll up assuming the CSR (miny, maxy).
/// Returns false when no capability can express the scroll.
fn scrollCsrForward(
    em: *putchar.Emitter,
    caps: Caps,
    n: i32,
    top: i32,
    bot: i32,
    miny: i32,
    maxy: i32,
    blank: cell.NCURSES_CH_T,
) Error!bool {
    if (n == 1 and caps.scroll_forward != null and top == miny and bot == maxy) {
        try em.goTo(bot, 0);
        try em.updateAttrs(blank);
        try em.putCap(caps.scroll_forward.?, 1);
    } else if (n == 1 and caps.delete_line != null and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        try em.putCap(caps.delete_line.?, 1);
    } else if (caps.parm_index != null and top == miny and bot == maxy) {
        try em.goTo(bot, 0);
        try em.updateAttrs(blank);
        try putParm(em, caps.parm_index.?, &.{n}, n);
    } else if (caps.parm_delete_line != null and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        try putParm(em, caps.parm_delete_line.?, &.{n}, n);
    } else if (caps.scroll_forward != null and top == miny and bot == maxy) {
        try em.goTo(bot, 0);
        try em.updateAttrs(blank);
        var i: i32 = 0;
        while (i < n) : (i += 1) try em.putCap(caps.scroll_forward.?, 1);
    } else if (caps.delete_line != null and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        var i: i32 = 0;
        while (i < n) : (i += 1) try em.putCap(caps.delete_line.?, 1);
    } else {
        return false;
    }
    return true;
}

/// C `scroll_csr_backward`: try to scroll down assuming the CSR (miny, maxy).
/// `n` is the positive number of lines. Returns false when no capability can
/// express the scroll.
fn scrollCsrBackward(
    em: *putchar.Emitter,
    caps: Caps,
    n: i32,
    top: i32,
    bot: i32,
    miny: i32,
    maxy: i32,
    blank: cell.NCURSES_CH_T,
) Error!bool {
    if (n == 1 and caps.scroll_reverse != null and top == miny and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        try em.putCap(caps.scroll_reverse.?, 1);
    } else if (n == 1 and caps.insert_line != null and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        try em.putCap(caps.insert_line.?, 1);
    } else if (caps.parm_rindex != null and top == miny and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        try putParm(em, caps.parm_rindex.?, &.{n}, n);
    } else if (caps.parm_insert_line != null and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        try putParm(em, caps.parm_insert_line.?, &.{n}, n);
    } else if (caps.scroll_reverse != null and top == miny and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        var i: i32 = 0;
        while (i < n) : (i += 1) try em.putCap(caps.scroll_reverse.?, 1);
    } else if (caps.insert_line != null and bot == maxy) {
        try em.goTo(top, 0);
        try em.updateAttrs(blank);
        var i: i32 = 0;
        while (i < n) : (i += 1) try em.putCap(caps.insert_line.?, 1);
    } else {
        return false;
    }
    return true;
}

/// C `scroll_idl`: scroll by deleting lines at `del` and inserting them at
/// `ins`. `n` is positive. Returns false when the capabilities are missing.
fn scrollIdl(
    em: *putchar.Emitter,
    caps: Caps,
    n: i32,
    del: i32,
    ins: i32,
    blank: cell.NCURSES_CH_T,
) Error!bool {
    if (!((caps.parm_delete_line != null or caps.delete_line != null) and
        (caps.parm_insert_line != null or caps.insert_line != null))) return false;

    try em.goTo(del, 0);
    try em.updateAttrs(blank);
    if (n == 1 and caps.delete_line != null) {
        try em.putCap(caps.delete_line.?, 1);
    } else if (caps.parm_delete_line) |cap| {
        try putParm(em, cap, &.{n}, n);
    } else {
        var i: i32 = 0;
        while (i < n) : (i += 1) try em.putCap(caps.delete_line.?, 1);
    }

    try em.goTo(ins, 0);
    try em.updateAttrs(blank);
    if (n == 1 and caps.insert_line != null) {
        try em.putCap(caps.insert_line.?, 1);
    } else if (caps.parm_insert_line) |cap| {
        try putParm(em, cap, &.{n}, n);
    } else {
        var i: i32 = 0;
        while (i < n) : (i += 1) try em.putCap(caps.insert_line.?, 1);
    }
    return true;
}

/// Expand a parameterized capability and write it through tputs with
/// `affcnt` lines affected.
fn putParm(
    em: *putchar.Emitter,
    cap: []const u8,
    params: []const i32,
    affcnt: i32,
) Error!void {
    std.debug.assert(params.len <= tparm.max_params);

    var values: [tparm.max_params]tparm.Value = @splat(.{ .number = 0 });
    for (params, 0..) |param, i| values[i] = .{ .number = param };

    var buffer: [max_expansion]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try tparm.expand(&writer, cap, values[0..params.len]);
    try em.putCap(writer.buffered(), affcnt);
}

/// C `ClrToEOL`: blank from the cursor to the right margin on the terminal
/// and in curscr. `needclear` forces the clear even when curscr is blank.
fn clearToEol(
    em: *putchar.Emitter,
    caps: Caps,
    curscr: *window.Window,
    blank: cell.NCURSES_CH_T,
    needclear_in: bool,
) Error!void {
    var needclear = needclear_in;
    const row = em.cursor.row;
    const height: i32 = @intCast(curscr.height());
    const width: i32 = @intCast(curscr.width());
    if (row >= 0 and row < height) {
        var j: i32 = em.cursor.col;
        while (j < em.cols) : (j += 1) {
            if (j >= 0 and j < width) {
                const cp = &curscr.line[@intCast(row)].text[@intCast(j)];
                if (!putchar.charEqual(cp.*, blank)) {
                    cp.* = blank;
                    needclear = true;
                }
            }
        }
    }

    if (needclear) {
        try em.updateAttrs(blank);
        if (caps.clr_eol != null and caps.el_cost <= em.cols - em.cursor.col) {
            try em.putCap(caps.clr_eol.?, 1);
        } else {
            var count = em.cols - em.cursor.col;
            while (count > 0) : (count -= 1) try em.putChar(blank);
        }
    }
}

/// C `ClrToEOS`: clear from the cursor to the end of the screen on the
/// terminal and in curscr.
fn clearToEos(
    em: *putchar.Emitter,
    caps: Caps,
    curscr: *window.Window,
    blank: cell.NCURSES_CH_T,
) Error!void {
    const row = if (em.cursor.row >= 0) em.cursor.row else 0;
    const col = if (em.cursor.col >= 0) em.cursor.col else 0;

    try em.updateAttrs(blank);
    if (caps.clr_eos) |cap| try em.putCap(cap, em.rows - row);

    const height: i32 = @intCast(curscr.height());
    if (row >= height) return;
    const width: i32 = @intCast(curscr.width());
    var j = col;
    while (j < width) : (j += 1) {
        curscr.line[@intCast(row)].text[@intCast(j)] = blank;
    }
    var y: usize = @intCast(row + 1);
    while (y < curscr.height()) : (y += 1) {
        for (curscr.line[y].text) |*slot| slot.* = blank;
    }
}

const testing = std.testing;

fn testWindow(rows: usize, cols: usize) !*window.Window {
    return window.create(testing.allocator, rows, cols, 0, 0, 0);
}

/// Fill every cell of row y with the marker 'A' + y and mark the window
/// unchanged so a later scroll's touch state is visible.
fn fillMarkers(win: *window.Window) void {
    for (0..win.height()) |y| {
        var c = line.blankCell();
        c.chars[0] = @intCast('A' + y);
        for (0..win.width()) |x| win.setCell(y, x, c) catch unreachable;
    }
    win.untouch();
}

fn expectRow(win: *window.Window, y: usize, marker: ?u8) !void {
    for (0..win.width()) |x| {
        const actual = try win.getCell(y, x);
        if (marker) |m| {
            var expected = line.blankCell();
            expected.chars[0] = m;
            try testing.expectEqual(expected, actual);
        } else {
            try testing.expectEqual(line.blankCell(), actual);
        }
    }
}

fn testEmitter(writer: *std.Io.Writer, rows: i32, cols: i32) putchar.Emitter {
    return .{
        .writer = writer,
        .rows = rows,
        .cols = cols,
        .move_caps = .{ .cup = "\x1b[%i%p1%d;%p2%dH" },
        .move_costs = .{ .cup = 8 },
    };
}

test "CSR forward sets the region, scrolls and resets the region" {
    const win = try testWindow(4, 3);
    defer window.destroy(win, testing.allocator);
    fillMarkers(win);

    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 4, 3);

    const outcome = try scrolln(&em, win, .{
        .scroll_forward = "<IND>",
        .change_scroll_region = "\x1b[%i%p1%d;%p2%dr",
    }, 1, 1, 2, 3);

    try testing.expectEqual(Outcome.region, outcome);
    // Region 1..2, index at the bottom margin, region reset to 0..3.
    try testing.expectEqualStrings("\x1b[2;3r\x1b[3;1H<IND>\x1b[1;4r", writer.buffered());
    try expectRow(win, 0, 'A');
    try expectRow(win, 1, 'C');
    try expectRow(win, 2, null);
    try expectRow(win, 3, 'D');
    for (0..4) |y| try testing.expectEqual(y >= 1 and y <= 2, win.isLineTouched(y));
}

test "direct CSR forward needs no region change" {
    const win = try testWindow(4, 3);
    defer window.destroy(win, testing.allocator);
    fillMarkers(win);

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 4, 3);

    const outcome = try scrolln(&em, win, .{ .scroll_forward = "<IND>" }, 1, 0, 3, 3);

    try testing.expectEqual(Outcome.direct, outcome);
    try testing.expectEqualStrings("\x1b[4;1H<IND>", writer.buffered());
    try expectRow(win, 0, 'B');
    try expectRow(win, 3, null);
}

test "parameterized index is expanded with the line count" {
    const win = try testWindow(4, 3);
    defer window.destroy(win, testing.allocator);
    fillMarkers(win);

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 4, 3);

    const outcome = try scrolln(&em, win, .{ .parm_index = "\x1b[%p1%dS" }, 2, 0, 3, 3);

    try testing.expectEqual(Outcome.direct, outcome);
    try testing.expectEqualStrings("\x1b[4;1H\x1b[2S", writer.buffered());
}

test "direct CSR backward scrolls down" {
    const win = try testWindow(2, 3);
    defer window.destroy(win, testing.allocator);
    fillMarkers(win);

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 3);

    const outcome = try scrolln(&em, win, .{ .scroll_reverse = "<RI>" }, -1, 0, 1, 1);

    try testing.expectEqual(Outcome.direct, outcome);
    try testing.expectEqualStrings("\x1b[1;1H<RI>", writer.buffered());
    try expectRow(win, 0, null);
    try expectRow(win, 1, 'A');
}

test "a set scroll region is reset even when the retry fails" {
    const win = try testWindow(3, 3);
    defer window.destroy(win, testing.allocator);
    fillMarkers(win);

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 3, 3);

    const outcome = try scrolln(&em, win, .{
        .change_scroll_region = "\x1b[%i%p1%d;%p2%dr",
    }, 1, 1, 2, 2);

    try testing.expectEqual(Outcome.virtual, outcome);
    try testing.expectEqualStrings("\x1b[2;3r\x1b[1;3r", writer.buffered());
    try testing.expect(!em.cursor.isKnown());
    try expectRow(win, 1, 'C');
    try expectRow(win, 2, null);
}

test "no scroll caps falls back to a virtual scroll" {
    const win = try testWindow(2, 3);
    defer window.destroy(win, testing.allocator);
    fillMarkers(win);

    var buffer: [16]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 3);

    const up = try scrolln(&em, win, .{}, 1, 0, 1, 1);
    try testing.expectEqual(Outcome.virtual, up);
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);
    try expectRow(win, 0, 'B');
    try expectRow(win, 1, null);
    // The fallback touches the region so the update repaints it.
    try testing.expect(win.isLineTouched(0));
    try testing.expect(win.isLineTouched(1));

    const down = try scrolln(&em, win, .{}, -1, 0, 1, 1);
    try testing.expectEqual(Outcome.virtual, down);
    try expectRow(win, 0, null);
    try expectRow(win, 1, 'B');
}

test "idl fallback runs only when idlok is on" {
    const win = try testWindow(3, 3);
    defer window.destroy(win, testing.allocator);
    fillMarkers(win);

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 3, 3);

    const caps: Caps = .{ .delete_line = "<DL>", .insert_line = "<IL>" };
    const virtual = try scrolln(&em, win, caps, 1, 0, 1, 2);
    try testing.expectEqual(Outcome.virtual, virtual);
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);

    fillMarkers(win);
    var buffer2: [64]u8 = undefined;
    var writer2 = std.Io.Writer.fixed(&buffer2);
    var em2 = testEmitter(&writer2, 3, 3);

    const idl = try scrolln(&em2, win, .{
        .delete_line = "<DL>",
        .insert_line = "<IL>",
        .idlok = true,
    }, 1, 0, 1, 2);
    try testing.expectEqual(Outcome.idl, idl);
    try testing.expectEqualStrings("\x1b[1;1H<DL>\x1b[2;1H<IL>", writer2.buffered());
    try expectRow(win, 0, 'B');
    try expectRow(win, 1, null);
    try expectRow(win, 2, 'C');
}

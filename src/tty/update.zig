//! Screen update (`doupdate`).
//!
//! Ports the overwrite path of `TINFO_DOUPDATE`, `ClrUpdate`, `ClearScreen`,
//! `ClrBottom`, `ClrToEOL` and `ClrToEOS` from ncurses 6.4
//! `ncurses/tty/tty_update.c`. curscr and newscr come from the merged
//! `core/screen.zig`; per-line work is delegated to `transform.zig`, which
//! writes through `putchar.zig`.
//!
//! Scrolling optimization, hashing, magic cookies, input breakout, color and
//! wide-character refinements are later slices. The `_clear` flag is the
//! stand-in bit from `base/ops.zig`, and `leaveok` is injected because the
//! merged WINDOW does not carry the field yet.

const std = @import("std");
const ops = @import("../base/ops.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const tputs = @import("../tinfo/tputs.zig");
const cost = @import("cost.zig");
const mvcur = @import("mvcur.zig");
const putchar = @import("putchar.zig");
const transform = @import("transform.zig");
const vidattr = @import("vidattr.zig");

pub const Error = putchar.Error || error{NoScreen};

/// Terminal capabilities and options used by one update.
pub const Caps = struct {
    move_caps: mvcur.CapsView = .{},
    move_costs: mvcur.CostTable = .{},
    attr_caps: vidattr.VidCaps = .{},
    attr_options: vidattr.Options = .{},
    attr_hooks: vidattr.Hooks = .{},
    /// clear_screen.
    clear_screen: ?[]const u8 = null,
    /// clr_eos.
    clr_eos: ?[]const u8 = null,
    /// clr_eol.
    clr_eol: ?[]const u8 = null,
    /// clr_bol.
    clr_bol: ?[]const u8 = null,
    /// Normalized cost of clr_eol (C `_el_cost`).
    el_cost: u32 = cost.infinite,
    /// Normalized cost of clr_bol (C `_el1_cost`).
    el1_cost: u32 = cost.infinite,
    /// ceol_standout_glitch: clr_eol leaves standout turned on.
    ceol_standout_glitch: bool = false,
    /// auto_right_margin.
    auto_right_margin: bool = true,
    /// Options for capability strings written through tputs.
    tputs_options: tputs.Options = .{},
    /// enter_am_mode (smam) / exit_am_mode (rmam).
    enter_am_mode: ?[]const u8 = null,
    exit_am_mode: ?[]const u8 = null,
    /// Insert capabilities for the lower-right-corner fallback.
    corner_insert: putchar.CornerInsert = .{},
    /// acsc alternate-character-set pairs, when no full acs_map is given.
    acs_string: ?[]const u8 = null,

    fn transformCaps(self: Caps) transform.Caps {
        return .{
            .clr_eol = self.clr_eol,
            .clr_bol = self.clr_bol,
            .el_cost = self.el_cost,
            .el1_cost = self.el1_cost,
            .ceol_standout_glitch = self.ceol_standout_glitch,
        };
    }
};

pub const Options = struct {
    /// C newscr->_leaveok: leave the cursor where the update ended.
    leaveok: bool = false,
};

/// Physical terminal state that survives between updates.
pub const State = struct {
    cursor: mvcur.CursorState = .unknown(),
    attrs: vidattr.State = .{},
};

/// C `doupdate`: flush newscr's changes to the terminal and mirror them into
/// curscr.
pub fn doupdate(
    writer: *std.Io.Writer,
    sp: *screen.Screen,
    caps: Caps,
    options: Options,
    state: *State,
) Error!void {
    const curscr = sp.curscr orelse return error.NoScreen;
    const newscr = sp.newscr orelse return error.NoScreen;

    var em = putchar.Emitter{
        .writer = writer,
        .rows = @intCast(sp.lines),
        .cols = @intCast(sp.columns),
        .cursor = state.cursor,
        .move_caps = caps.move_caps,
        .move_costs = caps.move_costs,
        .attr_caps = caps.attr_caps,
        .attr_options = caps.attr_options,
        .attr_state = state.attrs,
        .attr_hooks = caps.attr_hooks,
        .cap_options = caps.tputs_options,
        .auto_right_margin = caps.auto_right_margin,
        .enter_am_mode = caps.enter_am_mode,
        .exit_am_mode = caps.exit_am_mode,
        .corner_insert = caps.corner_insert,
        .acs_string = caps.acs_string,
    };
    defer {
        state.cursor = em.cursor;
        state.attrs = em.attr_state;
    }

    if (ops.isCleared(curscr) or ops.isCleared(newscr)) {
        try clrUpdate(&em, caps, sp, curscr, newscr);
        curscr.flags &= ~ops.CLEAR;
        newscr.flags &= ~ops.CLEAR;
    } else {
        try updateLines(&em, caps, sp, curscr, newscr);
    }

    // Every line was handled above: reset the changed ranges on both screens.
    for (0..curscr.height()) |y| markNochange(curscr, y);
    for (0..newscr.height()) |y| markNochange(newscr, y);

    if (!options.leaveok) {
        curscr.curx = newscr.curx;
        curscr.cury = newscr.cury;
        try em.goTo(curscr.cury, curscr.curx);
    }
    // Keep the terminal in normal video between updates, like C's cleanup.
    try em.updateAttrs(line.blankCell());
}

fn updateLines(
    em: *putchar.Emitter,
    caps: Caps,
    sp: *screen.Screen,
    curscr: *window.Window,
    newscr: *window.Window,
) Error!void {
    var nonempty = @min(sp.lines, @as(usize, @intCast(newscr.maxy)) + 1);
    nonempty = try clrBottom(em, caps, sp, curscr, newscr, nonempty);

    var i: usize = 0;
    while (i < nonempty) : (i += 1) {
        if (newscr.line[i].firstchar != line.NOCHANGE or
            curscr.line[i].firstchar != line.NOCHANGE)
        {
            try transformRows(em, caps, curscr, newscr, i);
        }
    }
}

/// C `ClrUpdate`: repaint from scratch after a clear.
fn clrUpdate(
    em: *putchar.Emitter,
    caps: Caps,
    sp: *screen.Screen,
    curscr: *window.Window,
    newscr: *window.Window,
) Error!void {
    try clearScreen(em, caps, sp, curscr);

    var nonempty = @min(sp.lines, @as(usize, @intCast(newscr.maxy)) + 1);
    nonempty = try clrBottom(em, caps, sp, curscr, newscr, nonempty);

    var i: usize = 0;
    while (i < nonempty) : (i += 1) {
        try transformRows(em, caps, curscr, newscr, i);
    }
}

/// Transform one row and mirror the result into curscr.
fn transformRows(
    em: *putchar.Emitter,
    caps: Caps,
    curscr: *window.Window,
    newscr: *window.Window,
    i: usize,
) Error!void {
    try transform.transformLine(
        em,
        caps.transformCaps(),
        i,
        curscr.line[i].text,
        newscr.line[i].text,
    );
    // Emitted cells now equal newscr; mirror the row into curscr.
    @memcpy(curscr.line[i].text, newscr.line[i].text);
}

/// C `ClearScreen`: clear the terminal and curscr, homing the cursor.
fn clearScreen(
    em: *putchar.Emitter,
    caps: Caps,
    sp: *screen.Screen,
    curscr: *window.Window,
) Error!void {
    // C ClrBlank(stdscr): the background of a cleared screen. The merged
    // WINDOW has no background yet, so this is a plain blank.
    const blank = line.blankCell();
    const fast = caps.clear_screen != null or caps.clr_eos != null or caps.clr_eol != null;

    if (fast) {
        if (caps.clear_screen) |cap| {
            try em.updateAttrs(blank);
            try em.putCap(cap, 1);
            em.cursor = mvcur.CursorState.at(0, 0);
        } else if (caps.clr_eos) |cap| {
            em.cursor.invalidate();
            try em.goTo(0, 0);
            try em.updateAttrs(blank);
            try em.putCap(cap, @intCast(sp.lines));
        } else if (caps.clr_eol) |cap| {
            em.cursor.invalidate();
            try em.updateAttrs(blank);
            for (0..sp.lines) |i| {
                try em.goTo(@intCast(i), 0);
                try em.putCap(cap, 1);
            }
            try em.goTo(0, 0);
        }
    } else {
        try em.updateAttrs(blank);
        for (0..sp.lines) |i| {
            try em.goTo(@intCast(i), 0);
            for (0..sp.columns) |_| try em.putChar(blank);
        }
        try em.goTo(0, 0);
    }

    for (curscr.line) |*row| {
        for (row.text) |*slot| slot.* = blank;
    }
}

/// C `ClrBottom`: shrink the update when the bottom of the screen is blank in
/// both windows, clearing to end of screen when that is cheaper. Returns the
/// number of lines that still need transforming.
fn clrBottom(
    em: *putchar.Emitter,
    caps: Caps,
    sp: *screen.Screen,
    curscr: *window.Window,
    newscr: *window.Window,
    total: usize,
) Error!usize {
    var top = total;
    if (total == 0) return 0;
    const last = @min(sp.columns, @as(usize, @intCast(newscr.maxx)) + 1);
    if (last == 0) return total;

    const blank = newscr.line[total - 1].text[last - 1];
    if (caps.clr_eos != null and putchar.canClearWith(blank)) {
        var row = total;
        while (row > 0) {
            row -= 1;
            var ok = true;
            var col: usize = 0;
            while (ok and col < last) : (col += 1) {
                ok = putchar.charEqual(newscr.line[row].text[col], blank);
            }
            if (!ok) break;
            col = 0;
            while (ok and col < last) : (col += 1) {
                ok = putchar.charEqual(curscr.line[row].text[col], blank);
            }
            if (!ok) top = row;
        }
        if (top < total) {
            try em.goTo(@intCast(top), 0);
            try clearToEos(em, caps, sp, curscr, blank);
        }
    }
    return top;
}

/// C `ClrToEOS`: clear from the cursor to the end of the screen and blank the
/// matching curscr cells.
fn clearToEos(
    em: *putchar.Emitter,
    caps: Caps,
    sp: *screen.Screen,
    curscr: *window.Window,
    blank: cell.NCURSES_CH_T,
) Error!void {
    const row_i = if (em.cursor.row >= 0) em.cursor.row else 0;
    const col_i = if (em.cursor.col >= 0) em.cursor.col else 0;
    var row: usize = @intCast(row_i);
    if (row >= curscr.height()) return;

    try em.updateAttrs(blank);
    if (caps.clr_eos) |cap| {
        const affcnt: i32 = @as(i32, @intCast(sp.lines)) - row_i;
        try em.putCap(cap, affcnt);
    }

    var col: usize = @intCast(col_i);
    while (col < curscr.line[row].text.len) : (col += 1) {
        curscr.line[row].text[col] = blank;
    }
    row += 1;
    while (row < curscr.height()) : (row += 1) {
        for (curscr.line[row].text) |*slot| slot.* = blank;
    }
}

fn markNochange(win: *window.Window, y: usize) void {
    win.line[y].firstchar = line.NOCHANGE;
    win.line[y].lastchar = line.NOCHANGE;
}

const testing = std.testing;

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

fn testCaps() Caps {
    return .{
        .move_caps = .{ .cup = "\x1b[%i%p1%d;%p2%dH" },
        .move_costs = .{ .cup = 8 },
        .clear_screen = "<CLEAR>",
        .clr_eos = "<EOS>",
        .clr_eol = "<E>",
        .clr_bol = "<B>",
        .el_cost = 1,
        .el1_cost = 1,
    };
}

test "unchanged screens emit zero bytes" {
    const sp = try screen.newterm(testing.allocator, 2, 5);
    defer screen.delscreen(sp);
    const curscr = sp.curscr.?;
    const newscr = sp.newscr.?;
    try newscr.setCell(0, 0, charCell('A'));

    var state: State = .{};
    var first_buffer: [128]u8 = undefined;
    var first_writer = std.Io.Writer.fixed(&first_buffer);
    try doupdate(&first_writer, sp, testCaps(), .{}, &state);
    try testing.expect(first_writer.buffered().len > 0);

    // curscr mirrors newscr and the changed ranges are reset.
    try testing.expectEqual(@as(cell.wchar_t, 'A'), (try curscr.getCell(0, 0)).chars[0]);
    for (curscr.line) |row| try testing.expectEqual(line.NOCHANGE, row.firstchar);

    var second_buffer: [128]u8 = undefined;
    var second_writer = std.Io.Writer.fixed(&second_buffer);
    try doupdate(&second_writer, sp, testCaps(), .{}, &state);
    try testing.expectEqual(@as(usize, 0), second_writer.buffered().len);
}

test "one character edit emits only the changed span" {
    const sp = try screen.newterm(testing.allocator, 2, 5);
    defer screen.delscreen(sp);
    const curscr = sp.curscr.?;
    const newscr = sp.newscr.?;
    for ([_]u8{ 'X', 'Y', 'Z' }, 0..) |ch, x| {
        try curscr.setCell(0, x, charCell(ch));
        try newscr.setCell(0, x, charCell(ch));
    }
    curscr.untouch();
    newscr.untouch();
    try newscr.setCell(0, 1, charCell('Q'));
    newscr.line[0].firstchar = 1;
    newscr.line[0].lastchar = 1;
    newscr.cury = 0;
    newscr.curx = 2;

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var state: State = .{ .cursor = mvcur.CursorState.at(0, 1) };
    try doupdate(&writer, sp, testCaps(), .{}, &state);

    try testing.expectEqualStrings("Q", writer.buffered());
    try testing.expectEqual(@as(cell.wchar_t, 'Q'), (try curscr.getCell(0, 1)).chars[0]);
    try testing.expectEqual(line.NOCHANGE, curscr.line[0].firstchar);
    try testing.expectEqual(line.NOCHANGE, newscr.line[0].firstchar);
}

test "trailing blank span uses clr_eol when cheaper" {
    const sp = try screen.newterm(testing.allocator, 2, 5);
    defer screen.delscreen(sp);
    const curscr = sp.curscr.?;
    const newscr = sp.newscr.?;
    for ([_]u8{ 'A', 'B', 'C', 'D', 'E' }, 0..) |ch, x| {
        try curscr.setCell(0, x, charCell(ch));
    }
    for ([_]u8{ 'A', 'B' }, 0..) |ch, x| {
        try newscr.setCell(0, x, charCell(ch));
    }
    curscr.untouch();
    newscr.untouch();
    newscr.line[0].firstchar = 0;
    newscr.line[0].lastchar = 4;
    newscr.cury = 0;
    newscr.curx = 2;

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var state: State = .{ .cursor = mvcur.CursorState.at(0, 0) };
    try doupdate(&writer, sp, testCaps(), .{}, &state);

    try testing.expectEqualStrings("\x1b[1;3H<E>", writer.buffered());
}

test "the clear flag emits the clear capability then redraws" {
    const sp = try screen.newterm(testing.allocator, 2, 5);
    defer screen.delscreen(sp);
    const curscr = sp.curscr.?;
    const newscr = sp.newscr.?;
    try newscr.setCell(0, 0, charCell('A'));
    try newscr.setCell(0, 1, charCell('B'));
    newscr.flags |= ops.CLEAR;
    newscr.cury = 0;
    newscr.curx = 2;

    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var state: State = .{};
    try doupdate(&writer, sp, testCaps(), .{}, &state);

    try testing.expectEqualStrings("<CLEAR>AB", writer.buffered());
    try testing.expectEqual(@as(u16, 0), newscr.flags & ops.CLEAR);
    try testing.expectEqual(@as(u16, 0), curscr.flags & ops.CLEAR);
}

test "leaveok suppresses the final cursor placement" {
    const sp = try screen.newterm(testing.allocator, 2, 5);
    defer screen.delscreen(sp);
    try sp.newscr.?.setCell(0, 0, charCell('A'));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var state: State = .{ .cursor = mvcur.CursorState.at(0, 0) };
    try doupdate(&writer, sp, testCaps(), .{}, &state);
    try testing.expectEqualStrings("A\x1b[1;1H", writer.buffered());

    const sp2 = try screen.newterm(testing.allocator, 2, 5);
    defer screen.delscreen(sp2);
    try sp2.newscr.?.setCell(0, 0, charCell('A'));

    var buffer2: [64]u8 = undefined;
    var writer2 = std.Io.Writer.fixed(&buffer2);
    var state2: State = .{ .cursor = mvcur.CursorState.at(0, 0) };
    try doupdate(&writer2, sp2, testCaps(), .{ .leaveok = true }, &state2);
    try testing.expectEqualStrings("A", writer2.buffered());
    try testing.expectEqual(@as(i32, 0), state2.cursor.row);
    try testing.expectEqual(@as(i32, 1), state2.cursor.col);
}

test "doupdate mirrors newscr into curscr and resets changed ranges" {
    const sp = try screen.newterm(testing.allocator, 3, 6);
    defer screen.delscreen(sp);
    const curscr = sp.curscr.?;
    const newscr = sp.newscr.?;
    try newscr.setCell(0, 0, charCell('h'));
    try newscr.setCell(0, 1, charCell('i'));
    try newscr.setCell(2, 4, charCell('!'));
    newscr.cury = 2;
    newscr.curx = 5;

    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var state: State = .{};
    try doupdate(&writer, sp, testCaps(), .{}, &state);
    try testing.expect(writer.buffered().len > 0);

    for (0..curscr.height()) |y| {
        for ([_]*window.Window{ curscr, newscr }) |win| {
            try testing.expectEqual(line.NOCHANGE, win.line[y].firstchar);
            try testing.expectEqual(line.NOCHANGE, win.line[y].lastchar);
        }
        for (curscr.line[y].text, newscr.line[y].text) |c, n| {
            try testing.expect(putchar.charEqual(c, n));
        }
    }
}

test "blank bottom lines are cleared with clr_eos instead of overwritten" {
    const sp = try screen.newterm(testing.allocator, 2, 5);
    defer screen.delscreen(sp);
    const curscr = sp.curscr.?;
    const newscr = sp.newscr.?;
    for ([_]u8{ 'o', 'l', 'd' }, 0..) |ch, x| {
        try curscr.setCell(1, x, charCell(ch));
    }
    curscr.untouch();
    newscr.untouch();
    newscr.cury = 1;
    newscr.curx = 0;

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var state: State = .{ .cursor = mvcur.CursorState.at(0, 0) };
    try doupdate(&writer, sp, testCaps(), .{}, &state);

    // Move to top=1 and clear to end of screen; the cursor is already there.
    try testing.expectEqualStrings("\x1b[2;1H<EOS>", writer.buffered());
    try testing.expectEqual(line.NOCHANGE, curscr.line[1].firstchar);
    try testing.expectEqual(@as(cell.wchar_t, ' '), (try curscr.getCell(1, 0)).chars[0]);
}

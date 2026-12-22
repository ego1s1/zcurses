//! C ABI shims for the remaining line, scroll, subwindow and utility exports:
//! deleteln, wdeleteln, insertln, winsertln, scrl, mvderwin, redrawwin,
//! wunctrl, mcprint, set_tabsize and use_window.
//!
//! Every export carries the full C signature from include/curses.h and
//! delegates to the merged core: line insertion and deletion go through
//! src/base/scroll.zig (scrollWindow), redrawwin reuses the exported wredrawln
//! in src/cabi/windows.zig, and set_tabsize stores the width on the WINDOW
//! that src/base/addch.zig reads when it expands a tab.
//!
//! wdeleteln/winsertln are C winsdelln: scroll by -n from the cursor row to
//! the window's last row, filling with the window background. deleteln and
//! insertln are the stdscr forms. scrl is C wscrl(stdscr, n): it needs
//! scrollok and scrolls between the WINDOW's wsetscrreg region, which
//! src/cabi/termstate.zig stores in regtop/regbottom.
//!
//! mvderwin re-aliases a derived window's rows to a new offset inside its
//! parent, after wsyncup propagates its changes. The merged WINDOW also keeps
//! absolute begy/begx, which are updated to the new parent-relative origin
//! (C mvderwin only rewrites _pary/_parx and the row pointers).
//!
//! wunctrl returns the wide printable form of a cell: the merged
//! src/base/addch.zig unctrl table for a single-byte character when a screen
//! is current, else the cell's own wide string, matching C's Charable test.
//! The returned pointer is a shared static buffer in the first case.
//!
//! mcprint writes the printer bytes to the screen's output descriptor:
//! mc5p expanded with the length when the entry has it, otherwise mc5 before
//! and mc4 after the data. Like C it returns the number of bytes written and
//! ERR when the capabilities or the descriptor are missing; errno is not set
//! because the merged shim has no errno bridge here.
//!
//! set_tabsize stores the width on every window of the current screen. C
//! keeps one TABSIZE per SCREEN, so windows created after the call still
//! start at 8, and the wide-insert and ops tab paths in src/cabi/wideins.zig
//! and src/base/ops.zig keep using the fixed default.
//!
//! use_window calls the C callback with the window and its argument, then
//! restores the current screen pointer the callback may have changed (the
//! merged tree has no global curses lock to hold). ripoffline stays a stub in
//! the generated shim: the merged tree has no ripped-off line support.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const addch = @import("../base/addch.zig");
const ops = @import("../base/ops.zig");
const scroll = @import("../base/scroll.zig");
const attr = @import("../core/attr.zig");
const cchar = @import("../core/cchar.zig");
const cell = @import("../core/cell.zig");
const lifecycle = @import("../core/lifecycle.zig");
const line = @import("../core/line.zig");
const screen_mod = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const parse = @import("../tinfo/parse.zig");
const termtype = @import("../tinfo/termtype.zig");
const tparm = @import("../tinfo/tparm.zig");

const WINDOW = cabi.WINDOW;
const Screen = screen_mod.Screen;
const Window = window.Window;
const Termtype = termtype.Termtype;
const cchar_t = cell.cchar_t;
const ERR = cabi.ERR;
const OK = cabi.OK;

// Sibling shim exports called the way C code would, so the state they own
// stays in one place: wsyncup marks the parent rows touched by a subwindow
// (src/cabi/misc.zig) and wredrawln touches and blanks the matching curscr
// rows (src/cabi/windows.zig).
extern fn wsyncup(handle: ?*WINDOW) void;
extern fn wredrawln(handle: ?*WINDOW, beg: c_int, num: c_int) c_int;

fn windowHandle(win: *Window) *WINDOW {
    return @ptrCast(win);
}

fn windowFrom(handle: ?*WINDOW) ?*Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

/// The current screen's stdscr, or null before initscr.
fn stdscrWindow() ?*Window {
    const sp = lifecycle.currentScreen() orelse return null;
    return sp.stdscr;
}

// ---------------------------------------------------------------------------
// Line insertion and deletion
// ---------------------------------------------------------------------------

/// C winsdelln's body: n > 0 inserts n lines at the cursor, n < 0 deletes
/// them. It is a scroll by -n from the cursor row to the last row and needs
/// no scrollok, filling vacated rows with the window background.
fn insdelLines(win: *Window, n: c_int) void {
    if (n == 0) return;
    // C negates n in int (undefined at INT_MIN); wrapping matches the
    // two's complement result used by src/base/scroll.zig.
    scroll.scrollWindow(win, -%n, win.cury, win.maxy, win.background);
}

export fn wdeleteln(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    insdelLines(win, -1);
    return OK;
}

export fn deleteln() callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return wdeleteln(windowHandle(win));
}

export fn winsertln(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    insdelLines(win, 1);
    return OK;
}

export fn insertln() callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    return winsertln(windowHandle(win));
}

// ---------------------------------------------------------------------------
// Scrolling
// ---------------------------------------------------------------------------

/// C wscrl(stdscr, n): scroll between the window's scroll region when
/// scrollok is set. A zero count still reports OK.
export fn scrl(n: c_int) callconv(.c) c_int {
    const win = stdscrWindow() orelse return ERR;
    if (!win.isScrollok()) return ERR;
    if (n != 0) {
        scroll.scrollWindow(win, n, win.regtop, win.regbottom, win.background);
    }
    return OK;
}

// ---------------------------------------------------------------------------
// Moving a derived window
// ---------------------------------------------------------------------------

/// C mvderwin: move a subwindow to (y, x) relative to its parent. Like C the
/// new position must keep the window inside the parent, and pending changes
/// are synced up first. The rows are re-aliased at the new offset.
export fn mvderwin(handle: ?*WINDOW, y: c_int, x: c_int) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    const sub = win.subwindow() orelse return ERR;
    const parent = sub.parent;
    if (x < 0 or y < 0) return ERR;

    // C: x + getmaxx(win) <= getmaxx(orig), the same test in column counts.
    const right: i64 = @as(i64, x) + @as(i64, win.maxx) + 1;
    const bottom: i64 = @as(i64, y) + @as(i64, win.maxy) + 1;
    if (right > @as(i64, parent.maxx) + 1 or bottom > @as(i64, parent.maxy) + 1) return ERR;

    const abs_y: i64 = @as(i64, parent.begy) + y;
    const abs_x: i64 = @as(i64, parent.begx) + x;
    const limit = std.math.maxInt(@TypeOf(win.begy));
    if (abs_y < 0 or abs_x < 0 or abs_y > limit or abs_x > limit) return ERR;

    wsyncup(handle);

    const top: usize = @intCast(y);
    const left: usize = @intCast(x);
    const width = win.width();
    for (0..win.height()) |i| {
        win.line[i].text = parent.line[top + i].text[left..][0..width];
    }
    win.ownership = .{ .subwindow = .{
        .parent = parent,
        .pary = @intCast(y),
        .parx = @intCast(x),
    } };
    win.begy = @intCast(abs_y);
    win.begx = @intCast(abs_x);
    return OK;
}

// ---------------------------------------------------------------------------
// Redraw
// ---------------------------------------------------------------------------

/// C redrawwin: the header's wredrawln(win, 0, maxy + 1) with the merged
/// touch model, so the next refresh repaints every row.
export fn redrawwin(handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(handle) orelse return ERR;
    return wredrawln(handle, 0, @as(c_int, win.maxy) + 1);
}

// ---------------------------------------------------------------------------
// Wide unctrl
// ---------------------------------------------------------------------------

/// C Charable for the configured wide build: a cell that stands for one
/// charable byte (legacy coding, an alternate charset, or a non-extension
/// cell) whose wide string has no second character.
fn charable(ch: cchar_t) bool {
    const sp = lifecycle.currentScreen() orelse return false;
    if (!(sp.legacy_coding != 0 or
        (ch.attr & attr.A_ALTCHARSET) != 0 or
        !cchar.isWidecExt(ch))) return false;
    if (ch.chars[1] != 0) return false;
    const wc = ch.chars[0];
    // _nc_is_charable: wctob round trip, i.e. a single byte in the C locale.
    return wc >= 0 and wc <= 0xFF;
}

/// C wunctrl's static return buffer (CCHARW_MAX + 1 wide characters).
var unctrl_buffer: [cchar.CCHARW_MAX + 1]cell.wchar_t = @splat(0);

/// C wunctrl: the printable representation of a cell. A charable cell becomes
/// the merged unctrl text in a shared buffer; anything else returns the
/// cell's own wide string. A null cell is null.
export fn wunctrl(wc: ?*cchar_t) callconv(.c) ?[*]cell.wchar_t {
    const ch = wc orelse return null;
    if (!charable(ch.*)) return ch.chars[0..].ptr;
    const expanded = addch.unctrl(@intCast(ch.chars[0]));
    const text = expanded.slice();
    for (text, 0..) |byte, i| unctrl_buffer[i] = byte;
    unctrl_buffer[text.len] = 0;
    return &unctrl_buffer;
}

// ---------------------------------------------------------------------------
// Printer output
// ---------------------------------------------------------------------------

/// Standard string capability by name, resolved through the generated table.
fn stringCap(term: *const Termtype, comptime name: []const u8) ?[]const u8 {
    const cap = comptime parse.lookupCap(name) orelse return null;
    if (cap.kind != .string) return null;
    return term.stringBytes(cap.index);
}

/// Write one slice to `fd`, looping over partial writes. Returns the count
/// written, or null on an error or a write that makes no progress.
fn writeSlice(fd: std.posix.fd_t, bytes: []const u8) ?usize {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = std.c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (n <= 0) return null;
        done += @intCast(n);
    }
    return done;
}

/// C mcprint: ship binary data to the printer. mc5p, when present, is
/// expanded with the length as its first parameter and wraps the data alone;
/// otherwise both mc5 and mc4 are required around it. The return value is the
/// byte count written, as in C, or ERR.
export fn mcprint(data: ?[*]u8, len: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const term = if (sp.termtype) |*value| value else return ERR;
    const bytes = data orelse return ERR;
    if (len <= 0) return ERR;
    const payload = bytes[0..@intCast(len)];

    const printer_non = stringCap(term, "mc5p");
    const printer_on = stringCap(term, "mc5");
    const printer_off = stringCap(term, "mc4");

    var expanded: [128]u8 = undefined;
    var switch_on: []const u8 = undefined;
    var switch_off: []const u8 = &.{};
    if (printer_non) |format| {
        var writer = std.Io.Writer.fixed(&expanded);
        tparm.expand(&writer, format, &.{.{ .number = len }}) catch return ERR;
        switch_on = writer.buffered();
    } else if (printer_on != null and printer_off != null) {
        switch_on = printer_on.?;
        switch_off = printer_off.?;
    } else return ERR;

    var total: usize = 0;
    total += writeSlice(sp.output_fd, switch_on) orelse return ERR;
    total += writeSlice(sp.output_fd, payload) orelse return ERR;
    total += writeSlice(sp.output_fd, switch_off) orelse return ERR;
    // C casts the write result to int; truncation keeps the same low bits.
    return @bitCast(@as(u32, @truncate(total)));
}

// ---------------------------------------------------------------------------
// Tab size
// ---------------------------------------------------------------------------

/// C set_tabsize: a positive width is stored on every window of the current
/// screen so addch's tab expansion sees it. Zero or negative is ERR, as is a
/// call with no current screen (the reentrant build's answer).
export fn set_tabsize(value: c_int) callconv(.c) c_int {
    if (value <= 0) return ERR;
    const sp = lifecycle.currentScreen() orelse return ERR;
    const width: usize = @intCast(value);
    var it = sp.windows;
    while (it) |win| : (it = win.next) win.tabsize = width;
    return OK;
}

// ---------------------------------------------------------------------------
// Window callback
// ---------------------------------------------------------------------------

/// C use_window: run `func` with the window and its argument. The merged tree
/// has no global curses lock, so the current screen pointer is saved and
/// restored around the callback instead.
export fn use_window(
    handle: ?*WINDOW,
    func: ?*const fn (?*WINDOW, ?*anyopaque) callconv(.c) c_int,
    data: ?*anyopaque,
) callconv(.c) c_int {
    const callback = func orelse return ERR;
    const previous = lifecycle.currentScreen();
    const result = callback(handle, data);
    lifecycle.setCurrentScreen(previous);
    return result;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testScreen() !*Screen {
    const sp = try screen_mod.newterm(testing.allocator, 4, 6);
    sp.termtype = .{ .names = "misc2|misc second test" };
    lifecycle.setCurrentScreen(sp);
    return sp;
}

fn releaseTestScreen(sp: *Screen) void {
    lifecycle.setCurrentScreen(null);
    screen_mod.delscreen(sp);
}

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

test "wdeleteln and winsertln shift rows at the cursor" {
    const win = try window.create(testing.allocator, 4, 3, 0, 0, 0);
    defer window.destroy(win, testing.allocator);
    const handle: *WINDOW = @ptrCast(win);
    for (0..4) |y| try win.setCell(y, 0, charCell(@intCast('A' + y)));
    win.cury = 1;
    win.untouch();

    try testing.expectEqual(@as(c_int, OK), wdeleteln(handle));
    try testing.expectEqual(@as(cell.wchar_t, 'A'), (try win.getCell(0, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'C'), (try win.getCell(1, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'D'), (try win.getCell(2, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, ' '), (try win.getCell(3, 0)).chars[0]);

    try testing.expectEqual(@as(c_int, OK), winsertln(handle));
    try testing.expectEqual(@as(cell.wchar_t, 'A'), (try win.getCell(0, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, ' '), (try win.getCell(1, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'C'), (try win.getCell(2, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'D'), (try win.getCell(3, 0)).chars[0]);

    try testing.expectEqual(@as(c_int, ERR), wdeleteln(null));
    try testing.expectEqual(@as(c_int, ERR), winsertln(null));
}

test "deleteln and insertln act on stdscr" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);
    const win = sp.stdscr.?;
    for (0..4) |y| try win.setCell(y, 0, charCell(@intCast('A' + y)));
    try ops.wmove(win, 1, 0);

    try testing.expectEqual(@as(c_int, OK), deleteln());
    try testing.expectEqual(@as(cell.wchar_t, 'C'), (try win.getCell(1, 0)).chars[0]);
    try testing.expectEqual(@as(c_int, OK), insertln());
    try testing.expectEqual(@as(cell.wchar_t, ' '), (try win.getCell(1, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'C'), (try win.getCell(2, 0)).chars[0]);
}

test "scrl scrolls inside the scroll region and needs scrollok" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);
    const win = sp.stdscr.?;
    for (0..4) |y| try win.setCell(y, 0, charCell(@intCast('A' + y)));

    // Scroll disabled: ERR and nothing moves.
    try testing.expectEqual(@as(c_int, ERR), scrl(1));
    try testing.expectEqual(@as(cell.wchar_t, 'A'), (try win.getCell(0, 0)).chars[0]);

    win.scrollok(true);
    win.regtop = 1;
    win.regbottom = 2;

    try testing.expectEqual(@as(c_int, OK), scrl(1));
    try testing.expectEqual(@as(cell.wchar_t, 'A'), (try win.getCell(0, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'C'), (try win.getCell(1, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, ' '), (try win.getCell(2, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'D'), (try win.getCell(3, 0)).chars[0]);

    // n == 0 is a no-op that still reports OK.
    try testing.expectEqual(@as(c_int, OK), scrl(0));
}

test "mvderwin re-aliases a subwindow inside its parent" {
    const parent = try window.create(testing.allocator, 6, 8, 2, 3, 0);
    defer window.destroy(parent, testing.allocator);
    const child = try window.derwin(parent, testing.allocator, 2, 3, 1, 2);
    defer window.destroy(child, testing.allocator);
    const handle: *WINDOW = @ptrCast(child);

    try parent.setCell(3, 4, charCell('P'));
    try testing.expectEqual(@as(c_int, OK), mvderwin(handle, 3, 4));

    const sub = child.subwindow().?;
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), sub.pary);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), sub.parx);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), child.begy);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 7), child.begx);
    try testing.expectEqual(parent.line[3].text[4..].ptr, child.line[0].text.ptr);

    // Writing through the child lands at the new parent offset.
    try child.setCell(0, 0, charCell('X'));
    try testing.expectEqual(charCell('X'), try parent.getCell(3, 4));

    // The same C rejections: negative, past the edge, not a subwindow, null.
    try testing.expectEqual(@as(c_int, ERR), mvderwin(handle, -1, 0));
    try testing.expectEqual(@as(c_int, ERR), mvderwin(handle, 5, 0));
    try testing.expectEqual(@as(c_int, ERR), mvderwin(@ptrCast(parent), 0, 0));
    try testing.expectEqual(@as(c_int, ERR), mvderwin(null, 0, 0));
}

test "redrawwin touches every row" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);
    const win = sp.stdscr.?;
    win.untouch();

    try testing.expectEqual(@as(c_int, OK), redrawwin(@ptrCast(win)));
    for (0..win.height()) |y| try testing.expect(win.isLineTouched(y));
    try testing.expectEqual(@as(c_int, ERR), redrawwin(null));
}

test "wunctrl expands charable cells and passes wide ones through" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);

    var control = charCell(1);
    const expanded = wunctrl(&control) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(cell.wchar_t, '^'), expanded[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'A'), expanded[1]);
    try testing.expectEqual(@as(cell.wchar_t, 0), expanded[2]);

    var printable = charCell('A');
    const plain = wunctrl(&printable) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(cell.wchar_t, 'A'), plain[0]);

    // A multi-character cell is not charable: the cell's own chars come back.
    var wide = charCell('W');
    wide.chars[1] = 'X';
    const passthrough = wunctrl(&wide) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(cell.wchar_t, 'W'), passthrough[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'X'), passthrough[1]);
    try testing.expectEqual(@as(usize, @intFromPtr(&wide.chars)), @intFromPtr(passthrough));

    try testing.expectEqual(@as(?[*]cell.wchar_t, null), wunctrl(null));

    // Without a current screen C returns the cell string, never the buffer.
    lifecycle.setCurrentScreen(null);
    const no_screen = wunctrl(&printable) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, @intFromPtr(&printable.chars)), @intFromPtr(no_screen));
}

test "mcprint writes mc5/mc4 or the expanded mc5p" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);

    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    sp.output_fd = fds[1];

    const term = &sp.termtype.?;
    var data = [_]u8{ 'h', 'i' };

    // No printer caps: ERR, like C.
    try testing.expectEqual(@as(c_int, ERR), mcprint(&data, 2));
    try testing.expectEqual(@as(c_int, ERR), mcprint(&data, 0));
    try testing.expectEqual(@as(c_int, ERR), mcprint(null, 2));

    const mc5 = comptime parse.lookupCap("mc5").?;
    const mc4 = comptime parse.lookupCap("mc4").?;
    const mc5p = comptime parse.lookupCap("mc5p").?;
    term.strings[mc5.index] = .{ .value = "<ON>" };
    term.strings[mc4.index] = .{ .value = "<OFF>" };

    try testing.expectEqual(@as(c_int, 11), mcprint(&data, 2));
    var output: [32]u8 = undefined;
    var count = try std.posix.read(fds[0], &output);
    try testing.expectEqualStrings("<ON>hi<OFF>", output[0..count]);

    // mc5p wins over mc5/mc4 and takes the length as its parameter.
    term.strings[mc5p.index] = .{ .value = "<%p1%d>" };
    try testing.expectEqual(@as(c_int, 5), mcprint(&data, 2));
    count = try std.posix.read(fds[0], &output);
    try testing.expectEqualStrings("<2>hi", output[0..count]);
}

test "set_tabsize stores the width and tab expansion reads it" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);
    const win = sp.stdscr.?;

    try testing.expectEqual(@as(usize, 8), win.tabsize);
    try testing.expectEqual(@as(c_int, OK), set_tabsize(4));
    try testing.expectEqual(@as(usize, 4), win.tabsize);

    try ops.wmove(win, 0, 0);
    try addch.waddch(win, 'a');
    try addch.waddch(win, '\t');
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win.curx);

    try testing.expectEqual(@as(c_int, ERR), set_tabsize(0));
    try testing.expectEqual(@as(c_int, ERR), set_tabsize(-3));
    // A rejected width leaves the stored one alone.
    try testing.expectEqual(@as(usize, 4), win.tabsize);

    lifecycle.setCurrentScreen(null);
    try testing.expectEqual(@as(c_int, ERR), set_tabsize(4));
    try testing.expectEqual(@as(c_int, ERR), set_tabsize(0));
}

const WindowCallbackState = struct {
    calls: usize = 0,
    drop_screen: bool = false,
};

fn countingCallback(handle: ?*WINDOW, data: ?*anyopaque) callconv(.c) c_int {
    _ = handle;
    const state: *WindowCallbackState = @ptrCast(@alignCast(data.?));
    state.calls += 1;
    if (state.drop_screen) lifecycle.setCurrentScreen(null);
    return 42;
}

test "use_window runs the callback and restores the current screen" {
    const sp = try testScreen();
    defer releaseTestScreen(sp);
    const handle: *WINDOW = @ptrCast(sp.stdscr.?);

    var state = WindowCallbackState{};
    try testing.expectEqual(@as(c_int, 42), use_window(handle, countingCallback, &state));
    try testing.expectEqual(@as(usize, 1), state.calls);

    // A callback that switches screens does not leak the change.
    state.drop_screen = true;
    try testing.expectEqual(@as(c_int, 42), use_window(handle, countingCallback, &state));
    try testing.expectEqual(@as(usize, 2), state.calls);
    try testing.expect(lifecycle.currentScreen() != null);

    try testing.expectEqual(@as(c_int, ERR), use_window(handle, null, &state));
}

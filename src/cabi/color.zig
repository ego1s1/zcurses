//! C ABI shims for color pairs and attributes: start_color, the pair and
//! color table entry points, the extended pair allocator, and the attr
//! on/off/set/get family.
//!
//! Every export here carries the full C signature from include/curses.h and
//! delegates to the merged color core (src/core/color.zig and
//! src/core/pair_alloc.zig) and the attribute domain (src/core/attr.zig).
//! WINDOW is opaque to C; the pointer is cast to the merged Window at this
//! boundary, and the stdscr forms resolve stdscr through the current SCREEN
//! (src/core/lifecycle.zig).
//!
//! Storage: C keeps the pair table, the extended allocator and the color table
//! on SCREEN (`_color_pairs`, `_pair_alloc`, `_color_table`, `_pair_count`,
//! `_color_count`, `_pair_limit`, `_coloron`). The merged Screen does not carry
//! color state yet, so this shim owns one process-global ColorTable plus
//! PairAlloc, initialized lazily by start_color with the C allocator.
//! Per-SCREEN storage is deferred until the lifecycle owns it; until then a
//! second screen shares the first one's table, like the single termios state
//! in src/cabi/lifecycle.zig.
//!
//! Window attributes: C's `_attrs` and `_color` live on the merged Window
//! (Window.attrs / Window.pair) and are applied to new cells by
//! base/addch.zig render().
//!
//! assume_default_colors stays a stub: the merged ColorTable has no
//! default-color (-1) entries and rejects negative colors, so it cannot
//! support the call yet.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const attr = @import("../core/attr.zig");
const color = @import("../core/color.zig");
const lifecycle = @import("../core/lifecycle.zig");
const pair_alloc = @import("../core/pair_alloc.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const fallback = @import("../gen/fallback.zig");
const parse = @import("../tinfo/parse.zig");
const tparm_core = @import("../tinfo/tparm.zig");

const WINDOW = cabi.WINDOW;
const Window = window.Window;
const Screen = screen.Screen;
const ColorTable = color.ColorTable;
const PairAlloc = pair_alloc.PairAlloc;
const color_t = color.color_t;
const pair_t = color.pair_t;
const attr_t = attr.attr_t;

const ERR = cabi.ERR;
const OK = cabi.OK;

const allocator = std.heap.c_allocator;

/// `ccc` (can_change) boolean index; see the capability table in
/// src/tinfo/parse.zig.
const ccc_index: usize = 27;

// ---------------------------------------------------------------------------
// Color state
// ---------------------------------------------------------------------------

/// The one process-global color state. `color_ready` flips when start_color
/// first runs; the table then lives for the process, as C's SCREEN color
/// storage does until delscreen.
var color_table: ColorTable = undefined;
var pair_allocator: PairAlloc = undefined;
var color_ready = false;

/// Lazily initialize the global table and allocator, or return the existing
/// table. The PairAlloc borrows the global table, whose address never moves.
fn colorState() *ColorTable {
    if (!color_ready) {
        color_table = ColorTable.init(allocator);
        pair_allocator = PairAlloc.init(allocator, &color_table);
        color_ready = true;
    }
    return &color_table;
}

// ---------------------------------------------------------------------------
// Screen plumbing
// ---------------------------------------------------------------------------

fn windowFrom(handle: ?*WINDOW) ?*Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

/// stdscr of the current screen, or null when no screen is installed.
fn stdWindow() ?*Window {
    const sp = lifecycle.currentScreen() orelse return null;
    return sp.stdscr;
}

/// A terminfo numeric capability, clamped to non-negative, or 0 when the
/// screen has no parsed entry.
fn capNumber(sp: *Screen, index: usize) i32 {
    const term = if (sp.termtype) |*value| value else return 0;
    const value = term.numbers[index];
    return if (value > 0) value else 0;
}

fn maxColors(sp: *Screen) color_t {
    const value = capNumber(sp, fallback.caps.numbers.colors);
    return @intCast(@min(value, std.math.maxInt(color_t)));
}

fn maxPairs(sp: *Screen) pair_t {
    const value = capNumber(sp, fallback.caps.numbers.pairs);
    return @intCast(@min(value, std.math.maxInt(pair_t)));
}

// ---------------------------------------------------------------------------
// Color table entry points
// ---------------------------------------------------------------------------

export fn start_color() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const table = colorState();
    table.startColor(maxPairs(sp), maxColors(sp)) catch return ERR;
    return OK;
}

export fn has_colors() callconv(.c) bool {
    const sp = lifecycle.currentScreen() orelse return false;
    return maxColors(sp) > 0 and maxPairs(sp) > 0;
}

export fn can_change_color() callconv(.c) bool {
    const sp = lifecycle.currentScreen() orelse return false;
    if (maxColors(sp) <= 0) return false;
    const term = if (sp.termtype) |*value| value else return false;
    return term.booleans[ccc_index].isTrue();
}

export fn init_pair(pair: pair_t, f: color_t, b: color_t) callconv(.c) c_int {
    if (!color_ready or pair < 0) return ERR;
    pair_allocator.initPair(@intCast(pair), f, b) catch return ERR;
    return OK;
}

export fn pair_content(pair: pair_t, f: ?*color_t, b: ?*color_t) callconv(.c) c_int {
    const f_out = f orelse return ERR;
    const b_out = b orelse return ERR;
    if (!color_ready) return ERR;
    const entry = color_table.pairContent(pair) catch return ERR;
    f_out.* = entry.fg;
    b_out.* = entry.bg;
    return OK;
}

export fn init_color(c: color_t, r: color_t, g: color_t, b: color_t) callconv(.c) c_int {
    if (!color_ready or !color_table.coloron) return ERR;
    if (c < 0 or @as(u32, @intCast(c)) >= color_table.color_count) return ERR;
    const limit = 1000;
    if (r < 0 or r > limit or g < 0 or g > limit or b < 0 or b > limit) return ERR;
    // The merged ColorTable has no initColor method yet; write the entry the
    // way initColorTable fills it.
    color_table.colors[@intCast(c)] = .{ .r = r, .g = g, .b = b };
    emitInitColor(c, r, g, b);
    return OK;
}

/// Emit the terminal's initc sequence for a redefined palette entry, when
/// the entry offers one and the terminal can change colors.
fn emitInitColor(c: color_t, r: color_t, g: color_t, b: color_t) void {
    const sp = lifecycle.currentScreen() orelse return;
    const term = if (sp.termtype) |*value| value else return;
    if (!can_change_color()) return;
    // A palette is a property of the terminal device; emitting it to a
    // redirected descriptor would corrupt whatever stream that is.
    if (std.c.isatty(sp.output_fd) == 0) return;
    const cap_index = comptime parse.lookupCap("initc") orelse return;
    const cap = term.stringBytes(cap_index.index) orelse return;
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const values = [_]tparm_core.Value{
        .{ .number = c },
        .{ .number = r },
        .{ .number = g },
        .{ .number = b },
    };
    tparm_core.expand(&writer, cap, &values) catch return;
    const bytes = writer.buffered();
    var written: usize = 0;
    while (written < bytes.len) {
        const count = std.c.write(sp.output_fd, bytes[written..].ptr, bytes.len - written);
        if (count <= 0) return;
        written += @intCast(count);
    }
}

export fn color_content(c: color_t, r: ?*color_t, g: ?*color_t, b: ?*color_t) callconv(.c) c_int {
    const r_out = r orelse return ERR;
    const g_out = g orelse return ERR;
    const b_out = b orelse return ERR;
    if (!color_ready) return ERR;
    const entry = color_table.colorContent(c) catch return ERR;
    r_out.* = entry.r;
    g_out.* = entry.g;
    b_out.* = entry.b;
    return OK;
}

export fn COLOR_PAIR(pair: c_int) callconv(.c) c_int {
    const bits: u32 = @bitCast(pair);
    return @bitCast(@as(c_uint, color.packPair(@truncate(bits))));
}

export fn PAIR_NUMBER(a: c_int) callconv(.c) c_int {
    return @intCast(attr.PairNumber(@bitCast(a)));
}

// ---------------------------------------------------------------------------
// Extended pair allocation
// ---------------------------------------------------------------------------

/// Narrow a C int color argument to the core's color_t, or null when it does
/// not fit.
fn colorArg(value: c_int) ?color_t {
    if (value < std.math.minInt(color_t) or value > std.math.maxInt(color_t)) return null;
    return @intCast(value);
}

export fn alloc_pair(f: c_int, b: c_int) callconv(.c) c_int {
    const fg = colorArg(f) orelse return ERR;
    const bg = colorArg(b) orelse return ERR;
    if (!color_ready) return ERR;
    const pair = pair_allocator.allocPair(fg, bg) catch return ERR;
    return @intCast(pair);
}

export fn find_pair(f: c_int, b: c_int) callconv(.c) c_int {
    const fg = colorArg(f) orelse return ERR;
    const bg = colorArg(b) orelse return ERR;
    if (!color_ready) return ERR;
    const pair = pair_allocator.findPair(fg, bg) orelse return ERR;
    return @intCast(pair);
}

export fn free_pair(pair: c_int) callconv(.c) c_int {
    if (pair < 0) return ERR;
    if (!color_ready) return ERR;
    pair_allocator.freePair(@intCast(pair)) catch return ERR;
    return OK;
}

// ---------------------------------------------------------------------------
// Window attributes
// ---------------------------------------------------------------------------

/// The pair table's content for the doupdate color hook
/// (cabi/windows.zig), or null before start_color. Pair 0 reports the
/// seeded defaults.
pub fn pairContentOrNull(pair: i32) ?color.ColorPair {
    if (!color_ready or pair < 0 or pair > std.math.maxInt(pair_t)) return null;
    return color_table.pairContent(@intCast(pair)) catch return null;
}

/// Reset both pair tables (C reset_color_pairs); the extended override map
/// lives in cabi/extcolor.zig and clears itself.
pub fn resetPairsNarrow() void {
    if (!color_ready) return;
    color_table.resetPairs();
}

fn wattrOn(win: *Window, at: attr_t) c_int {
    win.attrs |= at & attr.A_ATTRIBUTES;
    // attron(COLOR_PAIR(n)) selects the pair through the attribute word;
    // keep the separate pair field in step so wattr_get reports it.
    const p = attr.PairNumber(at);
    if (p != 0) win.pair = p;
    return OK;
}

fn wattrOff(win: *Window, at: attr_t) c_int {
    win.attrs &= ~(at & attr.A_ATTRIBUTES);
    // Turning the selected pair's bits off deselects the pair too, so a
    // balanced attron/attroff pair leaves the window rendition clean.
    const p: i32 = attr.PairNumber(at);
    if ((at & attr.A_COLOR) != 0 and (p == win.pair or p == 0)) win.pair = 0;
    return OK;
}

fn wattrSet(win: *Window, at: attr_t) c_int {
    win.attrs = at;
    win.pair = attr.PairNumber(at);
    return OK;
}

fn wattrSetPair(win: *Window, at: attr_t, p: pair_t, opts: ?*anyopaque) c_int {
    win.attrs = at & ~attr.A_COLOR;
    win.pair = if (opts) |o| @as(*c_int, @ptrCast(@alignCast(o))).* else p;
    return OK;
}

fn wattrGet(win: *Window, at: ?*attr_t, p: ?*pair_t, opts: ?*anyopaque) c_int {
    if (at) |out| out.* = win.attrs;
    if (p) |out| out.* = @truncate(win.pair);
    if (opts) |o| @as(*c_int, @ptrCast(@alignCast(o))).* = win.pair;
    return OK;
}

export fn wattron(win_handle: ?*WINDOW, at: c_int) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrOn(win, @bitCast(at));
}

export fn wattroff(win_handle: ?*WINDOW, at: c_int) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrOff(win, @bitCast(at));
}

export fn wattrset(win_handle: ?*WINDOW, at: c_int) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrSet(win, @bitCast(at));
}

export fn wattr_on(win_handle: ?*WINDOW, at: attr_t, opts: ?*anyopaque) callconv(.c) c_int {
    _ = opts;
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrOn(win, at);
}

export fn wattr_off(win_handle: ?*WINDOW, at: attr_t, opts: ?*anyopaque) callconv(.c) c_int {
    _ = opts;
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrOff(win, at);
}

export fn wattr_set(
    win_handle: ?*WINDOW,
    at: attr_t,
    p: pair_t,
    opts: ?*anyopaque,
) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrSetPair(win, at, p, opts);
}

export fn wattr_get(
    win_handle: ?*WINDOW,
    at: ?*attr_t,
    p: ?*pair_t,
    opts: ?*anyopaque,
) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrGet(win, at, p, opts);
}

export fn wstandout(win_handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrSet(win, attr.A_STANDOUT);
}

export fn wstandend(win_handle: ?*WINDOW) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    return wattrSet(win, attr.A_NORMAL);
}

export fn attron(at: c_int) callconv(.c) c_int {
    const win = stdWindow() orelse return ERR;
    return wattrOn(win, @bitCast(at));
}

export fn attroff(at: c_int) callconv(.c) c_int {
    const win = stdWindow() orelse return ERR;
    return wattrOff(win, @bitCast(at));
}

export fn attrset(at: c_int) callconv(.c) c_int {
    const win = stdWindow() orelse return ERR;
    return wattrSet(win, @bitCast(at));
}

export fn attr_on(at: attr_t, opts: ?*anyopaque) callconv(.c) c_int {
    _ = opts;
    const win = stdWindow() orelse return ERR;
    return wattrOn(win, at);
}

export fn attr_off(at: attr_t, opts: ?*anyopaque) callconv(.c) c_int {
    _ = opts;
    const win = stdWindow() orelse return ERR;
    return wattrOff(win, at);
}

export fn attr_set(at: attr_t, p: pair_t, opts: ?*anyopaque) callconv(.c) c_int {
    const win = stdWindow() orelse return ERR;
    return wattrSetPair(win, at, p, opts);
}

export fn attr_get(at: ?*attr_t, p: ?*pair_t, opts: ?*anyopaque) callconv(.c) c_int {
    const win = stdWindow() orelse return ERR;
    return wattrGet(win, at, p, opts);
}

export fn standout() callconv(.c) c_int {
    const win = stdWindow() orelse return ERR;
    return wattrSet(win, attr.A_STANDOUT);
}

export fn standend() callconv(.c) c_int {
    const win = stdWindow() orelse return ERR;
    return wattrSet(win, attr.A_NORMAL);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "color pair helpers pack and unpack the attr field" {
    try std.testing.expectEqual(@as(c_int, 0x00000100), COLOR_PAIR(1));
    try std.testing.expectEqual(@as(c_int, 7), PAIR_NUMBER(COLOR_PAIR(7)));
    try std.testing.expectEqual(@as(c_int, 0), PAIR_NUMBER(@as(c_int, @bitCast(attr.A_BOLD))));
    // The C entry point truncates like the COLOR_PAIR macro.
    try std.testing.expectEqual(COLOR_PAIR(0x34), COLOR_PAIR(0x1234));
}

test "window attribute on off set and get round trip" {
    const win = try window.create(std.testing.allocator, 2, 2, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *WINDOW = @ptrCast(win);

    var at: attr_t = 1;
    var pair: pair_t = 1;
    try std.testing.expectEqual(@as(c_int, OK), wattr_get(handle, &at, &pair, null));
    try std.testing.expectEqual(@as(attr_t, 0), at);
    try std.testing.expectEqual(@as(pair_t, 0), pair);

    try std.testing.expectEqual(@as(c_int, OK), wattr_on(handle, attr.A_BOLD, null));
    try std.testing.expectEqual(@as(c_int, OK), wattr_on(handle, attr.A_UNDERLINE, null));
    try std.testing.expectEqual(@as(c_int, OK), wattr_off(handle, attr.A_BOLD, null));
    try std.testing.expectEqual(@as(c_int, OK), wattr_set(handle, attr.A_REVERSE, 3, null));

    try std.testing.expectEqual(@as(c_int, OK), wattr_get(handle, &at, &pair, null));
    try std.testing.expectEqual(attr.A_REVERSE, at);
    try std.testing.expectEqual(@as(pair_t, 3), pair);

    // A null window is the C ERR case.
    try std.testing.expectEqual(@as(c_int, ERR), wattr_on(null, attr.A_BOLD, null));
}

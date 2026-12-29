//! C ABI shims for the extended color entry points, the default-color pair,
//! and the small input leftovers: wgetdelay, is_keypad and the mv get forms.
//!
//! Every export carries the full C signature from include/curses.h. The
//! narrow color state (pair table, extended allocator, color table) lives in
//! src/cabi/color.zig and is private to that file, so this module drives it
//! through the exported C entry points (init_pair, pair_content, init_color,
//! color_content) exactly as C code would, and keeps only the entries those
//! entry points cannot represent in an override map:
//! - pair colors of -1 (the terminal default): the merged PairAlloc keys its
//!   fast index on color numbers and rejects negatives, and
//! - pair and color numbers past NCURSES_PAIRS_T / NCURSES_COLOR_T: the narrow
//!   entry points take short arguments.
//! Extended reads consult the override first, then the narrow table, so both
//! views agree whenever the narrow table can hold the entry.
//!
//! Default colors: src/core/color.zig accepts -1 in init_pair and
//! pair_content. assume_default_colors writes pair 0 through the narrow
//! init_pair for non-negative colors; a default (-1) component has no narrow
//! slot and stays in the override map until reset_color_pairs drops it.
//! reset_color_pairs cannot reset the narrow pair table, which exports no
//! reset entry point; it clears the extended overrides only.
//!
//! is_keypad reads the merged WINDOW's `use_keypad` field (C `_use_keypad`).
//! The input context in src/cabi/input.zig keeps its keypad flag private and
//! process-global, so keypad() does not mirror into the window yet.
//!
//! The mv get forms move the window cursor with the merged wmove and then
//! call the wgetch/wgetstr/wgetnstr exports of src/cabi/input.zig, exactly
//! like the C macros.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const ops = @import("../base/ops.zig");
const color = @import("../core/color.zig");
const lifecycle = @import("../core/lifecycle.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const options = @import("../input/options.zig");
const fallback = @import("../gen/fallback.zig");

const WINDOW = cabi.WINDOW;
const Window = window.Window;
const Screen = screen.Screen;
const color_t = color.color_t;
const pair_t = color.pair_t;

const ERR = cabi.ERR;
const OK = cabi.OK;

const allocator = std.heap.c_allocator;

// C ABI entry points already exported by sibling shim modules. Calling them
// the way C code would keeps one copy of the state they own instead of
// duplicating it here.
extern fn init_pair(pair: c_short, f: c_short, b: c_short) c_int;
extern fn pair_content(pair: c_short, f: ?*c_short, b: ?*c_short) c_int;
extern fn init_color(c: c_short, r: c_short, g: c_short, b: c_short) c_int;
extern fn color_content(c: c_short, r: ?*c_short, g: ?*c_short, b: ?*c_short) c_int;
extern fn start_color() c_int;
extern fn wgetch(win: ?*WINDOW) c_int;
extern fn wgetstr(win: ?*WINDOW, str: ?[*]u8) c_int;
extern fn wgetnstr(win: ?*WINDOW, str: ?[*]u8, n: c_int) c_int;

fn windowHandle(win: *Window) *WINDOW {
    return @ptrCast(win);
}

fn windowFrom(handle: ?*WINDOW) ?*Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn windowFromConst(handle: ?*const WINDOW) ?*const Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

// ---------------------------------------------------------------------------
// Extended color state
// ---------------------------------------------------------------------------

/// One pair entry the narrow table cannot hold.
const ExtPair = struct {
    fg: c_int,
    bg: c_int,
};

/// Pair overrides keyed by the full pair number: default colors and pair
/// numbers past NCURSES_PAIRS_T.
var ext_pairs: std.AutoHashMapUnmanaged(u32, ExtPair) = .{};

/// Color overrides keyed by the full color number: entries past
/// NCURSES_COLOR_T that the narrow color table cannot address.
var ext_colors: color.ExtendedColorSlots = .{};

/// Terminal limits reported by the current screen's terminfo entry.
const Limits = struct {
    pairs: u32 = 0,
    colors: u32 = 0,

    /// C `_pair_limit` for the NCURSES_EXT_FUNCS build: the declared pairs
    /// plus the default-color allowance.
    fn pairLimit(self: Limits) u32 {
        return self.pairs + 1 + 2 * self.colors;
    }
};

/// A terminfo numeric capability, clamped to non-negative, or 0 when the
/// screen has no parsed entry.
fn capNumber(sp: *Screen, index: usize) i32 {
    const term = if (sp.termtype) |*value| value else return 0;
    const value = term.numbers[index];
    return if (value > 0) value else 0;
}

fn limits() Limits {
    const sp = lifecycle.currentScreen() orelse return .{};
    return .{
        .pairs = @intCast(capNumber(sp, fallback.caps.numbers.pairs)),
        .colors = @intCast(capNumber(sp, fallback.caps.numbers.colors)),
    };
}

/// Whether C's start_color has run. The narrow shim keeps `_coloron` private,
/// so this probes the exported pair_content: pair 0 exists exactly when the
/// color table is on.
fn colorsStarted() bool {
    var fg: c_short = 0;
    var bg: c_short = 0;
    return pair_content(0, &fg, &bg) == OK;
}

/// A color argument: -1 for the terminal default, else a number inside
/// COLORS.
fn validColor(value: c_int, colors: u32) bool {
    if (value == @as(c_int, color.default_color)) return true;
    if (value < 0) return false;
    return @as(u32, @intCast(value)) < colors;
}

/// Store the default pair as pair 0. The narrow entry point accepts
/// non-negative colors; a default component goes to the override map.
fn setDefaultPair(fg: c_int, bg: c_int) c_int {
    // The narrow table accepts -1 components, so pair 0 lives there and
    // pair_content(0) agrees with extended_pair_content(0).
    if (init_pair(0, @intCast(fg), @intCast(bg)) != OK) return ERR;
    _ = ext_pairs.remove(0);
    return OK;
}

// ---------------------------------------------------------------------------
// Default colors
// ---------------------------------------------------------------------------

export fn assume_default_colors(fg: c_int, bg: c_int) callconv(.c) c_int {
    if (!colorsStarted()) return ERR;
    const lim = limits();
    if (!validColor(fg, lim.colors) or !validColor(bg, lim.colors)) return ERR;
    return setDefaultPair(fg, bg);
}

export fn use_default_colors() callconv(.c) c_int {
    const default = @as(c_int, color.default_color);
    return assume_default_colors(default, default);
}

// ---------------------------------------------------------------------------
// Extended pair and color entry points
// ---------------------------------------------------------------------------

export fn init_extended_pair(pair: c_int, fg: c_int, bg: c_int) callconv(.c) c_int {
    if (!colorsStarted()) return ERR;
    const lim = limits();
    if (pair < 0 or @as(u32, @intCast(pair)) >= lim.pairLimit()) return ERR;
    if (!validColor(fg, lim.colors) or !validColor(bg, lim.colors)) return ERR;

    if (pair <= std.math.maxInt(pair_t) and fg >= 0 and bg >= 0) {
        const result = init_pair(@intCast(pair), @intCast(fg), @intCast(bg));
        _ = ext_pairs.remove(@intCast(pair));
        return result;
    }
    // Default colors and pair numbers past NCURSES_PAIRS_T have no slot in
    // the narrow table; the override map keeps them for extended reads.
    ext_pairs.put(allocator, @intCast(pair), .{ .fg = fg, .bg = bg }) catch return ERR;
    return OK;
}

export fn extended_pair_content(pair: c_int, fg: ?*c_int, bg: ?*c_int) callconv(.c) c_int {
    const fg_out = fg orelse return ERR;
    const bg_out = bg orelse return ERR;
    if (!colorsStarted()) return ERR;
    const lim = limits();
    if (pair < 0 or @as(u32, @intCast(pair)) >= lim.pairLimit()) return ERR;

    if (ext_pairs.get(@intCast(pair))) |entry| {
        fg_out.* = entry.fg;
        bg_out.* = entry.bg;
        return OK;
    }
    if (pair <= std.math.maxInt(pair_t)) {
        var f: c_short = 0;
        var b: c_short = 0;
        if (pair_content(@intCast(pair), &f, &b) != OK) return ERR;
        fg_out.* = f;
        bg_out.* = b;
        return OK;
    }
    // A pair the narrow table never touched reads as its zero entry.
    fg_out.* = 0;
    bg_out.* = 0;
    return OK;
}

export fn init_extended_color(c: c_int, r: c_int, g: c_int, b: c_int) callconv(.c) c_int {
    if (!colorsStarted()) return ERR;
    const lim = limits();
    if (c < 0 or @as(u32, @intCast(c)) >= lim.colors) return ERR;
    if (r < 0 or r > 1000 or g < 0 or g > 1000 or b < 0 or b > 1000) return ERR;

    if (c <= std.math.maxInt(color_t)) {
        return init_color(@intCast(c), @intCast(r), @intCast(g), @intCast(b));
    }
    // Color numbers past NCURSES_COLOR_T have no slot in the narrow table.
    ext_colors.set(allocator, @intCast(c), .{
        .r = @intCast(r),
        .g = @intCast(g),
        .b = @intCast(b),
    }) catch return ERR;
    return OK;
}

export fn extended_color_content(c: c_int, r: ?*c_int, g: ?*c_int, b: ?*c_int) callconv(.c) c_int {
    const r_out = r orelse return ERR;
    const g_out = g orelse return ERR;
    const b_out = b orelse return ERR;
    if (!colorsStarted()) return ERR;
    const lim = limits();
    if (c < 0 or @as(u32, @intCast(c)) >= lim.colors) return ERR;

    if (ext_colors.get(@intCast(c))) |entry| {
        r_out.* = entry.r;
        g_out.* = entry.g;
        b_out.* = entry.b;
        return OK;
    }
    if (c <= std.math.maxInt(color_t)) {
        var cr: c_short = 0;
        var cg: c_short = 0;
        var cb: c_short = 0;
        if (color_content(@intCast(c), &cr, &cg, &cb) != OK) return ERR;
        r_out.* = cr;
        g_out.* = cg;
        b_out.* = cb;
        return OK;
    }
    // A color the narrow table never touched reads as its zero entry.
    r_out.* = 0;
    g_out.* = 0;
    b_out.* = 0;
    return OK;
}

export fn reset_color_pairs() callconv(.c) void {
    ext_pairs.clearRetainingCapacity();
    @import("color.zig").resetPairsNarrow();
}

// ---------------------------------------------------------------------------
// Input leftovers
// ---------------------------------------------------------------------------

export fn wgetdelay(win_handle: ?*const WINDOW) callconv(.c) c_int {
    const win = windowFromConst(win_handle) orelse return 0;
    return options.wgetdelay(win);
}

export fn is_keypad(win_handle: ?*const WINDOW) callconv(.c) bool {
    const win = windowFromConst(win_handle) orelse return false;
    return win.use_keypad;
}

/// C wmove before a get: false when the move is ERR.
fn moveTo(win: *Window, y: c_int, x: c_int) bool {
    ops.wmove(win, y, x) catch return false;
    return true;
}

export fn mvwgetch(win_handle: ?*WINDOW, y: c_int, x: c_int) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    if (!moveTo(win, y, x)) return ERR;
    return wgetch(win_handle);
}

export fn mvgetch(y: c_int, x: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const win = sp.stdscr orelse return ERR;
    return mvwgetch(windowHandle(win), y, x);
}

export fn mvwgetstr(win_handle: ?*WINDOW, y: c_int, x: c_int, str: ?[*]u8) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    if (!moveTo(win, y, x)) return ERR;
    return wgetstr(win_handle, str);
}

export fn mvgetstr(y: c_int, x: c_int, str: ?[*]u8) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const win = sp.stdscr orelse return ERR;
    return mvwgetstr(windowHandle(win), y, x, str);
}

export fn mvwgetnstr(win_handle: ?*WINDOW, y: c_int, x: c_int, str: ?[*]u8, n: c_int) callconv(.c) c_int {
    const win = windowFrom(win_handle) orelse return ERR;
    if (!moveTo(win, y, x)) return ERR;
    return wgetnstr(win_handle, str, n);
}

export fn mvgetnstr(y: c_int, x: c_int, str: ?[*]u8, n: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const win = sp.stdscr orelse return ERR;
    return mvwgetnstr(windowHandle(win), y, x, str, n);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "wgetdelay reports the window delay and zero for a null window" {
    const win = try window.create(std.testing.allocator, 2, 2, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *const WINDOW = @ptrCast(win);

    try std.testing.expectEqual(@as(c_int, options.BLOCKING), wgetdelay(handle));
    options.wtimeout(win, 250);
    try std.testing.expectEqual(@as(c_int, 250), wgetdelay(handle));
    options.nodelay(win, true);
    try std.testing.expectEqual(@as(c_int, 0), wgetdelay(handle));
    try std.testing.expectEqual(@as(c_int, 0), wgetdelay(null));
}

test "is_keypad reports the window field and false for a null window" {
    const win = try window.create(std.testing.allocator, 2, 2, 0, 0, 0);
    defer window.destroy(win, std.testing.allocator);
    const handle: *const WINDOW = @ptrCast(win);

    try std.testing.expect(!is_keypad(handle));
    win.use_keypad = true;
    try std.testing.expect(is_keypad(handle));
    try std.testing.expect(!is_keypad(null));
}

test "color arguments accept defaults and reject other negatives" {
    try std.testing.expect(validColor(-1, 8));
    try std.testing.expect(validColor(0, 8));
    try std.testing.expect(validColor(7, 8));
    try std.testing.expect(!validColor(8, 8));
    try std.testing.expect(!validColor(-2, 8));
}

test "ext pair overrides round trip" {
    var map: std.AutoHashMapUnmanaged(u32, ExtPair) = .{};
    defer map.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?ExtPair, null), map.get(5));
    try map.put(std.testing.allocator, 5, .{ .fg = -1, .bg = -1 });
    try std.testing.expectEqual(ExtPair{ .fg = -1, .bg = -1 }, map.get(5).?);
    try std.testing.expectEqual(@as(?ExtPair, null), map.get(6));
}

test "mv forms reject a missing screen or window before reading" {
    lifecycle.setCurrentScreen(null);
    try std.testing.expectEqual(@as(c_int, ERR), mvgetch(0, 0));
    try std.testing.expectEqual(@as(c_int, ERR), mvgetstr(0, 0, null));
    try std.testing.expectEqual(@as(c_int, ERR), mvgetnstr(0, 0, null, 0));
    try std.testing.expectEqual(@as(c_int, ERR), mvwgetch(null, 0, 0));
    try std.testing.expectEqual(@as(c_int, ERR), mvwgetstr(null, 0, 0, null));
    try std.testing.expectEqual(@as(c_int, ERR), mvwgetnstr(null, 0, 0, null, 0));
}

test "default colors set pair zero and extended content reads them back" {
    const env = @import("../tinfo/setup.zig").Env{ .pairs = &.{
        .{ .name = "TERM", .value = "xterm-256color" },
    } };
    const stdscr = try lifecycle.initscr(std.testing.allocator, std.testing.io, env);
    defer {
        ext_pairs.clearRetainingCapacity();
        ext_colors.clear();
        if (lifecycle.currentScreen()) |sp| lifecycle.delscreen(sp);
    }
    const sp = lifecycle.currentScreen().?;
    try std.testing.expectEqual(stdscr, sp.stdscr.?);

    try std.testing.expectEqual(@as(c_int, OK), start_color());
    try std.testing.expectEqual(@as(c_int, OK), assume_default_colors(-1, -1));

    var fg: c_int = 0;
    var bg: c_int = 0;
    try std.testing.expectEqual(@as(c_int, OK), extended_pair_content(0, &fg, &bg));
    try std.testing.expectEqual(@as(c_int, -1), fg);
    try std.testing.expectEqual(@as(c_int, -1), bg);

    // Default colors have no narrow slot, so they stay in the override map.
    try std.testing.expectEqual(@as(c_int, OK), init_extended_pair(5, -1, -1));
    try std.testing.expectEqual(@as(c_int, OK), extended_pair_content(5, &fg, &bg));
    try std.testing.expectEqual(@as(c_int, -1), fg);
    try std.testing.expectEqual(@as(c_int, -1), bg);

    // Representable pairs go through the narrow table and agree both ways.
    try std.testing.expectEqual(@as(c_int, OK), init_extended_pair(7, 1, 2));
    var nfg: c_short = 0;
    var nbg: c_short = 0;
    try std.testing.expectEqual(@as(c_int, OK), pair_content(7, &nfg, &nbg));
    try std.testing.expectEqual(@as(c_short, 1), nfg);
    try std.testing.expectEqual(@as(c_int, OK), extended_pair_content(7, &fg, &bg));
    try std.testing.expectEqual(@as(c_int, 1), fg);
    try std.testing.expectEqual(@as(c_int, 2), bg);

    // Pair numbers past NCURSES_PAIRS_T use the override map too. The pair
    // limit is the terminfo pair count plus the default-color allowance, so
    // the top pair only exists above the short range on large terminals.
    const lim = limits();
    try std.testing.expectEqual(@as(c_int, ERR), init_extended_pair(@intCast(lim.pairLimit()), 0, 0));
    try std.testing.expectEqual(@as(c_int, ERR), init_extended_pair(1, @intCast(lim.colors), 0));
    try std.testing.expectEqual(@as(c_int, ERR), extended_pair_content(-1, &fg, &bg));
    try std.testing.expectEqual(@as(c_int, ERR), extended_pair_content(0, null, &bg));
    if (lim.pairLimit() > @as(u32, @intCast(std.math.maxInt(pair_t))) + 1) {
        const wide: c_int = @intCast(lim.pairLimit() - 1);
        try std.testing.expectEqual(@as(c_int, OK), init_extended_pair(wide, 3, 4));
        try std.testing.expectEqual(@as(c_int, OK), extended_pair_content(wide, &fg, &bg));
        try std.testing.expectEqual(@as(c_int, 3), fg);
        try std.testing.expectEqual(@as(c_int, 4), bg);
    }

    // Extended colors share the narrow color table for in-range numbers.
    try std.testing.expectEqual(@as(c_int, OK), init_extended_color(1, 500, 0, 0));
    var r: c_int = 0;
    var g: c_int = 0;
    var b: c_int = 0;
    try std.testing.expectEqual(@as(c_int, OK), extended_color_content(1, &r, &g, &b));
    try std.testing.expectEqual(@as(c_int, 500), r);
    try std.testing.expectEqual(@as(c_int, 0), g);
    try std.testing.expectEqual(@as(c_int, 0), b);

    // The real stdscr blocks by default.
    try std.testing.expectEqual(@as(c_int, options.BLOCKING), wgetdelay(@ptrCast(stdscr)));

    reset_color_pairs();
    try std.testing.expectEqual(@as(?ExtPair, null), ext_pairs.get(5));
}

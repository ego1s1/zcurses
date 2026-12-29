//! C ABI shims for soft label keys: slk_init and the label, attribute,
//! refresh and wide-string entry points.
//!
//! Every export carries the full C signature from include/curses.h and
//! delegates to one global SlkState (src/tty/slk.zig) plus the current SCREEN
//! from src/core/lifecycle.zig. Rendering writes the label lines at the bottom
//! of newscr, and slk_refresh then runs the merged doupdate
//! (src/tty/update.zig) over a streaming writer on the screen's output
//! descriptor, the same shape as wnoutrefresh/doupdate in src/cabi/windows.zig.
//!
//! C rips the label lines off stdscr and gives the SLK its own window; the
//! merged lifecycle has no ripoffline, so slk_init is accepted after initscr
//! too and the label area is the bottom of newscr instead. slk_clear queues the
//! blanked lines for the next update rather than flushing a private window
//! itself, and pair validation stops at the eight-bit A_COLOR field because the
//! color table's _pair_limit lives in src/cabi/color.zig.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const attr = @import("../core/attr.zig");
const cell = @import("../core/cell.zig");
const lifecycle = @import("../core/lifecycle.zig");
const line = @import("../core/line.zig");
const mb = @import("../core/mb.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const fallback = @import("../gen/fallback.zig");
const setup = @import("../tinfo/setup.zig");
const slk = @import("../tty/slk.zig");
const update = @import("../tty/update.zig");
const terminfo_mod = @import("terminfo.zig");

const Screen = screen.Screen;
const Window = window.Window;
const SlkState = slk.SlkState;
const chtype = cabi.chtype;
const attr_t = cabi.attr_t;
const wchar_t = cell.wchar_t;

const ERR = cabi.ERR;
const OK = cabi.OK;

/// C NCURSES_PAIRS_T (short in the configured build).
const pair_t = i16;

/// The one process-global soft label state, like C's `_slk` on the SCREEN.
var slk_state: SlkState = .{};

/// Physical terminal state kept between the updates this module flushes. C
/// keeps one set on the terminal; like the termios state in
/// src/cabi/lifecycle.zig this single-screen shim keeps its own copy next to
/// the one in src/cabi/windows.zig.
var update_state: update.State = .{};

fn state() *SlkState {
    return &slk_state;
}

fn processIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// newscr of the current screen: where label lines are painted.
fn targetWindow() ?*Window {
    const sp = lifecycle.currentScreen() orelse return null;
    return sp.newscr;
}

/// Capability indices for one update, resolved from the standard terminfo
/// table positions in the compiled-in fallback data.
fn capIndices() lifecycle.CapsIndices {
    return .{
        .move = .{
            .cr = fallback.caps.strings.cr,
            .cup = fallback.caps.strings.cup,
            .cud1 = fallback.caps.strings.cud1,
            .cub1 = fallback.caps.strings.cub1,
            .cuf1 = fallback.caps.strings.cuf1,
            .cuu1 = fallback.caps.strings.cuu1,
        },
        .attr = terminfo_mod.attribute_indices,
        .enter_am_mode = terminfo_mod.capIndex("smam", .string),
        .exit_am_mode = terminfo_mod.capIndex("rmam", .string),
        .parm_ich = terminfo_mod.capIndex("ich", .string),
        .enter_insert_mode = terminfo_mod.capIndex("smir", .string),
        .exit_insert_mode = terminfo_mod.capIndex("rmir", .string),
        .insert_character = terminfo_mod.capIndex("ich1", .string),
        .acsc = terminfo_mod.capIndex("acsc", .string),
        .clear_screen = fallback.caps.strings.clear,
        .clr_eos = fallback.caps.strings.ed,
        .clr_eol = fallback.caps.strings.el,
        .auto_right_margin = fallback.caps.booleans.am,
    };
}

fn updateCaps(sp: *Screen) ?update.Caps {
    const term = if (sp.termtype) |*value| value else return null;
    return lifecycle.updateCaps(term, capIndices()) catch null;
}

/// Run doupdate on the current screen's output descriptor.
fn flush() c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    var caps = updateCaps(sp) orelse return ERR;

    var buffer: [4096]u8 = undefined;
    const file = std.Io.File{ .handle = sp.output_fd, .flags = .{ .nonblocking = false } };
    var file_writer = file.writerStreaming(processIo(), &buffer);

    var colors = terminfo_mod.ColorEmitter{
        .writer = &file_writer.interface,
        .term = if (sp.termtype) |*value| value else null,
    };
    caps.attr_hooks = .{
        .color = colors.hook(),
        .expand = terminfo_mod.expandVidAttributes,
    };

    update.doupdate(&file_writer.interface, sp, caps, .{}, &update_state) catch return ERR;
    if (colors.failed) return ERR;
    file_writer.interface.flush() catch return ERR;
    return OK;
}

// ---------------------------------------------------------------------------
// Initialization and labels
// ---------------------------------------------------------------------------

fn ripoffHook(win: *Window, miny: c_int) callconv(.c) c_int {
    _ = win;
    _ = miny;
    return OK;
}

/// Steal the label lines from the bottom of the screen so they are not part
/// of stdscr, as C's slk_init does through ripoffline. Before initscr the
/// request is queued for setupScreen; after it, stdscr shrinks now.
fn stealLabelLines(lines: usize) void {
    const count: c_int = @intCast(lines);
    const sp = lifecycle.currentScreen() orelse {
        _ = lifecycle.ripoffline(-count, ripoffHook);
        return;
    };
    if (sp.lines <= lines) return;
    const stdscr = sp.stdscr orelse return;
    if (stdscr.height() <= lines) return;
    const y = sp.lines - lines;
    _ = sp.newWindow(lines, sp.columns, @intCast(y), 0) catch return;
    const shrunk = sp.newWindow(stdscr.height() - lines, sp.columns, 0, 0) catch return;
    sp.stdscr = shrunk;
    sp.delwin(stdscr) catch {};
}

export fn slk_init(format: c_int) callconv(.c) c_int {
    const result = state().init(format);
    if (result == OK) stealLabelLines(state().lines());
    return result;
}

export fn slk_set(index: c_int, str: ?[*:0]const u8, justification: c_int) callconv(.c) c_int {
    const text = if (str) |value| std.mem.span(value) else "";
    return state().set(index, text, justification);
}

export fn slk_label(n: c_int) callconv(.c) ?[*:0]u8 {
    return state().labelPtr(n);
}

export fn slk_wset(index: c_int, wstr: ?[*]const wchar_t, justification: c_int) callconv(.c) c_int {
    const wide = wstr orelse return ERR;
    // Convert the wide string to multibyte in a buffer wider than any label
    // field; slk_set applies the column limit afterwards.
    var buffer: [4 * slk.text_capacity + 1]u8 = undefined;
    var len: usize = 0;
    var i: usize = 0;
    while (wide[i] != 0) : (i += 1) {
        if (buffer.len - len < mb.max_bytes) break;
        const written = mb.wctomb(buffer[len..], wide[i]) catch return ERR;
        len += written;
    }
    buffer[len] = 0;
    return state().set(index, buffer[0..len], justification);
}

// ---------------------------------------------------------------------------
// Visibility, touch and refresh
// ---------------------------------------------------------------------------

export fn slk_clear() callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    st.hidden = true;
    if (targetWindow()) |win| st.erase(win);
    return OK;
}

export fn slk_restore() callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    st.hidden = false;
    st.dirty = true;
    return slk_refresh();
}

export fn slk_touch() callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    st.dirty = true;
    return OK;
}

export fn slk_noutrefresh() callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    if (st.hidden) return OK;
    const win = targetWindow() orelse return ERR;
    return st.render(win);
}

export fn slk_refresh() callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    if (st.hidden) return OK;
    if (slk_noutrefresh() == ERR) return ERR;
    return flush();
}

// ---------------------------------------------------------------------------
// Attributes and color pair
// ---------------------------------------------------------------------------

export fn slk_attr() callconv(.c) attr_t {
    const st = state();
    if (st.format == 0) return 0;
    return st.effectiveAttr();
}

export fn slk_attron(ch: chtype) callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    st.attr |= ch & attr.flag_mask;
    if (ch & attr.A_COLOR != 0) st.pair = attr.PairNumber(ch);
    return OK;
}

export fn slk_attroff(ch: chtype) callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    st.attr &= ~(ch & attr.flag_mask);
    if (ch & attr.A_COLOR != 0) st.pair = 0;
    return OK;
}

export fn slk_attrset(ch: chtype) callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    st.attr = ch & attr.flag_mask;
    st.pair = attr.PairNumber(ch);
    return OK;
}

export fn slk_attr_set(ch: attr_t, pair_arg: pair_t, opts: ?*anyopaque) callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    // Extended-color builds read the real pair from opts when supplied.
    const pair_value: c_int = if (opts) |o|
        @as(*const c_int, @ptrCast(@alignCast(o))).*
    else
        pair_arg;
    if (pair_value < 0) return ERR;
    st.attr = ch & attr.flag_mask;
    if (pair_value > 0) st.pair = pair_value;
    return OK;
}

export fn slk_attr_on(ch: attr_t, opts: ?*anyopaque) callconv(.c) c_int {
    // C's macro form: slk_attr_on(a,v) is ((v) ? ERR : slk_attron(a)).
    if (opts != null) return ERR;
    return slk_attron(ch);
}

export fn slk_attr_off(ch: attr_t, opts: ?*anyopaque) callconv(.c) c_int {
    if (opts != null) return ERR;
    return slk_attroff(ch);
}

export fn slk_color(pair_arg: pair_t) callconv(.c) c_int {
    return extended_slk_color(pair_arg);
}

export fn extended_slk_color(pair_arg: c_int) callconv(.c) c_int {
    const st = state();
    if (st.format == 0) return ERR;
    // The pair table's _pair_limit is private to src/cabi/color.zig, so only
    // the sign is checked; the extended pair is kept whole for rendering.
    if (pair_arg < 0) return ERR;
    st.pair = pair_arg;
    return OK;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn reset() void {
    slk_state = .{};
    update_state = .{};
}

fn install(lines: usize, columns: usize) !*Screen {
    const sp = try screen.newterm(testing.allocator, lines, columns);
    lifecycle.setCurrentScreen(sp);
    return sp;
}

fn uninstall(sp: *Screen) void {
    lifecycle.delscreen(sp);
}

fn charAt(win: *Window, y: usize, x: usize) cell.wchar_t {
    return (win.getCell(y, x) catch return 0).chars[0];
}

test "slk_init configures one format and refuses invalid ones" {
    reset();
    defer reset();

    try testing.expectEqual(ERR, slk_init(-1));
    try testing.expectEqual(ERR, slk_init(4));
    try testing.expectEqual(@as(u8, 0), slk_state.format);
    try testing.expectEqual(OK, slk_init(1));
    try testing.expectEqual(@as(u8, 2), slk_state.format);
    try testing.expectEqual(@as(usize, 8), slk_state.maxlab);
    try testing.expectEqual(@as(usize, 8), slk_state.maxlen);
    try testing.expectEqual(ERR, slk_init(0));

    reset();
    try testing.expectEqual(OK, slk_init(3));
    try testing.expectEqual(@as(u8, 4), slk_state.format);
    try testing.expectEqual(@as(usize, 12), slk_state.maxlab);
    try testing.expectEqual(@as(usize, 5), slk_state.maxlen);
}

test "slk_set stores labels and slk_label returns them" {
    reset();
    defer reset();
    _ = slk_init(0);

    try testing.expectEqual(ERR, slk_set(0, "x", 0));
    try testing.expectEqual(ERR, slk_set(1, "x", 3));
    try testing.expectEqual(OK, slk_set(1, "abc", 0));
    try testing.expectEqualStrings("abc", std.mem.span(slk_label(1).?));
    try testing.expectEqual(OK, slk_set(2, "def", 1));
    try testing.expectEqualStrings("def", std.mem.span(slk_label(2).?));
    try testing.expectEqual(@as(?[*:0]u8, null), slk_label(0));
    try testing.expectEqual(@as(?[*:0]u8, null), slk_label(9));

    // A null string is the empty label.
    try testing.expectEqual(OK, slk_set(3, null, 0));
    try testing.expectEqualStrings("", std.mem.span(slk_label(3).?));

    // Nothing is accepted before slk_init.
    reset();
    try testing.expectEqual(ERR, slk_set(1, "x", 0));
    try testing.expectEqual(@as(?[*:0]u8, null), slk_label(1));
}

test "slk_wset converts a wide string into the label" {
    reset();
    defer reset();
    _ = slk_init(0);

    const wide = [_]wchar_t{ 'W', 'i', 'd', 'e', 0 };
    try testing.expectEqual(OK, slk_wset(1, &wide, 0));
    try testing.expectEqualStrings("Wide", std.mem.span(slk_label(1).?));
    try testing.expectEqual(ERR, slk_wset(1, null, 0));
    try testing.expectEqual(ERR, slk_wset(1, &wide, 3));
}

test "slk_noutrefresh paints the bottom line of newscr" {
    reset();
    defer reset();
    const sp = try install(24, 80);
    defer uninstall(sp);

    _ = slk_init(0); // 3-2-3
    try testing.expectEqual(OK, slk_set(1, "One", 0));
    try testing.expectEqual(OK, slk_set(2, "Two", 1));
    const win = sp.newscr.?;
    win.untouch();
    try testing.expectEqual(OK, slk_noutrefresh());

    try testing.expectEqual(@as(cell.wchar_t, 'O'), charAt(win, 23, 0));
    try testing.expectEqual(@as(cell.wchar_t, 'n'), charAt(win, 23, 1));
    try testing.expectEqual(@as(cell.wchar_t, 'e'), charAt(win, 23, 2));
    // Label 2 is at column 9 and centers "Two" in eight columns.
    try testing.expectEqual(@as(cell.wchar_t, 'T'), charAt(win, 23, 11));
    // Only the label rows are queued for the next update.
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), win.line[23].firstchar);
    try testing.expectEqual(line.NOCHANGE, win.line[22].firstchar);
}

test "slk_clear hides the labels until a later repaint" {
    reset();
    defer reset();
    const sp = try install(24, 80);
    defer uninstall(sp);

    _ = slk_init(0);
    _ = slk_set(1, "One", 0);
    try testing.expectEqual(OK, slk_noutrefresh());
    try testing.expectEqual(OK, slk_clear());
    try testing.expect(slk_state.hidden);
    try testing.expectEqual(@as(cell.wchar_t, ' '), charAt(sp.newscr.?, 23, 0));

    // Hidden refreshes draw nothing, even after a touch.
    try testing.expectEqual(OK, slk_touch());
    try testing.expectEqual(OK, slk_noutrefresh());
    try testing.expectEqual(@as(cell.wchar_t, ' '), charAt(sp.newscr.?, 23, 0));

    // Unhiding and repainting brings the labels back.
    slk_state.hidden = false;
    try testing.expectEqual(OK, slk_noutrefresh());
    try testing.expectEqual(@as(cell.wchar_t, 'O'), charAt(sp.newscr.?, 23, 0));

    // Before slk_init the visibility calls fail.
    reset();
    try testing.expectEqual(ERR, slk_clear());
    try testing.expectEqual(ERR, slk_touch());
    try testing.expectEqual(ERR, slk_noutrefresh());
    try testing.expectEqual(ERR, slk_refresh());
    try testing.expectEqual(ERR, slk_restore());
}

test "slk attribute family round trips flags and pairs" {
    reset();
    defer reset();

    // Before slk_init slk_attr is zero and the setters fail.
    try testing.expectEqual(@as(attr_t, 0), slk_attr());
    try testing.expectEqual(ERR, slk_attron(attr.A_BOLD));
    try testing.expectEqual(ERR, slk_attroff(attr.A_BOLD));
    try testing.expectEqual(ERR, slk_attrset(attr.A_BOLD));
    try testing.expectEqual(ERR, slk_attr_set(attr.A_BOLD, 1, null));
    try testing.expectEqual(ERR, slk_attr_on(attr.A_BOLD, null));
    try testing.expectEqual(ERR, slk_attr_off(attr.A_BOLD, null));
    try testing.expectEqual(ERR, slk_color(1));

    _ = slk_init(0);
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT), slk_attr());

    try testing.expectEqual(OK, slk_attron(attr.A_BOLD));
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT | attr.A_BOLD), slk_attr());
    try testing.expectEqual(OK, slk_attroff(attr.A_BOLD));
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT), slk_attr());

    try testing.expectEqual(OK, slk_color(3));
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT | attr.ColorPair(3)), slk_attr());
    try testing.expectEqual(ERR, slk_color(-1));
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT | attr.ColorPair(3)), slk_attr());
    // The extended entry point accepts pairs past the eight-bit mirror.
    try testing.expectEqual(OK, extended_slk_color(300));
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT | attr.ColorPair(44)), slk_attr());
    try testing.expectEqual(ERR, extended_slk_color(-1));

    try testing.expectEqual(OK, slk_attrset(attr.A_UNDERLINE | attr.ColorPair(2)));
    try testing.expectEqual(@as(attr_t, attr.A_UNDERLINE | attr.ColorPair(2)), slk_attr());

    // slk_attr_set validates the pair and honors the extended pair in opts.
    try testing.expectEqual(OK, slk_attr_set(attr.A_REVERSE, 4, null));
    try testing.expectEqual(@as(attr_t, attr.A_REVERSE | attr.ColorPair(4)), slk_attr());
    var extended: c_int = 6;
    try testing.expectEqual(OK, slk_attr_set(attr.A_BLINK, 0, &extended));
    try testing.expectEqual(@as(attr_t, attr.A_BLINK | attr.ColorPair(6)), slk_attr());
    try testing.expectEqual(ERR, slk_attr_set(attr.A_BLINK, -1, null));

    // The attr_on/off macro forms reject a non-null opts.
    var opts: c_int = 0;
    try testing.expectEqual(ERR, slk_attr_on(attr.A_BOLD, &opts));
    try testing.expectEqual(ERR, slk_attr_off(attr.A_BOLD, &opts));
    try testing.expectEqual(OK, slk_attr_on(attr.A_BOLD, null));
    try testing.expectEqual(OK, slk_attr_off(attr.A_BOLD, null));
}

test "slk_refresh flushes the labels to the output descriptor" {
    reset();
    defer reset();

    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const env: setup.Env = .{ .pairs = &.{
        .{ .name = "TERM", .value = "xterm" },
    } };
    const sp = try lifecycle.setupScreen(testing.allocator, testing.io, env, .{
        .output_fd = fds[1],
    });
    lifecycle.setCurrentScreen(sp);
    defer uninstall(sp);

    _ = slk_init(1);
    _ = slk_set(1, "One", 0);
    _ = slk_set(2, "Two", 1);
    try testing.expectEqual(OK, slk_refresh());

    var output: [4096]u8 = undefined;
    const count = try std.posix.read(fds[0], &output);
    const text = output[0..count];
    try testing.expect(std.mem.indexOf(u8, text, "One") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Two") != null);

    // restore after clear repaints and flushes again.
    try testing.expectEqual(OK, slk_clear());
    try testing.expectEqual(OK, slk_restore());
    try testing.expect(!slk_state.hidden);
}

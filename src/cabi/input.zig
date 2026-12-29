//! C ABI shims for input and mouse: wgetch, the getstr family, keypad and the
//! delay options, ungetch, flushinp, meta and the mouse entry points.
//!
//! Every export here carries the full C signature from include/curses.h and
//! delegates to the merged input core in src/input/: wgetch.zig for the read
//! loop over the FdSource, the FIFO and the key try, options.zig for the
//! window delay state, getstr.zig for the line editor, mouse.zig for the
//! report decoder, event queue and the window coordinate transforms.
//!
//! The C ABI only hands out opaque WINDOW and SCREEN pointers, while the
//! merged core keeps the FIFO, trie and mouse queue in caller state. This
//! shim therefore owns one input context for the process, bound lazily to the
//! current screen on the first input call after initscr (or newterm plus
//! set_term) and reading STDIN_FILENO by default. The FIFO, trie and mouse
//! state persist across calls; a screen change rebinds the context and drops
//! the per-screen pieces, and the trie is rebuilt from the new screen's
//! terminfo entry the next time keypad input is used.
//!
//! Known gaps against the C library, all from merged APIs that are not wired:
//! - halfdelay's tick lives in cabi/lifecycle.zig, not this context, so a
//!   timed wgetch wait sees wtimeout/nodelay but not halfdelay.
//! - The FIFO stores bytes; whole key codes from ungetch(KEY_*) and
//!   KEY_MOUSE from ungetmouse ride a small cabi-side pushback queue that
//!   readKey drains before touching the FIFO.
//! - wenclose has no pad row offset: the merged WINDOW carries no _yoffset.

const std = @import("std");
const builtin = @import("builtin");
const cabi = @import("../cabi.zig");
const lifecycle = @import("../core/lifecycle.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const fifo = @import("../input/fifo.zig");
const getch_core = @import("../input/getch.zig");
const getstr_core = @import("../input/getstr.zig");
const mouse = @import("../input/mouse.zig");
const options = @import("../input/options.zig");
const termtype = @import("../tinfo/termtype.zig");
const tries = @import("../input/tries.zig");
const fallback = @import("../gen/fallback.zig");
const resize_mod = @import("../base/resize.zig");
const data_mod = @import("data.zig");
const windows = @import("windows.zig");
const terminfo_mod = @import("terminfo.zig");

const WINDOW = cabi.WINDOW;
const Screen = screen.Screen;
const Window = window.Window;
const Input = getch_core.Input;
const EchoSink = getch_core.EchoSink;
const MouseState = mouse.MouseState;
const Trie = tries.Trie;
const ERR = cabi.ERR;
const OK = cabi.OK;

const allocator = std.heap.c_allocator;

/// C MEVENT from include/curses.h: `short id; int x, y, z; mmask_t bstate;`.
pub const MEVENT = extern struct {
    id: c_short,
    x: c_int,
    y: c_int,
    z: c_int,
    bstate: cabi.mmask_t,
};

/// C TCIFLUSH: discard queued input. The value differs between the BSDs
/// (and macOS, 1) and Linux (0).
const TCIFLUSH: c_int = switch (builtin.os.tag) {
    .linux => 0,
    else => 1,
};

/// The discard of the terminal's input queue; not wrapped by std.c.
extern "c" fn tcflush(fd: c_int, queue_selector: c_int) c_int;

// The one input context. Each piece is a file-scope variable so the pointers
// handed to the merged Input stay valid across calls.
var fd_source: getch_core.FdSource = .{ .fd = std.posix.STDIN_FILENO };
var fifo_state: fifo.Fifo = .{};
var trie_state: ?Trie = null;
var mouse_state: ?MouseState = null;
var halfdelay_state: options.HalfDelay = .{};
var keypad_state: bool = false;
/// Pushback for whole key codes (ungetch of KEY_* values, KEY_MOUSE from
/// ungetmouse), which the byte FIFO cannot carry. Drained before reads.
var key_queue: [16]i32 = undefined;
var key_q_head: usize = 0;
var key_q_count: usize = 0;

fn pushKey(code: i32) bool {
    if (key_q_count == key_queue.len) return false;
    key_queue[(key_q_head + key_q_count) % key_queue.len] = code;
    key_q_count += 1;
    return true;
}

fn popKey() ?i32 {
    if (key_q_count == 0) return null;
    const code = key_queue[key_q_head];
    key_q_head = (key_q_head + 1) % key_queue.len;
    key_q_count -= 1;
    return code;
}
var meta_state: bool = false;
/// The screen the context is bound to; null until the first input call.
var bound_screen: ?*Screen = null;
/// Context token for the injected mouse clock; its value is never read.
var clock_token: u8 = 0;

fn processIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Milliseconds on the monotonic clock, for mouse gesture timing.
fn clockNow(ctx: *anyopaque) i64 {
    _ = ctx;
    const stamp = std.Io.Clock.Timestamp.now(processIo(), .awake);
    return @intCast(@divTrunc(stamp.raw.nanoseconds, std.time.ns_per_ms));
}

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

/// The geometry mouse.zig transforms take, from the merged WINDOW fields.
fn windowRect(win: *const Window) mouse.WindowRect {
    return .{
        .begy = win.begy,
        .begx = win.begx,
        .maxy = win.maxy,
        .maxx = win.maxx,
    };
}

/// Bind the context to `sp`, dropping per-screen state when the current
/// screen changed. C keeps the FIFO, key try and mouse queue on the SCREEN,
/// so switching screens starts them over; the keypad flag is window state
/// and survives.
fn bind(sp: *Screen) void {
    if (bound_screen == sp) return;
    bound_screen = sp;
    fd_source.fd = sp.input_fd;
    fifo_state.clear();
    if (trie_state) |*trie| trie.deinit();
    trie_state = null;
    mouse_state = null;
    halfdelay_state = .{};
    meta_state = false;
    key_q_head = 0;
    key_q_count = 0;
}

fn writeBytes(sp: *Screen, bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const count = std.c.write(sp.output_fd, bytes[written..].ptr, bytes.len - written);
        if (count <= 0) return;
        written += @intCast(count);
    }
}

fn writeByte(sp: *Screen, ch: u8) void {
    var byte: [1]u8 = .{ch};
    writeBytes(sp, &byte);
}

/// Echo target for wgetch: accepted bytes go straight to the screen's
/// output descriptor. C routes them through waddch and wrefresh instead.
fn echoByte(ctx: *anyopaque, ch: u8) void {
    const sp: *Screen = @ptrCast(@alignCast(ctx));
    writeByte(sp, ch);
}

var trie_generation: u32 = 0;

/// Build the key try from the screen's terminfo entry, once per screen and
/// once per define_key generation. The normal-mode CSI cursor sequences
/// are added on top of the terminfo (application-mode) ones, so arrows
/// decode whether or not the terminal honored smkx; user mappings from
/// define_key are replayed last so they win over the built-ins.
fn ensureTrie(sp: *Screen) void {
    if (trie_state != null and trie_generation == terminfo_mod.user_key_generation) return;
    if (trie_state) |*trie| trie.deinit();
    trie_state = null;
    trie_generation = terminfo_mod.user_key_generation;
    const term = if (sp.termtype) |*value| value else return;
    var trie = tries.initFromTermtype(allocator, term, tries.terminfo_keys) catch return;
    const csi_arrows = [_]struct { seq: []const u8, keycode: i32 }{
        .{ .seq = "\x1b[A", .keycode = tries.KEY_UP },
        .{ .seq = "\x1b[B", .keycode = tries.KEY_DOWN },
        .{ .seq = "\x1b[C", .keycode = tries.KEY_RIGHT },
        .{ .seq = "\x1b[D", .keycode = tries.KEY_LEFT },
    };
    for (csi_arrows) |arrow| _ = trie.insert(arrow.seq, arrow.keycode) catch {};
    // Modified keys: ncurses synthesizes codes for ESC[1;<mod><final> and
    // ESC[<n>;<mod>~ beyond the plain sequences (lib_keypad.c). <mod> 2 is
    // shift (mostly the predefined KEY_S* codes), 3..7 step by one per
    // modifier step. Values measured against system ncurses 6.4.
    const modified = [_]struct { seq: []const u8, keycode: i32 }{
        .{ .seq = "\x1b[1;2A", .keycode = 337 }, .{ .seq = "\x1b[1;3A", .keycode = 573 },
        .{ .seq = "\x1b[1;4A", .keycode = 574 }, .{ .seq = "\x1b[1;5A", .keycode = 575 },
        .{ .seq = "\x1b[1;6A", .keycode = 576 }, .{ .seq = "\x1b[1;7A", .keycode = 577 },
        .{ .seq = "\x1b[1;2B", .keycode = 336 }, .{ .seq = "\x1b[1;3B", .keycode = 532 },
        .{ .seq = "\x1b[1;4B", .keycode = 533 }, .{ .seq = "\x1b[1;5B", .keycode = 534 },
        .{ .seq = "\x1b[1;6B", .keycode = 535 }, .{ .seq = "\x1b[1;7B", .keycode = 536 },
        .{ .seq = "\x1b[1;2C", .keycode = 402 }, .{ .seq = "\x1b[1;3C", .keycode = 567 },
        .{ .seq = "\x1b[1;4C", .keycode = 568 }, .{ .seq = "\x1b[1;5C", .keycode = 569 },
        .{ .seq = "\x1b[1;6C", .keycode = 570 }, .{ .seq = "\x1b[1;7C", .keycode = 571 },
        .{ .seq = "\x1b[1;2D", .keycode = 393 }, .{ .seq = "\x1b[1;3D", .keycode = 552 },
        .{ .seq = "\x1b[1;4D", .keycode = 553 }, .{ .seq = "\x1b[1;5D", .keycode = 554 },
        .{ .seq = "\x1b[1;6D", .keycode = 555 }, .{ .seq = "\x1b[1;7D", .keycode = 556 },
        .{ .seq = "\x1b[1;2H", .keycode = 391 }, .{ .seq = "\x1b[1;3H", .keycode = 542 },
        .{ .seq = "\x1b[1;4H", .keycode = 543 }, .{ .seq = "\x1b[1;5H", .keycode = 544 },
        .{ .seq = "\x1b[1;6H", .keycode = 545 }, .{ .seq = "\x1b[1;7H", .keycode = 546 },
        .{ .seq = "\x1b[1;2F", .keycode = 386 }, .{ .seq = "\x1b[1;3F", .keycode = 537 },
        .{ .seq = "\x1b[1;4F", .keycode = 538 }, .{ .seq = "\x1b[1;5F", .keycode = 539 },
        .{ .seq = "\x1b[1;6F", .keycode = 540 }, .{ .seq = "\x1b[1;7F", .keycode = 541 },
        .{ .seq = "\x1b[2;2~", .keycode = 392 }, .{ .seq = "\x1b[2;3~", .keycode = 547 },
        .{ .seq = "\x1b[2;4~", .keycode = 548 }, .{ .seq = "\x1b[2;5~", .keycode = 549 },
        .{ .seq = "\x1b[2;6~", .keycode = 550 }, .{ .seq = "\x1b[2;7~", .keycode = 551 },
        .{ .seq = "\x1b[3;2~", .keycode = 383 }, .{ .seq = "\x1b[3;3~", .keycode = 526 },
        .{ .seq = "\x1b[3;4~", .keycode = 527 }, .{ .seq = "\x1b[3;5~", .keycode = 528 },
        .{ .seq = "\x1b[3;6~", .keycode = 529 }, .{ .seq = "\x1b[3;7~", .keycode = 530 },
        .{ .seq = "\x1b[5;2~", .keycode = 398 }, .{ .seq = "\x1b[5;3~", .keycode = 562 },
        .{ .seq = "\x1b[5;4~", .keycode = 563 }, .{ .seq = "\x1b[5;5~", .keycode = 564 },
        .{ .seq = "\x1b[5;6~", .keycode = 565 }, .{ .seq = "\x1b[5;7~", .keycode = 566 },
        .{ .seq = "\x1b[6;2~", .keycode = 396 }, .{ .seq = "\x1b[6;3~", .keycode = 557 },
        .{ .seq = "\x1b[6;4~", .keycode = 558 }, .{ .seq = "\x1b[6;5~", .keycode = 559 },
        .{ .seq = "\x1b[6;6~", .keycode = 560 }, .{ .seq = "\x1b[6;7~", .keycode = 561 },
    };
    for (modified) |entry| _ = trie.insert(entry.seq, entry.keycode) catch {};
    for (terminfo_mod.userMappings()) |mapping| {
        _ = trie.insert(mapping.sequence, mapping.keycode) catch {};
    }
    trie_state = trie;
}

/// Emit the keypad mode string (smkx on, rmkx off) for `sp`, if it has one.
fn emitKeypadMode(sp: *Screen, on: bool) void {
    const term = if (sp.termtype) |*value| value else return;
    const cap = term.stringBytes(if (on) fallback.caps.strings.smkx else fallback.caps.strings.rmkx) orelse return;
    writeBytes(sp, cap);
}

/// One extended terminfo string by capability name, or null when the entry
/// has no extended section or the name is absent.
fn extendedString(term: *const termtype.Termtype, name: []const u8) ?[]const u8 {
    const ext = term.extended orelse return null;
    var index: usize = 0;
    while (index < ext.nameCount()) : (index += 1) {
        const candidate = ext.name(index).bytes() orelse continue;
        if (!std.mem.eql(u8, candidate, name)) continue;
        if (index >= ext.str_count) return null;
        return ext.string(index).bytes();
    }
    return null;
}

/// The xterm mouse report format from the XM capability, X10 when absent.
fn mouseMode(sp: *Screen) mouse.Mode {
    const term = if (sp.termtype) |*value| value else return .x10;
    return mouse.modeFromXm(extendedString(term, "XM"));
}

/// The process mouse state, created on first use.
fn ensureMouse(sp: *Screen) *MouseState {
    if (mouse_state) |*state| return state;
    mouse_state = MouseState.init(mouseMode(sp));
    if (mouse_state) |*state| {
        state.clock = .{ .ctx = &clock_token, .nowFn = clockNow };
        return state;
    }
    unreachable;
}

/// C recur_wrefresh target for wgetch: the window itself is the context. It
/// only writes output, so a refresh can never recurse into an input read.
fn refreshWindow(ctx: *anyopaque) void {
    const win: *Window = @ptrCast(@alignCast(ctx));
    windows.refreshBeforeInput(win);
}

/// Deferred SIGWINCH work for wgetch: the pending flag itself is owned by
/// the getch core's checkResize; this apply re-queries the window size and
/// resizes the screen (and the LINES/COLUMNS globals) to match.
fn resizePending(ctx: *anyopaque) bool {
    _ = ctx;
    return false;
}

fn resizeApply(ctx: *anyopaque) void {
    const sp: *Screen = @ptrCast(@alignCast(ctx));
    const size = resize_mod.terminalSize(sp.output_fd) orelse return;
    resize_mod.resizeterm(sp, size.lines, size.columns) catch return;
    data_mod.publish(sp);
}

/// Assemble the merged Input for one read. Echo is left to the merged
/// finish() check of SCREEN._echo, except for pads, which C never echoes.
fn inputFor(sp: *Screen, win: *Window) Input {
    const is_pad = (win.flags & window.ISPAD) != 0;
    return .{
        .screen = sp,
        .fifo = &fifo_state,
        .source = fd_source.source(),
        .window = win,
        .halfdelay = halfdelay_state,
        .refresh = getch_core.Refresh{ .ctx = win, .refreshFn = refreshWindow },
        .echo = if (is_pad) null else EchoSink{ .ctx = sp, .writeFn = echoByte },
        .keypad = win.use_keypad,
        .trie = if (trie_state) |*trie| trie else null,
        .mouse = if (mouse_state) |*state| state else null,
        .resize = .{ .ctx = sp, .pendingFn = resizePending, .applyFn = resizeApply },
        .escdelay = data_mod.ESCDELAY,
    };
}

/// One wgetch read mapped to the C return convention: ERR for every merged
/// error, then the 8th-bit strip C does when meta is off.
fn readKey(sp: *Screen, win: *Window, echo: bool) c_int {
    if (popKey()) |code| return filteredKey(code);
    if (win.use_keypad) ensureTrie(sp);
    var input = inputFor(sp, win);
    if (!echo) input.echo = null;
    const code = getch_core.wgetch(&input) catch return ERR;
    return filteredKey(code);
}

fn filteredKey(code: i32) c_int {
    var ch = code;
    if (!meta_state and ch < tries.KEY_MIN and (ch & 0x80) != 0) ch &= 0x7f;
    return ch;
}

/// C getstr limit: ncurses keeps 2048 bytes by default (getstr_limit in
/// lib_data.c), one of which is reserved for the terminating NUL.
const getstr_limit: usize = 2048;

/// C _nc_getstr_limit: a negative request means the default, anything else is
/// capped at it.
fn getstrLimit(n: c_int) usize {
    const limit = getstr_limit - 1;
    if (n < 0) return limit;
    return @min(@as(usize, @intCast(n)), limit);
}

/// Reader over wgetch for the merged line editor: function keys collapse to
/// the byte or terminator C's wgetnstr treats them as, unknown key codes are
/// skipped and the last noteworthy code is kept for the return value.
const LineReader = struct {
    win: *Window,
    result: c_int = OK,
    /// Bytes handed to the editor so far, for the NUL on the error path.
    count: usize = 0,

    pub fn readByte(self: *LineReader) error{Input}!?u8 {
        while (true) {
            const sp = lifecycle.currentScreen() orelse {
                self.result = ERR;
                return error.Input;
            };
            bind(sp);
            const code = readKey(sp, self.win, false);
            if (code == ERR) {
                self.result = ERR;
                return error.Input;
            }
            if (code == tries.KEY_BACKSPACE) return 0x7f;
            if (code == tries.KEY_DOWN or code == tries.KEY_ENTER) return '\n';
            if (code == tries.KEY_RESIZE) {
                self.result = tries.KEY_RESIZE;
                return '\n';
            }
            if (code >= tries.KEY_MIN) continue;
            self.count += 1;
            return @intCast(code);
        }
    }
};

/// Echo target for the line editor: bytes go to the screen's output
/// descriptor, since the merged WINDOW has no cursor-addressed writer here.
const TerminalEcho = struct {
    sp: *Screen,

    pub fn write(self: TerminalEcho, ch: u8) void {
        writeByte(self.sp, ch);
    }
};

export fn wgetch(win: ?*WINDOW) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    bind(sp);
    const w = windowFrom(win) orelse return ERR;
    return readKey(sp, w, true);
}

export fn getch() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    bind(sp);
    const win = sp.stdscr orelse return ERR;
    return readKey(sp, win, true);
}

export fn ungetch(ch: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    bind(sp);
    // Whole key codes bypass the byte FIFO, as C's queue allows.
    if (ch > 0xff) return if (pushKey(ch)) OK else ERR;
    if (ch < 0) return ERR;
    return if (fifo_state.ungetch(@intCast(ch))) OK else ERR;
}

export fn wgetnstr(win: ?*WINDOW, str: ?[*]u8, n: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    bind(sp);
    const w = windowFrom(win) orelse return ERR;
    const out = str orelse return ERR;

    var reader = LineReader{ .win = w };
    const line = getstr_core.readLine(
        out[0..getstrLimit(n)],
        &reader,
        TerminalEcho{ .sp = sp },
        sp.echo,
    ) catch {
        // C leaves the bytes already stored and terminates there; the editor
        // may have erased some of them, so this is the handed-out count,
        // capped at the buffer the caller must provide.
        out[@min(reader.count, getstrLimit(n))] = 0;
        return ERR;
    };
    out[line.len] = 0;
    if (sp.echo and reader.result == OK) writeByte(sp, '\n');
    return reader.result;
}

export fn wgetstr(win: ?*WINDOW, str: ?[*]u8) callconv(.c) c_int {
    return wgetnstr(win, str, -1);
}

export fn getnstr(str: ?[*]u8, n: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const win = sp.stdscr orelse return ERR;
    return wgetnstr(windowHandle(win), str, n);
}

export fn getstr(str: ?[*]u8) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const win = sp.stdscr orelse return ERR;
    return wgetnstr(windowHandle(win), str, -1);
}

export fn keypad(win: ?*WINDOW, flag: bool) callconv(.c) c_int {
    const w = windowFrom(win) orelse return ERR;
    // Keypad state is per window (C _use_keypad); the terminal mode string
    // follows the transition of the window being addressed.
    if (flag != w.use_keypad) {
        if (lifecycle.currentScreen()) |sp| emitKeypadMode(sp, flag);
    }
    w.use_keypad = flag;
    keypad_state = flag;
    if (flag) {
        if (lifecycle.currentScreen()) |sp| {
            bind(sp);
            ensureTrie(sp);
        }
    }
    return OK;
}

export fn notimeout(win: ?*WINDOW, flag: bool) callconv(.c) c_int {
    const w = windowFrom(win) orelse return ERR;
    options.notimeout(w, flag);
    return OK;
}

export fn nodelay(win: ?*WINDOW, flag: bool) callconv(.c) c_int {
    const w = windowFrom(win) orelse return ERR;
    options.nodelay(w, flag);
    return OK;
}

export fn wtimeout(win: ?*WINDOW, delay: c_int) callconv(.c) void {
    const w = windowFrom(win) orelse return;
    options.wtimeout(w, delay);
}

export fn timeout(delay: c_int) callconv(.c) void {
    const sp = lifecycle.currentScreen() orelse return;
    const win = sp.stdscr orelse return;
    options.wtimeout(win, delay);
}

export fn meta(win: ?*WINDOW, flag: bool) callconv(.c) c_int {
    // C ignores the window and uses the current screen; the flag gates the
    // 8th-bit strip in wgetch. The meta_on/meta_off strings are not emitted.
    _ = win;
    const sp = lifecycle.currentScreen() orelse return ERR;
    bind(sp);
    meta_state = flag;
    return OK;
}

export fn flushinp() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    bind(sp);
    fifo_state.clear();
    _ = tcflush(sp.input_fd, TCIFLUSH);
    return OK;
}

export fn mousemask(newmask: cabi.mmask_t, oldmask: ?*cabi.mmask_t) callconv(.c) cabi.mmask_t {
    const sp = lifecycle.currentScreen() orelse return 0;
    bind(sp);
    const state = ensureMouse(sp);
    const previous = state.mousemask(@intCast(newmask));
    if (oldmask) |out| out.* = @intCast(previous);
    // Tell the terminal about the new reporting state, as C's
    // _nc_mouse_init does: SGR 1006 combined with 1000, or 1000 alone
    // for the X10 format.
    const on = state.mask != 0;
    const seq: []const u8 = switch (state.decoder.mode) {
        .sgr1006 => if (on) "\x1b[?1006;1000h" else "\x1b[?1006;1000l",
        .x10 => if (on) "\x1b[?1000h" else "\x1b[?1000l",
    };
    if (on != (previous != 0)) writeBytes(sp, seq);
    return @intCast(state.mask);
}

export fn getmouse(event: ?*MEVENT) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const out = event orelse return ERR;
    bind(sp);
    // Like C, an uninitialized mouse queue reports ERR and leaves the
    // caller's event untouched; an empty queue resets its fields.
    const state = if (mouse_state) |*value| value else return ERR;
    const found = state.getmouse() orelse {
        out.bstate = 0;
        out.x = 0;
        out.y = 0;
        out.z = 0;
        return ERR;
    };
    out.id = found.id;
    out.x = found.x;
    out.y = found.y;
    out.z = found.z;
    out.bstate = @intCast(found.bstate);
    return OK;
}

export fn ungetmouse(event: ?*MEVENT) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const source = event orelse return ERR;
    bind(sp);
    const state = ensureMouse(sp);
    if (!pushKey(tries.KEY_MOUSE)) return ERR;
    const queued = state.ungetmouse(.{
        .id = source.id,
        .x = source.x,
        .y = source.y,
        .z = source.z,
        .bstate = @intCast(source.bstate),
    });
    if (!queued) return ERR;
    return OK;
}

export fn mouseinterval(interval: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return mouse.DEFAULT_MAXCLICK;
    bind(sp);
    return ensureMouse(sp).mouseinterval(interval);
}

export fn has_mouse() callconv(.c) bool {
    const sp = lifecycle.currentScreen() orelse return false;
    const term = if (sp.termtype) |*value| value else return false;
    // The terminal answers mouse reports when its kmous string is defined.
    for (tries.terminfo_keys) |entry| {
        if (entry.keycode == tries.KEY_MOUSE) return term.stringBytes(entry.index) != null;
    }
    return false;
}

export fn wenclose(win: ?*const WINDOW, y: c_int, x: c_int) callconv(.c) bool {
    const w = windowFromConst(win) orelse return false;
    return mouse.wenclose(windowRect(w), y, x);
}

export fn wmouse_trafo(win: ?*const WINDOW, y: ?*c_int, x: ?*c_int, to_screen: bool) callconv(.c) bool {
    const w = windowFromConst(win) orelse return false;
    const py = y orelse return false;
    const px = x orelse return false;
    const converted = mouse.wmouseTrafo(windowRect(w), .{ .y = py.*, .x = px.* }, to_screen) orelse return false;
    py.* = converted.y;
    px.* = converted.x;
    return true;
}

export fn mouse_trafo(y: ?*c_int, x: ?*c_int, to_screen: bool) callconv(.c) bool {
    const sp = lifecycle.currentScreen() orelse return false;
    const win = sp.stdscr orelse return false;
    return wmouse_trafo(windowHandle(win), y, x, to_screen);
}

test "MEVENT matches the header's field order and ABI" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(MEVENT, "id"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(MEVENT, "x"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(MEVENT, "y"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(MEVENT, "z"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(MEVENT, "bstate"));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(MEVENT));
}

test "getstrLimit reserves the NUL byte and caps long requests" {
    try std.testing.expectEqual(@as(usize, 2047), getstrLimit(-1));
    try std.testing.expectEqual(@as(usize, 4), getstrLimit(4));
    try std.testing.expectEqual(@as(usize, 0), getstrLimit(0));
    try std.testing.expectEqual(@as(usize, 2047), getstrLimit(100000));
}

/// Records whether the pre-read refresh had already run when the byte source
/// was read: wnoutrefresh consumes a window's changed ranges, so a refreshed
/// window is no longer touched.
const RefreshOrderProbe = struct {
    win: *Window,
    refreshed_before_read: bool = false,

    fn readFn(ctx: *anyopaque) getch_core.ReadError!?u8 {
        const self: *RefreshOrderProbe = @ptrCast(@alignCast(ctx));
        self.refreshed_before_read = !self.win.isTouched();
        return 'x';
    }

    fn source(self: *RefreshOrderProbe) getch_core.ByteSource {
        return .{ .ctx = self, .readByteFn = readFn };
    }
};

test "wgetch refreshes a touched window before reading and skips untouched and pad windows" {
    const sp = try screen.newterm(std.testing.allocator, 24, 80);
    defer screen.delscreen(sp);
    const previous = lifecycle.currentScreen();
    lifecycle.setCurrentScreen(sp);
    defer lifecycle.setCurrentScreen(previous);
    const stdscr = sp.stdscr.?;
    const newscr = sp.newscr.?;
    sp.raw = true;
    fifo_state.clear();

    // A touched row is merged into newscr before the byte source is read.
    var glyph = try stdscr.getCell(0, 0);
    glyph.chars[0] = 'T';
    try stdscr.setCell(0, 0, glyph);
    try stdscr.touchLine(0, 1);
    var probe = RefreshOrderProbe{ .win = stdscr };
    var input = inputFor(sp, stdscr);
    input.echo = null;
    input.source = probe.source();
    try std.testing.expectEqual(@as(i32, 'x'), try getch_core.wgetch(&input));
    try std.testing.expect(probe.refreshed_before_read);
    try std.testing.expect((try newscr.getCell(0, 0)).chars[0] == 'T');

    // An untouched window is not merged, so its new text never reaches newscr.
    var second = try stdscr.getCell(0, 1);
    second.chars[0] = 'U';
    try stdscr.setCell(0, 1, second);
    var quiet = RefreshOrderProbe{ .win = stdscr };
    var quiet_input = inputFor(sp, stdscr);
    quiet_input.echo = null;
    quiet_input.source = quiet.source();
    try std.testing.expectEqual(@as(i32, 'x'), try getch_core.wgetch(&quiet_input));
    try std.testing.expect((try newscr.getCell(0, 1)).chars[0] != 'U');

    // A pad is never refreshed by wgetch, even when it is touched.
    const pad = try window.create(std.testing.allocator, 2, 10, 0, 0, window.ISPAD);
    defer window.destroy(pad, std.testing.allocator);
    pad.touch();
    var pad_probe = RefreshOrderProbe{ .win = pad };
    var pad_input = inputFor(sp, pad);
    pad_input.source = pad_probe.source();
    try std.testing.expectEqual(@as(i32, 'x'), try getch_core.wgetch(&pad_input));
    try std.testing.expect(!pad_probe.refreshed_before_read);
    try std.testing.expect(pad.isTouched());
}

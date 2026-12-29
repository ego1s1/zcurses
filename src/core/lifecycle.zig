//! Terminal lifecycle: setup, the current-screen pointer and teardown.
//!
//! Ports the setup and teardown flow of `initscr`, `newterm`, `endwin` and
//! `delscreen` from
//! ncurses 6.4 `ncurses/base/lib_initscr.c`, `lib_newterm.c`, `lib_endwin.c`
//! and `lib_set_term.c`, over the merged SCREEN in `screen.zig`. The terminal
//! is resolved through the merged `setupTerm`, screen sizes come from the
//! terminfo entry, a TIOCGWINSZ query or the 80 by 24 default, and updates go
//! through the merged `doupdate` in `tty/update.zig`.
//!
//! Like C, only the current screen pointer is global (`SP`); every other piece
//! of session state lives on the SCREEN. Output is written to caller-supplied
//! writers, so the whole lifecycle is testable without a real terminal.

const std = @import("std");
const addch = @import("../base/addch.zig");
const ops = @import("../base/ops.zig");
const resize = @import("../base/resize.zig");
const cell = @import("cell.zig");
const line = @import("line.zig");
const screen = @import("screen.zig");
const window = @import("window.zig");
const fallback = @import("../gen/fallback.zig");
const setup = @import("../tinfo/setup.zig");
const db = @import("../tinfo/db.zig");
const tt = @import("../tinfo/termtype.zig");
const cost = @import("../tty/cost.zig");
const mvcur = @import("../tty/mvcur.zig");
const putchar = @import("../tty/putchar.zig");
const tty_screen = @import("../tty/screen.zig");
const termios = @import("../tty/termios.zig");
const update = @import("../tty/update.zig");
const vidattr = @import("../tty/vidattr.zig");

const Screen = screen.Screen;
const Window = window.Window;

/// C `SP`: the screen `initscr` installed. `newTerm` callers can keep their
/// own SCREEN and never touch this pointer.
var current_screen: ?*Screen = null;

/// The screen `initscr` made current, if any.
pub fn currentScreen() ?*Screen {
    return current_screen;
}

/// Replace the current-screen pointer, as C `set_term` does.
pub fn setCurrentScreen(sp: ?*Screen) void {
    current_screen = sp;
}

/// One queued C ripoffline request. A positive `line` steals from the top of
/// the screen and a negative one from the bottom; the magnitude is the number
/// of lines. `hook` receives the one-line window and its minimum y coordinate
/// when setupScreen applies the entry.
pub const Ripoff = struct {
    line: i32 = 0,
    hook: ?*const fn (win: *Window, miny: c_int) callconv(.c) c_int = null,
};

/// C N_RIPS: the fixed number of pending ripoffline slots.
pub const max_ripoffs: usize = 5;

/// C _nc_prescreen: settings that exist before any SCREEN does. filter(),
/// use_env() and use_tioctl() update them, and setupScreen copies them onto
/// each new SCREEN. Pending ripoffline requests ride here too: setupScreen
/// consumes and clears them, as C resets safe_ripoff_sp after
/// _nc_setupscreen.
pub const Prescreen = struct {
    filter_mode: bool = false,
    use_env: bool = true,
    /// ncurses defaults to consulting TIOCGWINSZ; use_env's LINES/COLUMNS
    /// still take precedence when set.
    use_tioctl: bool = true,
    /// Pending ripoffline callbacks in registration order.
    ripoffs: [max_ripoffs]Ripoff = @splat(.{}),
    ripoff_count: usize = 0,
};

var prescreen_settings: Prescreen = .{};

/// The process-wide pre-screen settings, as C's _nc_prescreen struct.
pub fn prescreen() *Prescreen {
    return &prescreen_settings;
}

/// C ripoffline/_nc_ripoffline: queue a callback for the next setupScreen.
/// A zero line is accepted and does nothing, and a null hook is stored but
/// skipped later, matching the C checks. Returns false when every slot is
/// taken (C ERR).
pub fn ripoffline(lines: i32, hook: ?*const fn (win: *Window, miny: c_int) callconv(.c) c_int) bool {
    if (lines == 0) return true;
    const pre = &prescreen_settings;
    if (pre.ripoff_count >= max_ripoffs) return false;
    pre.ripoffs[pre.ripoff_count] = .{ .line = lines, .hook = hook };
    pre.ripoff_count += 1;
    return true;
}

pub const Options = struct {
    /// Terminal name. Null reads TERM from the injected environment.
    term: ?[]const u8 = null,
    /// Descriptor used for input modes and termios.
    input_fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    /// Descriptor used for the terminal size query and output.
    output_fd: std.posix.fd_t = std.posix.STDOUT_FILENO,
};

pub const SetupError = setup.SetupError || error{
    /// The terminfo or ioctl size was zero or past NCURSES_SIZE_T.
    InvalidDimensions,
    /// A window origin was rejected; setup only creates windows at (0,0).
    InvalidOrigin,
};

/// Build a live screen for the terminal named by `options.term` or TERM.
///
/// The entry setupTerm leaves allocated is taken over by the SCREEN, so
/// `delscreen` frees it together with the windows. Termios is captured from
/// the input descriptor when it is a terminal; a pipe or file simply leaves
/// the saved slot empty, as ncurses' `_notty` path does.
pub fn setupScreen(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: setup.Env,
    options: Options,
) SetupError!*Screen {
    var capture: EntryCapture = .{ .child = allocator };
    errdefer capture.release();

    const term = try setup.setupTerm(capture.allocator(), io, env, options.term);
    // setupTerm frees every scratch allocation before returning, so the one
    // buffer still live is the compiled entry the Termtype borrows.
    var entry_bytes = try capture.take();
    errdefer if (entry_bytes) |bytes| allocator.free(bytes);

    const size = screenSize(&term, options.output_fd, env, prescreen_settings.use_env, prescreen_settings.use_tioctl);
    const sp = try screen.newterm(allocator, size.lines, size.columns);
    errdefer screen.delscreen(sp);

    sp.filtered = prescreen_settings.filter_mode;
    sp.use_env = prescreen_settings.use_env;
    sp.use_tioctl = prescreen_settings.use_tioctl;

    sp.terminfo_bytes = entry_bytes orelse &.{};
    // The SCREEN owns the entry buffer from here on, so the setup error path
    // above must stop freeing it.
    entry_bytes = null;
    sp.termtype = term;
    sp.input_fd = options.input_fd;
    sp.output_fd = options.output_fd;
    sp.saved_termios = if (termios.save(options.input_fd)) |saved|
        saved.original
    else |_|
        null;
    try applyRipoffs(sp);
    return sp;
}

/// C _nc_setupscreen's ripoff loop over the merged windows: create one window
/// per registered line, invoke its hook, and shrink stdscr so application
/// drawing never covers the stolen rows. The stolen rows stay part of the
/// physical screen (`sp.lines`), so newscr and curscr keep their full size as
/// in C; stdscr is the window whose height and origin change. Top lines shift
/// stdscr down, bottom lines only shorten it. The registry is cleared even
/// when an entry cannot be placed.
fn applyRipoffs(sp: *Screen) SetupError!void {
    const pending = prescreen_settings.ripoff_count;
    defer prescreen_settings.ripoff_count = 0;

    var top: usize = 0;
    var bottom: usize = 0;
    for (prescreen_settings.ripoffs[0..pending]) |entry| {
        const hook = entry.hook orelse continue;
        const magnitude: usize = @intCast(if (entry.line < 0) -entry.line else entry.line);
        if (magnitude == 0) continue;
        if (magnitude > sp.lines - top - bottom) return error.InvalidDimensions;
        const y: usize = if (entry.line < 0) sp.lines - bottom - magnitude else top;
        const win = try sp.newWindow(magnitude, sp.columns, @intCast(y), 0);
        if (entry.line < 0) {
            bottom += magnitude;
        } else {
            top += magnitude;
        }
        _ = hook(win, @intCast(y));
    }
    if (top == 0 and bottom == 0) return;

    const stdscr = sp.stdscr orelse return error.InvalidDimensions;
    const shrunk = try sp.newWindow(sp.lines - top - bottom, sp.columns, @intCast(top), 0);
    sp.stdscr = shrunk;
    // stdscr is a leaf owned window just made by newterm, so the registry
    // accepts its deletion; failing would only leave it for delscreen.
    sp.delwin(stdscr) catch {};
}

/// C newterm: the named entry point for building a SCREEN. It leaves the
/// current-screen pointer alone; `initscr` is the one that installs it.
pub fn newTerm(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: setup.Env,
    options: Options,
) SetupError!*Screen {
    return setupScreen(allocator, io, env, options);
}

/// C _nc_get_screensize, resolved per dimension: LINES/COLUMNS from the
/// environment when use_env allows, then the kernel's TIOCGWINSZ answer
/// when use_tioctl allows, then the terminfo entry, then 80 by 24.
fn screenSize(
    term: *const tt.Termtype,
    output_fd: std.posix.fd_t,
    env: setup.Env,
    use_env: bool,
    use_tioctl: bool,
) resize.Size {
    var lines: usize = 0;
    var columns: usize = 0;
    if (use_env) {
        if (env.get("LINES")) |value| lines = parseEnvSize(value);
        if (env.get("COLUMNS")) |value| columns = parseEnvSize(value);
    }
    if (use_tioctl and (lines == 0 or columns == 0)) {
        if (resize.terminalSize(output_fd)) |size| {
            if (lines == 0) lines = size.lines;
            if (columns == 0) columns = size.columns;
        }
    }
    if (lines == 0) {
        const term_lines = term.numbers[fallback.caps.numbers.lines];
        if (term_lines > 0) lines = @intCast(term_lines);
    }
    if (columns == 0) {
        const term_columns = term.numbers[fallback.caps.numbers.cols];
        if (term_columns > 0) columns = @intCast(term_columns);
    }
    if (lines == 0) lines = 24;
    if (columns == 0) columns = 80;
    return .{ .lines = lines, .columns = columns };
}

fn parseEnvSize(text: []const u8) usize {
    const value = std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t"), 10) catch return 0;
    return if (value > 0) @intCast(value) else 0;
}

pub const InitError = SetupError || error{NoScreen};

/// C initscr: set up the TERM terminal on stdin/stdout, make it current and
/// return stdscr. A second call returns the already-current screen.
pub fn initscr(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: setup.Env,
) InitError!*Window {
    if (current_screen) |sp| return sp.stdscr orelse error.NoScreen;
    const sp = try setupScreen(allocator, io, env, .{});
    current_screen = sp;
    return sp.stdscr orelse error.NoScreen;
}

fn emitter(writer: *std.Io.Writer, sp: *const Screen) putchar.Emitter {
    return .{
        .writer = writer,
        .rows = @intCast(sp.lines),
        .cols = @intCast(sp.columns),
    };
}

/// Enter the alternate screen through the merged tty helpers and remember it
/// so `endwin` leaves it again. Does nothing when the terminal has no smcup.
pub fn enterAltScreen(
    sp: *Screen,
    writer: *std.Io.Writer,
    caps: tty_screen.Caps,
) putchar.Error!void {
    if (sp.alt_screen_active or caps.enter_ca_mode == null) return;
    var em = emitter(writer, sp);
    try tty_screen.enterAltScreen(&em, caps);
    sp.alt_screen_active = true;
}

pub const EndwinError = putchar.Error || error{NoScreen};

/// C endwin for the current screen.
pub fn endwin(writer: *std.Io.Writer, caps: tty_screen.Caps) EndwinError!void {
    const sp = current_screen orelse return error.NoScreen;
    return endwinScreen(sp, writer, caps);
}

/// C endwin: write back the termios captured at setup and leave the alternate
/// screen when it was entered. The SCREEN stays allocated for `delscreen`.
/// After the first call the screen is marked exited and later calls do
/// nothing. A descriptor that is not a terminal has nothing to restore, so a
/// pipe is not an error.
pub fn endwinScreen(
    sp: *Screen,
    writer: *std.Io.Writer,
    caps: tty_screen.Caps,
) putchar.Error!void {
    if (sp.exited) return;
    if (sp.saved_termios) |original| {
        var saved = termios.SavedTermios.init(original);
        termios.restore(sp.input_fd, &saved) catch {};
    }
    sp.exited = true;
    if (sp.alt_screen_active) {
        sp.alt_screen_active = false;
        var em = emitter(writer, sp);
        try tty_screen.exitAltScreen(&em, caps);
    }
}

/// C delscreen: drop the current pointer when it names `sp`, then free the
/// screen's terminfo entry and windows.
pub fn delscreen(sp: *Screen) void {
    if (current_screen == sp) current_screen = null;
    screen.delscreen(sp);
}

// ---------------------------------------------------------------------------
// Capability views
// ---------------------------------------------------------------------------

/// Attribute-output capability indices. Every field is a standard terminfo
/// string-table index; null leaves the capability absent. The integrated build
/// injects these from the generated caps table, tests from literals.
pub const AttributeIndices = struct {
    exit_attribute_mode: ?usize = null,
    exit_alt_charset_mode: ?usize = null,
    enter_alt_charset_mode: ?usize = null,
    exit_underline_mode: ?usize = null,
    enter_underline_mode: ?usize = null,
    exit_standout_mode: ?usize = null,
    enter_standout_mode: ?usize = null,
    exit_italics_mode: ?usize = null,
    enter_italics_mode: ?usize = null,
    enter_blink_mode: ?usize = null,
    enter_bold_mode: ?usize = null,
    enter_dim_mode: ?usize = null,
    enter_reverse_mode: ?usize = null,
    enter_protected_mode: ?usize = null,
    enter_secure_mode: ?usize = null,
    enter_horizontal_hl_mode: ?usize = null,
    enter_left_hl_mode: ?usize = null,
    enter_low_hl_mode: ?usize = null,
    enter_right_hl_mode: ?usize = null,
    enter_top_hl_mode: ?usize = null,
    enter_vertical_hl_mode: ?usize = null,
    set_attributes: ?usize = null,
    /// magic_cookie_glitch (number).
    magic_cookie_glitch: ?usize = null,
    /// max_attributes (number).
    max_attributes: ?usize = null,
    /// no_color_video (number).
    no_color_video: ?usize = null,
};

/// Capability indices used by one refresh.
pub const CapsIndices = struct {
    /// Cursor-motion string indices.
    move: mvcur.CapsView.Indices = .{},
    /// Attribute-output indices.
    attr: AttributeIndices = .{},
    clear_screen: ?usize = null,
    clr_eos: ?usize = null,
    clr_eol: ?usize = null,
    clr_bol: ?usize = null,
    /// auto_right_margin (boolean).
    auto_right_margin: ?usize = null,
    /// ceol_standout_glitch (boolean).
    ceol_standout_glitch: ?usize = null,
    /// enter_am_mode (smam) / exit_am_mode (rmam): the automargin pair the
    /// lower-right-corner workaround toggles.
    enter_am_mode: ?usize = null,
    exit_am_mode: ?usize = null,
    /// parm_ich, enter_insert_mode (smir), exit_insert_mode (rmir) and
    /// insert_character (ich1): the corner insert fallback.
    parm_ich: ?usize = null,
    enter_insert_mode: ?usize = null,
    exit_insert_mode: ?usize = null,
    insert_character: ?usize = null,
    /// acsc: alternate character set pairs for ACS translation.
    acsc: ?usize = null,
};

fn stringAt(term: *const tt.Termtype, index: ?usize) ?[]const u8 {
    const i = index orelse return null;
    std.debug.assert(i < tt.STRCOUNT);
    return term.stringBytes(i);
}

fn numberAt(term: *const tt.Termtype, index: ?usize, default: i32) i32 {
    const i = index orelse return default;
    std.debug.assert(i < tt.NUMCOUNT);
    const value = term.numbers[i];
    return if (value >= 0) value else default;
}

fn booleanAt(term: *const tt.Termtype, index: ?usize) ?bool {
    const i = index orelse return null;
    std.debug.assert(i < tt.BOOLCOUNT);
    return term.booleans[i].isTrue();
}

/// Resolve the attribute capabilities from `term` through `indices`.
pub fn attributeCaps(term: *const tt.Termtype, indices: AttributeIndices) vidattr.VidCaps {
    return .{
        .exit_attribute_mode = stringAt(term, indices.exit_attribute_mode),
        .exit_alt_charset_mode = stringAt(term, indices.exit_alt_charset_mode),
        .enter_alt_charset_mode = stringAt(term, indices.enter_alt_charset_mode),
        .exit_underline_mode = stringAt(term, indices.exit_underline_mode),
        .enter_underline_mode = stringAt(term, indices.enter_underline_mode),
        .exit_standout_mode = stringAt(term, indices.exit_standout_mode),
        .enter_standout_mode = stringAt(term, indices.enter_standout_mode),
        .exit_italics_mode = stringAt(term, indices.exit_italics_mode),
        .enter_italics_mode = stringAt(term, indices.enter_italics_mode),
        .enter_blink_mode = stringAt(term, indices.enter_blink_mode),
        .enter_bold_mode = stringAt(term, indices.enter_bold_mode),
        .enter_dim_mode = stringAt(term, indices.enter_dim_mode),
        .enter_reverse_mode = stringAt(term, indices.enter_reverse_mode),
        .enter_protected_mode = stringAt(term, indices.enter_protected_mode),
        .enter_secure_mode = stringAt(term, indices.enter_secure_mode),
        .enter_horizontal_hl_mode = stringAt(term, indices.enter_horizontal_hl_mode),
        .enter_left_hl_mode = stringAt(term, indices.enter_left_hl_mode),
        .enter_low_hl_mode = stringAt(term, indices.enter_low_hl_mode),
        .enter_right_hl_mode = stringAt(term, indices.enter_right_hl_mode),
        .enter_top_hl_mode = stringAt(term, indices.enter_top_hl_mode),
        .enter_vertical_hl_mode = stringAt(term, indices.enter_vertical_hl_mode),
        .set_attributes = stringAt(term, indices.set_attributes),
        .magic_cookie = numberAt(term, indices.magic_cookie_glitch, 0) > 0,
        .max_attributes = numberAt(term, indices.max_attributes, 1),
        .no_color_video = numberAt(term, indices.no_color_video, 0),
    };
}

fn capCost(cap: ?[]const u8) u32 {
    const text = cap orelse return cost.infinite;
    return cost.expansionCost(text, &.{}) catch cost.infinite;
}

/// Assemble one update's capability views from the stored Termtype.
pub fn updateCaps(term: *const tt.Termtype, indices: CapsIndices) cost.Error!update.Caps {
    const move_caps = mvcur.CapsView.fromTermtype(term, indices.move);
    const clr_eol = stringAt(term, indices.clr_eol);
    const clr_bol = stringAt(term, indices.clr_bol);
    return .{
        .move_caps = move_caps,
        .move_costs = try mvcur.CostTable.fromCaps(move_caps),
        .attr_caps = attributeCaps(term, indices.attr),
        .clear_screen = stringAt(term, indices.clear_screen),
        .clr_eos = stringAt(term, indices.clr_eos),
        .clr_eol = clr_eol,
        .clr_bol = clr_bol,
        .el_cost = capCost(clr_eol),
        .el1_cost = capCost(clr_bol),
        .ceol_standout_glitch = booleanAt(term, indices.ceol_standout_glitch) orelse false,
        .auto_right_margin = booleanAt(term, indices.auto_right_margin) orelse true,
        .enter_am_mode = stringAt(term, indices.enter_am_mode),
        .exit_am_mode = stringAt(term, indices.exit_am_mode),
        .corner_insert = .{
            .parm_ich = stringAt(term, indices.parm_ich),
            .enter_insert_mode = stringAt(term, indices.enter_insert_mode),
            .exit_insert_mode = stringAt(term, indices.exit_insert_mode),
            .insert_character = stringAt(term, indices.insert_character),
        },
        .acs_string = stringAt(term, indices.acsc),
    };
}

pub const RefreshError = update.Error || error{NoTermtype};

/// C refresh: queue stdscr's changed rows in newscr, then run doupdate over
/// curscr and newscr. The merged tree has no wnoutrefresh yet, so the copy is
/// the minimal changed-range version below.
pub fn refreshScreen(
    writer: *std.Io.Writer,
    sp: *Screen,
    indices: CapsIndices,
    options: update.Options,
    state: *update.State,
) RefreshError!void {
    const term = if (sp.termtype) |*value| value else return error.NoTermtype;
    const caps = try updateCaps(term, indices);
    const stdscr = sp.stdscr orelse return error.NoScreen;
    const newscr = sp.newscr orelse return error.NoScreen;
    syncWindow(stdscr, newscr);
    try update.doupdate(writer, sp, caps, options, state);
}

/// Copy a window's changed ranges into `target` and leave the rows queued for
/// doupdate. This is the part of C wnoutrefresh a full-screen refresh needs:
/// changed cells are mirrored, target rows are dirtied, the source rows are
/// marked clean and the cursor and clear flag follow the window.
fn syncWindow(source: *Window, target: *Window) void {
    const rows = @min(source.height(), target.height());
    for (0..rows) |y| {
        const from = &source.line[y];
        if (from.firstchar == line.NOCHANGE or from.lastchar < from.firstchar) {
            from.firstchar = line.NOCHANGE;
            from.lastchar = line.NOCHANGE;
            continue;
        }
        const to = &target.line[y];
        const first: usize = @intCast(from.firstchar);
        const last = @min(@as(usize, @intCast(from.lastchar)), to.text.len - 1);
        from.firstchar = line.NOCHANGE;
        from.lastchar = line.NOCHANGE;
        if (first > last) continue;
        for (first..last + 1) |x| {
            if (!putchar.charEqual(from.text[x], to.text[x])) {
                to.text[x] = from.text[x];
                addch.changedCell(to, @intCast(x));
            }
        }
    }
    target.cury = @min(source.cury, target.maxy);
    target.curx = @min(source.curx, target.maxx);
    if (ops.isCleared(source)) {
        source.flags &= ~ops.CLEAR;
        target.flags |= ops.CLEAR;
    }
}

// ---------------------------------------------------------------------------
// Entry ownership
// ---------------------------------------------------------------------------

/// Allocator wrapper that records live allocations.
///
/// setupTerm owns its compiled entry buffer internally and returns only a
/// Termtype borrowing it. Every other allocation it makes is released before
/// it returns, so after a successful call the single live buffer is the entry
/// bytes, which the SCREEN then owns and `delscreen` frees.
const EntryCapture = struct {
    child: std.mem.Allocator,
    live: [16]?Live = @splat(null),
    overflow: bool = false,

    const Live = struct {
        memory: []u8,
        alignment: std.mem.Alignment,
    };

    fn allocator(self: *EntryCapture) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = captureAlloc,
            .resize = captureResize,
            .remap = captureRemap,
            .free = captureFree,
        } };
    }

    fn captureAlloc(
        context: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *EntryCapture = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.record(memory[0..len], alignment);
        return memory;
    }

    fn record(self: *EntryCapture, memory: []u8, alignment: std.mem.Alignment) void {
        for (&self.live) |*slot| {
            if (slot.* == null) {
                slot.* = .{ .memory = memory, .alignment = alignment };
                return;
            }
        }
        self.overflow = true;
    }

    fn find(self: *EntryCapture, memory: []const u8) ?*?Live {
        for (&self.live) |*slot| {
            if (slot.*) |entry| {
                if (entry.memory.ptr == memory.ptr and entry.memory.len == memory.len) {
                    return slot;
                }
            }
        }
        return null;
    }

    fn captureResize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *EntryCapture = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (self.find(memory)) |slot| slot.*.?.memory.len = new_len;
        return true;
    }

    fn captureRemap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *EntryCapture = @ptrCast(@alignCast(context));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (self.find(memory)) |slot| slot.*.?.memory = moved[0..new_len];
        return moved;
    }

    fn captureFree(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        ret_addr: usize,
    ) void {
        const self: *EntryCapture = @ptrCast(@alignCast(context));
        if (self.find(memory)) |slot| slot.* = null;
        self.child.rawFree(memory, alignment, ret_addr);
    }

    /// The one allocation still live, or null when the entry came from the
    /// static fallback table. An overflowed capture or an unexpected second
    /// buffer is an error: the Termtype would borrow released memory.
    fn take(self: *EntryCapture) error{OutOfMemory}!?[]u8 {
        var count: usize = 0;
        for (self.live) |slot| {
            if (slot != null) count += 1;
        }
        if (self.overflow or count > 1) {
            self.release();
            return error.OutOfMemory;
        }
        var found: ?[]u8 = null;
        for (&self.live) |*slot| {
            if (slot.*) |entry| {
                found = entry.memory;
                slot.* = null;
            }
        }
        return found;
    }

    /// Free every recorded allocation, for setup failures.
    fn release(self: *EntryCapture) void {
        for (&self.live) |*slot| {
            if (slot.*) |entry| {
                self.child.rawFree(entry.memory, entry.alignment, @returnAddress());
                slot.* = null;
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const xterm_env: setup.Env = .{ .pairs = &.{
    .{ .name = "TERM", .value = "xterm" },
} };

const unknown_env: setup.Env = .{ .pairs = &.{
    .{ .name = "TERM", .value = "zz-no-such-term" },
} };

/// True when a root in the usual terminfo search path has `name` in either
/// leaf layout. Lets tests that assert on the system entry skip cleanly when
/// the runner has no database, matching the other system-entry tests.
fn systemEntryExists(allocator: std.mem.Allocator, name: []const u8) !bool {
    for ([_][]const u8{ "/usr/share/terminfo", "/lib/terminfo" }) |root| {
        const path = try db.entryPath(allocator, root, name);
        defer allocator.free(path);
        std.Io.Dir.cwd().access(testing.io, path, .{}) catch continue;
        return true;
    }
    return false;
}

/// Standard string indices for the xterm caps these tests resolve. The
/// integrated build injects the generated table instead.
const xterm_indices: CapsIndices = .{
    .move = .{
        .cr = 2,
        .cup = 10,
        .cud1 = 11,
        .home = 12,
        .cub1 = 14,
        .cuf1 = 17,
        .ll = 18,
        .cuu1 = 19,
    },
    .attr = .{
        .exit_attribute_mode = 39,
        .exit_underline_mode = 42,
        .exit_standout_mode = 45,
        .exit_italics_mode = 66,
        .enter_italics_mode = 67,
        .enter_underline_mode = 36,
        .enter_standout_mode = 37,
        .enter_bold_mode = 26,
        .enter_dim_mode = 30,
        .enter_reverse_mode = 34,
        .enter_blink_mode = 27,
        .enter_protected_mode = 32,
        .enter_secure_mode = 35,
        .set_attributes = 23,
    },
    .clear_screen = 5,
    .clr_eol = 6,
    .clr_eos = 7,
    .auto_right_margin = 1,
};

test "setupScreen sizes stdscr from the system xterm entry" {
    if (!try systemEntryExists(testing.allocator, "xterm")) return error.SkipZigTest;
    const sp = try setupScreen(testing.allocator, testing.io, xterm_env, .{});
    defer delscreen(sp);

    const term = if (sp.termtype) |*value| value else return error.NoTermtype;
    try testing.expectEqual(@as(i32, 80), term.numbers[fallback.caps.numbers.cols]);
    try testing.expectEqual(@as(i32, 24), term.numbers[fallback.caps.numbers.lines]);
    try testing.expectEqual(@as(usize, 24), sp.lines);
    try testing.expectEqual(@as(usize, 80), sp.columns);
    try testing.expectEqual(@as(usize, 24), sp.stdscr.?.height());
    try testing.expectEqual(@as(usize, 80), sp.stdscr.?.width());

    // The termtype borrows from the bytes the screen owns.
    try testing.expect(sp.terminfo_bytes.len > 0);
    try testing.expect(@intFromPtr(term.names.ptr) >= @intFromPtr(sp.terminfo_bytes.ptr));
    try testing.expect(
        @intFromPtr(term.names.ptr) + term.names.len <=
            @intFromPtr(sp.terminfo_bytes.ptr) + sp.terminfo_bytes.len,
    );
}

var rip_hook_calls: usize = 0;
var rip_hook_args: [2]c_int = @splat(-1);

fn testRipHook(win: *Window, miny: c_int) callconv(.c) c_int {
    rip_hook_args[rip_hook_calls] = miny;
    rip_hook_calls += 1;
    var glyph = line.blankCell();
    glyph.chars[0] = 'R';
    win.setCell(0, 0, glyph) catch return -1;
    return 0;
}

test "setupScreen applies ripoffline entries and shrinks stdscr" {
    rip_hook_calls = 0;
    rip_hook_args = @splat(-1);
    try testing.expect(ripoffline(1, &testRipHook));
    try testing.expect(ripoffline(-1, &testRipHook));

    const sp = try setupScreen(testing.allocator, testing.io, xterm_env, .{});
    defer delscreen(sp);

    // One callback per line, at the top row and then the bottom row.
    try testing.expectEqual(@as(usize, 2), rip_hook_calls);
    try testing.expectEqual(@as(c_int, 0), rip_hook_args[0]);
    try testing.expectEqual(@as(c_int, 23), rip_hook_args[1]);

    // stdscr gives up both lines and moves below the top one.
    const stdscr = sp.stdscr.?;
    try testing.expectEqual(@as(usize, 22), stdscr.height());
    try testing.expectEqual(@as(usize, 80), stdscr.width());
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), stdscr.begy);

    // Two ripped windows joined the three screen windows.
    var count: usize = 0;
    var it = sp.windows;
    while (it) |w| : (it = w.next) count += 1;
    try testing.expectEqual(@as(usize, 5), count);

    // The registry is consumed: the next setup is full size again.
    const second = try setupScreen(testing.allocator, testing.io, xterm_env, .{});
    defer delscreen(second);
    try testing.expectEqual(@as(usize, 24), second.stdscr.?.height());
    try testing.expectEqual(@as(usize, 2), rip_hook_calls);
}

test "an unknown terminal returns the setup error" {
    try testing.expectError(
        error.NotFound,
        setupScreen(testing.allocator, testing.io, unknown_env, .{}),
    );
}

test "initscr installs the current screen and returns stdscr" {
    const stdscr = try initscr(testing.allocator, testing.io, xterm_env);
    defer if (currentScreen()) |sp| delscreen(sp);

    const sp = currentScreen() orelse return error.NoScreen;
    try testing.expectEqual(sp.stdscr.?, stdscr);
    try testing.expectEqual(@as(usize, 24), sp.lines);

    // A second call keeps the installed screen instead of replacing it.
    try testing.expectEqual(stdscr, try initscr(testing.allocator, testing.io, xterm_env));

    var buffer: [16]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try endwin(&writer, .{});
    try testing.expect(sp.exited);
}

test "refreshScreen emits stdscr changes and mirrors curscr" {
    const sp = try setupScreen(testing.allocator, testing.io, xterm_env, .{});
    defer delscreen(sp);
    const stdscr = sp.stdscr.?;

    try addch.waddnstr(stdscr, "Hi", -1);

    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var file_buffer: [1024]u8 = undefined;
    var file_writer = (std.Io.File{
        .handle = fds[1],
        .flags = .{ .nonblocking = false },
    }).writerStreaming(testing.io, &file_buffer);

    var state: update.State = .{};
    try refreshScreen(&file_writer.interface, sp, xterm_indices, .{}, &state);
    try file_writer.interface.flush();

    var output: [256]u8 = undefined;
    const count = try std.posix.read(fds[0], &output);
    try testing.expect(std.mem.indexOf(u8, output[0..count], "Hi") != null);

    // doupdate mirrored the emitted cells into curscr.
    try testing.expectEqual(@as(cell.wchar_t, 'H'), (try sp.curscr.?.getCell(0, 0)).chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 'i'), (try sp.curscr.?.getCell(0, 1)).chars[0]);
    try testing.expectEqual(line.NOCHANGE, sp.curscr.?.line[0].firstchar);
    try testing.expectEqual(line.NOCHANGE, sp.newscr.?.line[0].firstchar);
    try testing.expectEqual(line.NOCHANGE, stdscr.line[0].firstchar);
}

test "endwin on a pipe fd does not crash and marks exited" {
    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const sp = try setupScreen(testing.allocator, testing.io, xterm_env, .{
        .input_fd = fds[0],
        .output_fd = fds[1],
    });
    defer delscreen(sp);

    // A pipe has no line discipline, so nothing was saved.
    try testing.expectEqual(@as(?std.c.termios, null), sp.saved_termios);

    var enter_buffer: [16]u8 = undefined;
    var enter_writer = std.Io.Writer.fixed(&enter_buffer);
    try enterAltScreen(sp, &enter_writer, .{ .enter_ca_mode = "<SM>" });
    try testing.expect(sp.alt_screen_active);
    try testing.expectEqualStrings("<SM>", enter_writer.buffered());

    var buffer: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try endwinScreen(sp, &writer, .{ .exit_ca_mode = "<RM>" });

    try testing.expect(sp.exited);
    try testing.expect(!sp.alt_screen_active);
    try testing.expectEqualStrings("<RM>", writer.buffered());

    // A second endwin writes nothing.
    var second: [8]u8 = undefined;
    var second_writer = std.Io.Writer.fixed(&second);
    try endwinScreen(sp, &second_writer, .{ .exit_ca_mode = "<RM>" });
    try testing.expectEqual(@as(usize, 0), second_writer.buffered().len);
}

test "delscreen frees the terminfo entry and windows with zero leaks" {
    if (!try systemEntryExists(testing.allocator, "xterm")) return error.SkipZigTest;
    const sp = try setupScreen(testing.allocator, testing.io, xterm_env, .{});
    try testing.expect(sp.terminfo_bytes.len > 0);
    try testing.expect(sp.termtype != null);
    setCurrentScreen(sp);
    // The testing allocator fails this test on any leaked byte.
    delscreen(sp);
    try testing.expectEqual(@as(?*Screen, null), currentScreen());
}

test "screenSize prefers env, then the ioctl, then terminfo, then 80 by 24" {
    var term: tt.Termtype = .{};
    const no_env: setup.Env = .{ .pairs = &.{} };
    // An invalid descriptor cannot answer TIOCGWINSZ.
    try testing.expectEqual(
        resize.Size{ .lines = 24, .columns = 80 },
        screenSize(&term, -1, no_env, true, true),
    );

    term.numbers[fallback.caps.numbers.cols] = 100;
    term.numbers[fallback.caps.numbers.lines] = 40;
    try testing.expectEqual(
        resize.Size{ .lines = 40, .columns = 100 },
        screenSize(&term, -1, no_env, true, true),
    );

    // LINES/COLUMNS win over terminfo when use_env allows, per dimension.
    const sized: setup.Env = .{ .pairs = &.{
        .{ .name = "LINES", .value = "33" },
        .{ .name = "COLUMNS", .value = "111" },
    } };
    try testing.expectEqual(
        resize.Size{ .lines = 33, .columns = 111 },
        screenSize(&term, -1, sized, true, true),
    );
    try testing.expectEqual(
        resize.Size{ .lines = 40, .columns = 100 },
        screenSize(&term, -1, sized, false, true),
    );
    const lines_only: setup.Env = .{ .pairs = &.{.{ .name = "LINES", .value = "9" }} };
    try testing.expectEqual(
        resize.Size{ .lines = 9, .columns = 100 },
        screenSize(&term, -1, lines_only, true, true),
    );
}

extern "c" fn openpty(
    amaster: *c_int,
    aslave: *c_int,
    name: ?[*]u8,
    termp: ?*const std.c.termios,
    winp: ?*const std.c.winsize,
) c_int;

test "screenSize falls back to TIOCGWINSZ on a pty" {
    if (@import("builtin").os.tag == .linux) return error.SkipZigTest;

    var master: c_int = -1;
    var slave: c_int = -1;
    var want = std.c.winsize{ .row = 30, .col = 100, .xpixel = 0, .ypixel = 0 };
    try testing.expectEqual(@as(c_int, 0), openpty(&master, &slave, null, null, &want));
    defer _ = std.c.close(master);
    defer _ = std.c.close(slave);

    const term: tt.Termtype = .{};
    const no_env: setup.Env = .{ .pairs = &.{} };
    try testing.expectEqual(
        resize.Size{ .lines = 30, .columns = 100 },
        screenSize(&term, slave, no_env, true, true),
    );
    // use_tioctl(false) skips the kernel answer entirely.
    try testing.expectEqual(
        resize.Size{ .lines = 24, .columns = 80 },
        screenSize(&term, slave, no_env, true, false),
    );
}

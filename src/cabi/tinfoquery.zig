//! C ABI shims for the terminfo/termcap query and setup entry points:
//! setupterm, restartterm, set_curterm, del_curterm, exit_terminfo,
//! tgetent, tgetflag/tgetnum/tgetstr, tgoto, tputs, tiparm_s, tiscan_s,
//! unctrl and the is_cbreak/is_echo/is_nl/is_raw predicates.
//!
//! Every export carries the C signature from the system ncurses headers.
//! Terminal state lives on the current SCREEN (src/core/screen.zig), so:
//! - setupterm resolves a name through the merged src/tinfo/setup.zig and
//!   installs the entry into the current screen, taking over the compiled
//!   entry buffer so delscreen frees it;
//! - set_curterm/del_curterm swap and release that installed entry;
//! - tgetflag/tgetnum/tgetstr read it through the termcap naming of
//!   src/tinfo/termcap_shim.zig;
//! - tgetent resolves like setupterm, installing the entry when a screen is
//!   current and otherwise keeping it as the global termcap terminal, then
//!   builds a termcap-format entry string from the resulting Termtype;
//! - tputs and tgoto go through the merged src/tinfo/tputs.zig, and
//!   tiparm_s/tiscan_s through src/tinfo/tparm.zig;
//! - the is_* predicates read the SCREEN mode flags that raw/cbreak/echo/nl
//!   maintain, and unctrl follows the ncurses MKunctrl table with the
//!   SCREEN's legacy-coding level. core/visbuf.zig escapes bytes for trace
//!   output (`\n`, `\e`, `\^A`), a different representation from unctrl's
//!   termcap-style table (`^J`, `^[`, `^A`), so it is not reused.
//!
//! Known gaps against the C library, all from merged state this shim cannot
//! reach:
//! - C keeps a global `cur_term` independent of any SCREEN. This build keeps
//!   terminal state on a current SCREEN, and tgetent keeps its own screenless
//!   entry for the termcap lookups; setupterm without a SCREEN still fails,
//!   and set_curterm/del_curterm work on the installed entry.
//! - set_curterm returns a one-deep static copy of the previous entry; C
//!   returns the caller's still-allocated TERMINAL. The copy is overwritten by
//!   the next call, which is enough for the save/restore idiom.
//! - del_curterm cannot free a TERMINAL it does not recognize; it releases the
//!   screen-owned entry only.
//! - setupterm does not resize the screen (`_nc_get_screensize` runs in the
//!   merged lifecycle at screen creation) and captures termios only when the
//!   screen has none yet, so it never clobbers the shell mode endwin restores.
//! - `errret` follows ncurses: 1 found, 0 not found, -1 database or TERM
//!   error. The setupterm man page documents the same values.
//! - tgetent assumes termcap's 1024-byte caller buffer: an entry that does not
//!   fit is truncated at a capability boundary rather than overrunning it, and
//!   the found status is still reported, as C ncurses ignores the buffer
//!   entirely and returns setupterm's result.
//! - tgoto passes at most one byte of the BC (cursor-left) capability, the
//!   merged TgotoOptions limit.
//! - unctrl formats into one static buffer, so only the last result stays
//!   valid; the C table entries are permanent.
//! - tiparm_s/tiscan_s keep the `%P[A-Z]`/`%g[A-Z]` variables in one process
//!   state, reset when the current screen changes; C keeps them per TERMINAL.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const attr = @import("../core/attr.zig");
const data = @import("data.zig");
const lifecycle = @import("../core/lifecycle.zig");
const screen = @import("../core/screen.zig");
const db = @import("../tinfo/db.zig");
const parse = @import("../tinfo/parse.zig");
const setup = @import("../tinfo/setup.zig");
const tparm_core = @import("../tinfo/tparm.zig");
const termcap_shim = @import("../tinfo/termcap_shim.zig");
const termtype = @import("../tinfo/termtype.zig");
const tputs_core = @import("../tinfo/tputs.zig");
const termios = @import("../tty/termios.zig");

const Screen = screen.Screen;
const Termtype = termtype.Termtype;
const ERR = cabi.ERR;
const OK = cabi.OK;
const TRUE = cabi.TRUE;
const FALSE = cabi.FALSE;

const allocator = std.heap.c_allocator;

/// C `TERMINAL`. The merged tree has no separate terminal object: the
/// description is the Termtype installed on the SCREEN, so a handle is a
/// pointer to one of those values.
pub const TERMINAL = Termtype;

/// C `int (*)(int)`, the output callback of tputs.
const Outc = *const fn (c_int) callconv(.c) c_int;

/// C errret values from curses.priv.h.
const TGETENT_YES: c_int = 1;
const TGETENT_NO: c_int = 0;
const TGETENT_ERR: c_int = -1;

/// Termcap's conventional caller buffer size: tgetent has no length
/// argument, so entries longer than this cannot be copied safely.
const TERMCAP_BUFFER_SIZE: usize = 1024;

/// Matches the 1024-byte limit tgetstr uses when copying into `area`.
const TGETSTR_AREA_LIMIT: usize = 1024;

fn processIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn span(str: ?[*:0]const u8) ?[]const u8 {
    const text = str orelse return null;
    return std.mem.span(text);
}

/// A borrowed NUL-terminated terminfo string as C's `char *`.
fn borrowedCString(bytes: []const u8) [*:0]u8 {
    return @ptrCast(@constCast(bytes.ptr));
}

/// C termcap's global terminal state. C keeps `cur_term` outside any SCREEN:
/// tgetent's setupterm call sets it and tgetflag/tgetnum/tgetstr/tgoto/tputs
/// read it until the next tgetent. This build stores the entry of the last
/// screenless tgetent here, in an arena reset on each call, so capability
/// pointers stay valid only until the next tgetent, like termcap's static
/// buffer.
var termcap_arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
var termcap_term: ?Termtype = null;

/// Drop the screenless termcap terminal. tgetent replaces it on the next
/// call; tests clear it to return to the no-terminal state.
fn clearTermcapTerm() void {
    _ = termcap_arena.reset(.free_all);
    termcap_term = null;
}

fn currentTerm() ?*Termtype {
    if (lifecycle.currentScreen()) |sp| {
        if (sp.termtype) |*value| return value;
    }
    if (termcap_term) |*value| return value;
    return null;
}

fn outputFd() std.posix.fd_t {
    const sp = lifecycle.currentScreen() orelse return std.posix.STDOUT_FILENO;
    return sp.output_fd;
}

fn writeBytes(fd: std.posix.fd_t, bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const count = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (count <= 0) return;
        written += @intCast(count);
    }
}

fn sleepMs(ms: u32) void {
    std.Io.sleep(processIo(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

// ---------------------------------------------------------------------------
// Environment and capability helpers
// ---------------------------------------------------------------------------

/// Storage for the environment pairs handed to the terminfo search.
var env_pairs: [4]db.Var = undefined;

/// The variables the terminfo search list reads, through libc getenv.
fn environment() db.Env {
    const names = [_][*:0]const u8{ "TERM", "TERMINFO", "TERMINFO_DIRS", "HOME" };
    var count: usize = 0;
    for (names) |name| {
        const value = std.c.getenv(name) orelse continue;
        env_pairs[count] = .{
            .name = std.mem.span(name),
            .value = std.mem.span(value),
        };
        count += 1;
    }
    return .{ .pairs = env_pairs[0..count] };
}

fn capIndex(comptime name: []const u8, comptime kind: parse.CapKind) ?usize {
    @setEvalBranchQuota(100_000);
    const cap = comptime parse.lookupCap(name) orelse return null;
    if (cap.kind != kind) {
        @compileError("capability '" ++ name ++ "' is not a " ++ @tagName(kind));
    }
    return cap.index;
}

fn stringCap(term: *const Termtype, comptime name: []const u8) ?[]const u8 {
    const index = comptime capIndex(name, .string) orelse return null;
    return term.stringBytes(index);
}

fn numberCap(term: *const Termtype, comptime name: []const u8) i32 {
    const index = comptime capIndex(name, .number) orelse return termtype.ABSENT_NUMERIC;
    return term.numbers[index];
}

fn booleanCap(term: *const Termtype, comptime name: []const u8) bool {
    const index = comptime capIndex(name, .boolean) orelse return false;
    return term.booleans[index].isTrue();
}

fn currentString(comptime name: []const u8) ?[]const u8 {
    const term = currentTerm() orelse return null;
    return stringCap(term, name);
}

fn baudRate() u32 {
    const sp = lifecycle.currentScreen() orelse return 9600;
    const saved = sp.saved_termios orelse return 9600;
    const speed = speedValue(cfgetospeed(&saved));
    if (speed <= 0) return 9600;
    return @intCast(speed);
}

fn speedValue(speed: std.c.speed_t) c_int {
    return switch (@typeInfo(std.c.speed_t)) {
        .@"enum" => @intCast(@backingInt(speed)),
        else => @intCast(speed),
    };
}

extern "c" fn cfgetospeed(termios_p: *const std.c.termios) std.c.speed_t;

/// The terminal's padding byte, like C `_pad_char`: only a nonzero value is
/// used as padding; anything else naps instead.
fn padByte() ?u8 {
    const cap = currentString("pad") orelse return null;
    if (cap.len == 0 or cap[0] == 0) return null;
    return cap[0];
}

fn delaySink(_: ?*anyopaque, ms: u32) void {
    sleepMs(ms);
}

// ---------------------------------------------------------------------------
// Entry capture and installation
// ---------------------------------------------------------------------------

/// Allocator wrapper that records live allocations around setupTerm.
///
/// setupTerm frees every scratch allocation before returning, so after a
/// successful call the only live buffer is the compiled entry the Termtype
/// borrows. Recording it lets the SCREEN take ownership and free it later.
const EntryCapture = struct {
    child: std.mem.Allocator,
    live: [8]?Live = @splat(null),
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
        for (&self.live) |*slot| {
            if (slot.*) |entry| {
                slot.* = null;
                return entry.memory;
            }
        }
        return null;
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

/// Replace the screen's terminal description. The old entry buffer is freed
/// after its Termtype is dropped, so no slice outlives its storage.
fn installTerm(sp: *Screen, term: Termtype, entry_bytes: ?[]u8) void {
    sp.termtype = null;
    if (sp.terminfo_bytes.len != 0) {
        sp.allocator.free(sp.terminfo_bytes);
        sp.terminfo_bytes = &.{};
    }
    sp.terminfo_bytes = entry_bytes orelse &.{};
    sp.termtype = term;
}

const LoadResult = enum {
    ok,
    /// TERM is unset or empty.
    not_set,
    /// The name is malformed and cannot be looked up.
    invalid_name,
    /// The name is past MAX_NAME_SIZE.
    name_too_long,
    /// Neither the database nor the fallback table has the name.
    not_found,
    out_of_memory,
};

/// Resolve `name` (or TERM) and install it on `sp`.
fn loadTerm(sp: *Screen, name: ?[]const u8) LoadResult {
    var capture: EntryCapture = .{ .child = sp.allocator };
    const term = setup.setupTerm(
        capture.allocator(),
        processIo(),
        environment(),
        name,
    ) catch |err| {
        capture.release();
        return switch (err) {
            error.TermNotSet => .not_set,
            error.InvalidName => .invalid_name,
            error.NameTooLong => .name_too_long,
            error.NotFound => .not_found,
            error.OutOfMemory => .out_of_memory,
        };
    };
    const entry_bytes = capture.take() catch return .out_of_memory;
    installTerm(sp, term, entry_bytes);
    return .ok;
}

fn errretValue(result: LoadResult) c_int {
    return switch (result) {
        .ok => TGETENT_YES,
        .invalid_name, .not_found => TGETENT_NO,
        .not_set, .name_too_long, .out_of_memory => TGETENT_ERR,
    };
}

fn isatty(fd: std.posix.fd_t) bool {
    return std.c.isatty(fd) != 0;
}

/// C setupterm's descriptor rule: output sent to a redirected stdout goes to
/// stderr instead, so screen updates still reach the terminal.
fn outputDescriptor(filedes: std.posix.fd_t) std.posix.fd_t {
    if (filedes == std.posix.STDOUT_FILENO and !isatty(filedes)) {
        return std.posix.STDERR_FILENO;
    }
    return filedes;
}

// ---------------------------------------------------------------------------
// Setup and terminal switching
// ---------------------------------------------------------------------------

/// C setupterm: resolve the terminal and make it current.
export fn setupterm(tname: ?[*:0]const u8, Filedes: c_int, errret: ?*c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        if (errret) |out| out.* = TGETENT_ERR;
        return ERR;
    };
    const fd = outputDescriptor(@intCast(Filedes));
    const name: ?[]const u8 = if (tname) |text| std.mem.span(text) else null;

    const result = loadTerm(sp, name);
    if (errret) |out| out.* = errretValue(result);
    if (result != .ok) return ERR;

    sp.output_fd = fd;
    // C runs def_shell_mode/def_prog_mode/baudrate when the descriptor is a
    // tty. Only fill empty slots: after initscr the shell mode is the state
    // endwin must restore, and the terminal is already in cbreak mode.
    if (isatty(fd)) {
        if (termios.save(fd)) |saved| {
            if (sp.saved_termios == null) sp.saved_termios = saved.original;
            if (sp.prog_tty == null) sp.prog_tty = saved.current;
        } else |_| {}
    }
    // Republish the capability variables and termcap globals from the entry
    // just installed (C refreshes PC, UP, BC and ospeed here too).
    data.publishTerm(sp);
    return OK;
}

/// C restartterm: re-read the entry and reapply the screen's input modes.
export fn restartterm(termp: ?[*:0]const u8, filenum: c_int, errret: ?*c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse {
        if (errret) |out| out.* = TGETENT_ERR;
        return ERR;
    };
    const saved_flags = .{
        .echo = sp.echo,
        .cbreak = sp.cbreak,
        .raw = sp.raw,
        .nl = sp.nl,
    };
    if (setupterm(termp, filenum, errret) == ERR) return ERR;

    // C saves the SCREEN tty flags across setupterm and reapplies them. The
    // merged flags live on the SCREEN and setupterm does not touch them, but
    // restoring them keeps the contract explicit.
    sp.echo = saved_flags.echo;
    sp.cbreak = saved_flags.cbreak;
    sp.raw = saved_flags.raw;
    sp.nl = saved_flags.nl;
    _ = reset_prog_mode();
    // setupterm already published; re-read ospeed after the mode reset, as C's
    // restartterm re-runs baudrate.
    data.publishTerm(sp);
    return OK;
}

/// reset_prog_mode lives in cabi/termstate.zig; restartterm re-runs it as C
/// does, ignoring its result like the C caller.
extern fn reset_prog_mode() c_int;

/// One-deep storage for the entry set_curterm returns, like the static result
/// buffers elsewhere in this shim.
var saved_term: Termtype = .{};
var saved_term_valid: bool = false;

/// C set_curterm: install `term` on the current screen and return the
/// previous one. The previous value stays valid until the next call.
export fn set_curterm(term: ?*TERMINAL) callconv(.c) ?*TERMINAL {
    const sp = lifecycle.currentScreen() orelse return null;
    // Read the incoming value before overwriting the saved slot: `term` may
    // point at that slot from an earlier call.
    const incoming: ?Termtype = if (term) |value| value.* else null;
    if (sp.termtype) |previous| {
        saved_term = previous;
        saved_term_valid = true;
    } else {
        saved_term_valid = false;
    }
    sp.termtype = incoming;
    data.publishTerm(sp);
    return if (saved_term_valid) &saved_term else null;
}

/// Free the entry buffer the screen owns and detach its Termtype.
fn releaseInstalledTerm(sp: *Screen) void {
    sp.termtype = null;
    if (sp.terminfo_bytes.len != 0) {
        sp.allocator.free(sp.terminfo_bytes);
        sp.terminfo_bytes = &.{};
    }
}

/// C del_curterm: release a terminal description. The screen owns the entry
/// bytes, so only a handle naming the installed entry (or the saved previous
/// one) releases them; foreign handles are left alone and still report OK.
export fn del_curterm(term: ?*TERMINAL) callconv(.c) c_int {
    const handle = term orelse return ERR;
    const sp = lifecycle.currentScreen() orelse return ERR;

    const installed = if (sp.termtype) |*value|
        @intFromPtr(value) == @intFromPtr(handle)
    else
        false;
    const saved = saved_term_valid and @intFromPtr(&saved_term) == @intFromPtr(handle);
    if (!installed and !saved) return OK;

    if (installed) releaseInstalledTerm(sp);
    if (saved) saved_term_valid = false;
    return OK;
}

/// C exit_terminfo: drop the current terminal state and exit. There is no
/// leak-checker hook in this build, so the entry release is the cleanup.
export fn exit_terminfo(code: c_int) callconv(.c) noreturn {
    if (lifecycle.currentScreen()) |sp| releaseInstalledTerm(sp);
    std.process.exit(@truncate(@as(c_uint, @bitCast(code))));
}

// ---------------------------------------------------------------------------
// tty mode predicates
// ---------------------------------------------------------------------------

/// C is_TEST: -1 without a screen, otherwise the flag as 1 or 0.
fn modeTest(value: bool) c_int {
    return if (value) TRUE else FALSE;
}

export fn is_cbreak() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    return modeTest(sp.cbreak);
}

export fn is_echo() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    return modeTest(sp.echo);
}

export fn is_nl() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    return modeTest(sp.nl);
}

export fn is_raw() callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    return modeTest(sp.raw);
}

// ---------------------------------------------------------------------------
// Termcap compatibility
// ---------------------------------------------------------------------------

fn termcapOfCurrent() ?termcap_shim.Termcap {
    const term = currentTerm() orelse return null;
    return termcap_shim.Termcap.initStandard(term);
}

/// C ValidCap: both of the first two bytes must be present. Termcap codes
/// are two characters; longer ids never match the standard table.
fn validCap(id: []const u8) bool {
    return id.len >= 2 and id[0] != 0 and id[1] != 0;
}

/// C tgetflag: boolean capability as 1 or 0.
export fn tgetflag(id: ?[*:0]const u8) callconv(.c) c_int {
    const name = span(id) orelse return FALSE;
    if (!validCap(name)) return FALSE;
    const tc = termcapOfCurrent() orelse return FALSE;
    const value = tc.flag(name) orelse return FALSE;
    return if (value) TRUE else FALSE;
}

/// C tgetnum: numeric capability, or -1 when unknown or absent.
export fn tgetnum(id: ?[*:0]const u8) callconv(.c) c_int {
    const name = span(id) orelse return -1;
    if (!validCap(name)) return -1;
    const tc = termcapOfCurrent() orelse return -1;
    return tc.number(name) orelse -1;
}

/// C tgetstr: string capability. With `area` non-null the value is copied
/// into the caller's buffer (1024-byte limit) and `area` advances past it.
export fn tgetstr(id: ?[*:0]const u8, area: ?*?[*]u8) callconv(.c) ?[*:0]u8 {
    const name = span(id) orelse return null;
    if (!validCap(name)) return null;
    const tc = termcapOfCurrent() orelse return null;
    const value = tc.string(name) orelse return null;

    if (area) |out| {
        if (out.*) |destination| {
            const length = @min(value.len, TGETSTR_AREA_LIMIT - 1);
            @memcpy(destination[0..length], value[0..length]);
            destination[length] = 0;
            out.* = destination + length + 1;
            return @ptrCast(destination);
        }
    }
    return borrowedCString(value);
}

/// Write one capability string in termcap escape notation.
fn writeTermcapString(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    for (value) |byte| {
        switch (byte) {
            '\\' => try writer.writeAll("\\\\"),
            ':' => try writer.writeAll("\\072"),
            '^' => try writer.writeAll("\\136"),
            '\x1b' => try writer.writeAll("\\E"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            '\x08' => try writer.writeAll("\\b"),
            '\x0c' => try writer.writeAll("\\f"),
            else => {
                if (byte < 0x20) {
                    try writer.writeByte('^');
                    try writer.writeByte(byte + 0x40);
                } else if (byte == 0x7f) {
                    try writer.writeAll("^?");
                } else if (byte >= 0x80) {
                    try writer.print("\\{o:0>3}", .{byte});
                } else {
                    try writer.writeByte(byte);
                }
            },
        }
    }
}

/// Whether a later binding for the same termcap code and kind makes this row
/// redundant. Lookups take the last match, so only the last row is emitted.
fn hasLaterBinding(position: usize, binding: termcap_shim.Binding) bool {
    const bindings = termcap_shim.standard_bindings;
    for (bindings[position + 1 ..]) |later| {
        if (later.kind == binding.kind and std.mem.eql(u8, later.termcap, binding.termcap)) {
            return true;
        }
    }
    return false;
}

/// Build a termcap entry from `term`: booleans that are on, numbers that are
/// valid and string values, each terminated by ':'.
fn writeTermcapEntry(writer: *std.Io.Writer, term: *const Termtype) std.Io.Writer.Error!void {
    for (termcap_shim.standard_bindings, 0..) |binding, position| {
        if (hasLaterBinding(position, binding)) continue;
        switch (binding.kind) {
            .boolean => {
                if (!term.booleans[binding.index].isTrue()) continue;
                try writer.writeAll(binding.termcap);
                try writer.writeByte(':');
            },
            .number => {
                const value = term.numbers[binding.index];
                if (value < 0) continue;
                try writer.print("{s}#{d}:", .{ binding.termcap, value });
            },
            .string => {
                const value = term.strings[binding.index].bytes() orelse continue;
                try writer.writeAll(binding.termcap);
                try writer.writeByte('=');
                try writeTermcapString(writer, value);
                try writer.writeByte(':');
            },
        }
    }
}

/// Copy the serialized entry into the caller's buffer. A null buffer only
/// reports whether the entry exists, like GNU termcap.
///
/// tgetent has no length argument, so the caller's buffer is assumed to be
/// termcap's conventional 1024 bytes. An entry that does not fit is cut at
/// the last complete capability instead of overrunning the buffer; the
/// return still reports that the terminal was found, matching C ncurses,
/// which ignores `bufp` entirely and returns setupterm's result.
fn writeTermcapBuffer(bufp: ?[*]u8, term: *const Termtype) c_int {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeTermcapEntry(&out.writer, term) catch return TGETENT_ERR;
    const text = out.written();

    const target = bufp orelse return TGETENT_YES;
    const room = TERMCAP_BUFFER_SIZE - 1;
    var length = text.len;
    if (length > room) {
        // Keep whole capabilities: every one ends with ':'.
        length = std.mem.lastIndexOfScalar(u8, text[0..room], ':') orelse 0;
        if (length != 0) length += 1;
    }
    @memcpy(target[0..length], text[0..length]);
    target[length] = 0;
    return TGETENT_YES;
}

/// Whether a terminfo name list contains `requested` as one of its aliases,
/// like C `_nc_name_match(names, name, "|")`.
fn namesContain(names: []const u8, requested: []const u8) bool {
    var aliases = std.mem.splitScalar(u8, names, '|');
    while (aliases.next()) |alias| {
        if (std.mem.eql(u8, alias, requested)) return true;
    }
    return false;
}

/// C tgetent: resolve the terminal (installing it when a screen is current)
/// and fill `bufp` with its termcap description.
export fn tgetent(bufp: ?[*]u8, name: ?[*:0]const u8) callconv(.c) c_int {
    const requested: ?[]const u8 = if (name) |text| std.mem.span(text) else null;

    if (lifecycle.currentScreen()) |sp| {
        // C passes reuse=TRUE: a name that already matches the installed
        // entry skips the database read.
        const wanted = requested orelse (environment().get("TERM") orelse "");
        if (sp.termtype) |*term| {
            if (wanted.len != 0 and namesContain(term.names, wanted)) {
                return writeTermcapBuffer(bufp, term);
            }
        }
        const result = loadTerm(sp, requested);
        if (result != .ok) {
            return switch (result) {
                .not_found, .invalid_name => TGETENT_NO,
                else => TGETENT_ERR,
            };
        }
        const term = if (sp.termtype) |*value| value else return TGETENT_NO;
        return writeTermcapBuffer(bufp, term);
    }

    // No screen to install into: resolve into the termcap arena and keep the
    // entry current for tgetflag/tgetnum/tgetstr, as C's setupterm call keeps
    // cur_term. The next call invalidates the previous entry.
    _ = termcap_arena.reset(.retain_capacity);
    termcap_term = null;
    const term = setup.setupTerm(termcap_arena.allocator(), processIo(), environment(), requested) catch |err| {
        return switch (err) {
            error.NotFound, error.InvalidName => TGETENT_NO,
            else => TGETENT_ERR,
        };
    };
    termcap_term = term;
    return writeTermcapBuffer(bufp, &term);
}

// ---------------------------------------------------------------------------
// tgoto and tputs
// ---------------------------------------------------------------------------

/// Static result buffer, like C tgoto's static result.
var tgoto_buffer: [1024]u8 = undefined;

/// C tgoto: cursor addressing through the merged tputs tgoto logic.
export fn tgoto(cap: ?[*:0]const u8, x: c_int, y: c_int) callconv(.c) ?[*:0]u8 {
    const text = span(cap) orelse return null;

    // C sets BC to cursor_left when it is not plain backspace.
    const backspace: ?u8 = if (currentString("cub1")) |left|
        (if (std.mem.eql(u8, left, "\x08") or left.len == 0) null else left[0])
    else
        null;

    var writer = std.Io.Writer.fixed(&tgoto_buffer);
    tputs_core.tgoto(&writer, text, x, y, .{ .backspace = backspace }) catch return null;
    const used = writer.buffered().len;
    if (used >= tgoto_buffer.len) return null;
    tgoto_buffer[used] = 0;
    return tgoto_buffer[0..used :0].ptr;
}

/// C normal_delay: padding is on unless xon_xoff is set and the line is at
/// least as fast as padding_baud_rate. An absent rate reads as -1 in C, which
/// makes the comparison true.
fn normalDelay(term: *const Termtype) bool {
    if (booleanCap(term, "xon_xoff")) return false;
    const limit = numberCap(term, "padding_baud_rate");
    return @as(i64, baudRate()) >= @as(i64, limit);
}

/// C always_delay: pointer identity with the bell or flash capability.
fn alwaysDelay(text: []const u8) bool {
    if (currentString("bel")) |bel| {
        if (text.ptr == bel.ptr) return true;
    }
    if (currentString("flash")) |flash| {
        if (text.ptr == flash.ptr) return true;
    }
    return false;
}

fn tputsOptions(text: []const u8, affcnt: c_int) tputs_core.Options {
    const term = currentTerm();
    return .{
        .affcnt = affcnt,
        .pad_char = padByte(),
        .baud_rate = baudRate(),
        // C only enables delays when a terminal is set up.
        .padding = if (term) |value| normalDelay(value) else false,
        .always_delay = alwaysDelay(text),
        .delay_sink = delaySink,
    };
}

/// C tputs: emit a capability with padding through the merged tputs. Bytes go
/// to `outc` when given, otherwise to the screen's output descriptor.
export fn tputs(string: ?[*:0]const u8, affcnt: c_int, outc: ?Outc) callconv(.c) c_int {
    const text = span(string) orelse return ERR;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    tputs_core.tputs(&out.writer, text, tputsOptions(text, affcnt)) catch return ERR;

    const bytes = out.written();
    if (outc) |sink| {
        for (bytes) |byte| _ = sink(byte);
    } else {
        writeBytes(outputFd(), bytes);
    }
    return OK;
}

// ---------------------------------------------------------------------------
// Parameter analysis: tiscan_s and tiparm_s
// ---------------------------------------------------------------------------

/// Port of `_nc_tparm_analyze`'s result.
const Scan = struct {
    /// Coarse parameter count, capped at 2 (C's `number`).
    num_parsed: usize,
    /// Highest `%pN` referenced (C's `*popcount`).
    num_popped: usize,
    /// max of the two, capped at NUM_PARM: how many varargs are read.
    num_actual: usize,
    /// Bit set for each parameter that `%l`/`%s` reads as a char *.
    tparm_type: u32,
    string_param: [tparm_core.max_params]bool,
};

/// Consume a printf-style format after '%' exactly like C parse_format: flags,
/// width, precision and then the conversion character (or whatever stopped
/// the scan). Returns the number of bytes consumed.
fn scanFormatLength(input: []const u8) usize {
    var i: usize = 0;
    var allow_minus = false;
    while (i < input.len) {
        switch (input[i]) {
            'c', 'd', 'o', 'x', 'X', 's' => return i,
            '.', '#', ' ' => i += 1,
            ':' => {
                allow_minus = true;
                i += 1;
            },
            '-' => {
                if (!allow_minus) return i;
                i += 1;
            },
            '0'...'9' => i += 1,
            else => return i,
        }
    }
    return i;
}

fn scanBump(number: *i32, level: i32) void {
    if (level < 0 and number.* < 2) number.* += 1;
}

/// Port of `_nc_tparm_analyze`: walk the format tracking stack effect, the
/// last parameter popped and which parameters are string-valued.
fn scanFormat(format: []const u8) Scan {
    var lastpop: i32 = -1;
    var number: i32 = 0;
    var level: i32 = -1;
    var popped: i32 = 0;
    var is_string: [tparm_core.max_params]bool = @splat(false);

    var i: usize = 0;
    while (i < format.len) {
        if (format[i] == '%') {
            i += 1;
            i += scanFormatLength(format[i..]);
            if (i >= format.len) break;
            switch (format[i]) {
                'd', 'o', 'x', 'X', 'c' => {
                    if (lastpop <= 0) scanBump(&number, level);
                    level -= 1;
                    lastpop = -1;
                },
                'l', 's' => {
                    if (lastpop > 0) {
                        level -= 1;
                        is_string[@intCast(lastpop - 1)] = true;
                    }
                    scanBump(&number, level);
                },
                'p' => {
                    i += 1;
                    if (i < format.len) {
                        const n: i32 = @as(i32, format[i]) - '0';
                        if (n >= 0 and n <= tparm_core.max_params) {
                            level += 1;
                            lastpop = n;
                            if (n > popped) popped = n;
                        }
                    }
                },
                'P' => i += 1,
                'g' => {
                    level += 1;
                    i += 1;
                },
                '\'' => {
                    level += 1;
                    i += 2;
                    lastpop = -1;
                },
                '{' => {
                    level += 1;
                    i += 1;
                    while (i < format.len and format[i] >= '0' and format[i] <= '9') i += 1;
                },
                '+', '-', '*', '/', 'm', 'A', 'O', '&', '|', '^', '=', '<', '>' => {
                    scanBump(&number, level);
                    level -= 1;
                    lastpop = -1;
                },
                '!', '~' => {
                    scanBump(&number, level);
                    lastpop = -1;
                },
                else => {},
            }
        }
        i += 1;
    }

    const parsed: usize = @intCast(@min(number, tparm_core.max_params));
    const pop: usize = @intCast(@min(popped, tparm_core.max_params));
    const actual = @max(parsed, pop);
    var mask: u32 = 0;
    for (0..actual) |n| {
        if (is_string[n]) mask |= @as(u32, 1) << @intCast(n);
    }
    return .{
        .num_parsed = parsed,
        .num_popped = pop,
        .num_actual = actual,
        .tparm_type = mask,
        .string_param = is_string,
    };
}

/// C tiscan_s: report how tiparm_s would read a format. OK on success, ERR for
/// a null format or output pointer.
export fn tiscan_s(num_expected: ?*c_int, tparm_type: ?*c_int, format: ?[*:0]const u8) callconv(.c) c_int {
    const expected_out = num_expected orelse return ERR;
    const type_out = tparm_type orelse return ERR;
    const fmt = span(format) orelse return ERR;

    const scan = scanFormat(fmt);
    expected_out.* = @intCast(scan.num_actual);
    type_out.* = @intCast(scan.tparm_type);
    return OK;
}

/// Static result buffer, like C's tparm output buffer.
var tiparm_buffer: [1024]u8 = undefined;

/// `%P[A-Z]`/`%g[A-Z]` variables for the current terminal. C keeps them on
/// TERMINAL; here one state serves the current screen and resets on switch.
var tiparm_state: tparm_core.State = .{};
var tiparm_state_screen: ?*Screen = null;

fn stateForCurrent() *tparm_core.State {
    const sp = lifecycle.currentScreen();
    if (sp != tiparm_state_screen) {
        tiparm_state = .{};
        tiparm_state_screen = sp;
    }
    return &tiparm_state;
}

/// C tiparm_s: expand `format` only when the caller's expected parameter
/// count and string mask match the analyzed format. The varargs are read as
/// char * for string parameters and int otherwise.
export fn tiparm_s(expected: c_int, mask: c_int, format: ?[*:0]const u8, ...) callconv(.c) ?[*:0]u8 {
    if (expected < 0 or expected > tparm_core.max_params) return null;
    if (mask < 0 or mask >= 7) return null;
    const fmt = span(format) orelse return null;
    const scan = scanFormat(fmt);
    if (scan.tparm_type != @as(u32, @intCast(mask)) or
        scan.num_actual != @as(usize, @intCast(expected)))
    {
        return null;
    }

    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    var values: [tparm_core.max_params]tparm_core.Value = @splat(.{ .number = 0 });
    for (0..@intCast(expected)) |index| {
        if (scan.string_param[index]) {
            const text = @cVaArg(&ap, ?[*:0]const u8);
            values[index] = .{ .string = if (text) |value| std.mem.span(value) else "" };
        } else {
            values[index] = .{ .number = @cVaArg(&ap, c_int) };
        }
    }

    var writer = std.Io.Writer.fixed(&tiparm_buffer);
    tparm_core.expandWithState(stateForCurrent(), &writer, fmt, values[0..@intCast(expected)]) catch
        return null;
    const used = writer.buffered().len;
    if (used >= tiparm_buffer.len) return null;
    tiparm_buffer[used] = 0;
    return tiparm_buffer[0..used :0].ptr;
}

// ---------------------------------------------------------------------------
// unctrl
// ---------------------------------------------------------------------------

/// Static result, valid until the next unctrl call.
var unctrl_buffer: [4]u8 = undefined;

/// The C unctrl table for one byte: "^X" controls, "^?" DEL, "~X" for
/// 128-159, "~?" for 255 and "M-X" for the rest of the upper half.
fn unctrlTable(buffer: *[4]u8, byte: u8) []const u8 {
    if (byte < 32) {
        buffer[0] = '^';
        buffer[1] = byte + 64;
        return buffer[0..2];
    }
    if (byte == 127) {
        buffer[0] = '^';
        buffer[1] = '?';
        return buffer[0..2];
    }
    if (byte < 128) {
        buffer[0] = byte;
        return buffer[0..1];
    }
    if (byte < 160) {
        buffer[0] = '~';
        buffer[1] = byte - 64;
        return buffer[0..2];
    }
    if (byte == 255) {
        buffer[0] = '~';
        buffer[1] = '?';
        return buffer[0..2];
    }
    buffer[0] = 'M';
    buffer[1] = '-';
    buffer[2] = byte - 128;
    return buffer[0..3];
}

/// C unctrl through safe_unctrl: the printable expansion of a cell's character,
/// honoring the screen's legacy-coding level for the upper half.
export fn unctrl(ch: cabi.chtype) callconv(.c) ?[*:0]const u8 {
    const byte = attr.CharOf(ch);
    const sp = lifecycle.currentScreen();
    const legacy: i32 = if (sp) |value| value.legacy_coding else 0;

    // With legacy coding the upper half is returned as the raw byte. C uses
    // isprint(), which this fixed C-locale check approximates.
    if (legacy > 1 and byte >= 128 and byte < 160) {
        unctrl_buffer[0] = byte;
        unctrl_buffer[1] = 0;
        return unctrl_buffer[0..1 :0].ptr;
    }
    if (byte >= 160 and (legacy > 0 or (legacy == 0 and std.ascii.isPrint(byte)))) {
        unctrl_buffer[0] = byte;
        unctrl_buffer[1] = 0;
        return unctrl_buffer[0..1 :0].ptr;
    }

    const text = unctrlTable(&unctrl_buffer, byte);
    unctrl_buffer[text.len] = 0;
    return unctrl_buffer[0..text.len :0].ptr;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testScreen(names: []const u8) !*Screen {
    const sp = try screen.newterm(testing.allocator, 4, 6);
    sp.termtype = .{ .names = names };
    lifecycle.setCurrentScreen(sp);
    return sp;
}

fn releaseTestScreen(sp: *Screen) void {
    lifecycle.setCurrentScreen(null);
    screen.delscreen(sp);
}

fn testCapIndex(comptime name: []const u8, comptime kind: parse.CapKind) usize {
    return comptime capIndex(name, kind) orelse @compileError("missing capability " ++ name);
}

test "is_cbreak, is_echo, is_nl and is_raw read the screen flags" {
    lifecycle.setCurrentScreen(null);
    try testing.expectEqual(@as(c_int, ERR), is_cbreak());
    try testing.expectEqual(@as(c_int, ERR), is_echo());
    try testing.expectEqual(@as(c_int, ERR), is_nl());
    try testing.expectEqual(@as(c_int, ERR), is_raw());

    const sp = try testScreen("mode-term");
    defer releaseTestScreen(sp);

    // New screens default to nl and echo on.
    try testing.expectEqual(@as(c_int, FALSE), is_cbreak());
    try testing.expectEqual(@as(c_int, TRUE), is_echo());
    try testing.expectEqual(@as(c_int, TRUE), is_nl());
    try testing.expectEqual(@as(c_int, FALSE), is_raw());

    sp.cbreak = true;
    sp.raw = true;
    sp.echo = false;
    sp.nl = false;
    try testing.expectEqual(@as(c_int, TRUE), is_cbreak());
    try testing.expectEqual(@as(c_int, TRUE), is_raw());
    try testing.expectEqual(@as(c_int, FALSE), is_echo());
    try testing.expectEqual(@as(c_int, FALSE), is_nl());
}

test "termcap typed lookups follow the C conventions" {
    lifecycle.setCurrentScreen(null);
    clearTermcapTerm();
    try testing.expectEqual(@as(c_int, 0), tgetflag("am"));
    try testing.expectEqual(@as(c_int, -1), tgetnum("co"));
    try testing.expectEqual(@as(?[*:0]u8, null), tgetstr("cm", null));

    const sp = try testScreen("tc-term");
    defer releaseTestScreen(sp);
    const term = &sp.termtype.?;
    term.booleans[testCapIndex("am", .boolean)] = .on;
    term.booleans[testCapIndex("bw", .boolean)] = .off;
    term.numbers[testCapIndex("cols", .number)] = 132;
    term.strings[testCapIndex("cup", .string)] = .{ .value = "\x1b[%i%p1%d;%p2%dH" };

    try testing.expectEqual(@as(c_int, 1), tgetflag("am"));
    try testing.expectEqual(@as(c_int, 0), tgetflag("bw"));
    try testing.expectEqual(@as(c_int, 0), tgetflag("zz"));
    // A one-character id is rejected by ValidCap.
    try testing.expectEqual(@as(c_int, 0), tgetflag("a"));

    try testing.expectEqual(@as(c_int, 132), tgetnum("co"));
    try testing.expectEqual(@as(c_int, -1), tgetnum("li"));
    try testing.expectEqual(@as(c_int, -1), tgetnum("am"));

    try testing.expectEqualStrings("\x1b[%i%p1%d;%p2%dH", std.mem.span(tgetstr("cm", null).?));
    try testing.expectEqual(@as(?[*:0]u8, null), tgetstr("cl", null));

    // With area, the value is copied and the pointer advances.
    var area: [64]u8 = undefined;
    var cursor: ?[*]u8 = &area;
    const copied = tgetstr("cm", &cursor).?;
    try testing.expectEqualStrings("\x1b[%i%p1%d;%p2%dH", std.mem.span(copied));
    try testing.expectEqual(@as(usize, 1 + "\x1b[%i%p1%d;%p2%dH".len), @intFromPtr(cursor.?) - @intFromPtr(&area));
}

test "tgoto expands the current cup capability" {
    const sp = try testScreen("goto-term");
    defer releaseTestScreen(sp);
    sp.termtype.?.strings[testCapIndex("cup", .string)] = .{ .value = "\x1b[%i%p1%d;%p2%dH" };

    const result = tgoto("\x1b[%i%p1%d;%p2%dH", 10, 5).?;
    try testing.expectEqualStrings("\x1b[6;11H", std.mem.span(result));

    // Termcap-style strings take the local formatter.
    try testing.expectEqualStrings("<5>", std.mem.span(tgoto("<%d>", 10, 5).?));
    try testing.expectEqual(@as(?[*:0]u8, null), tgoto(null, 0, 0));
}

var captured_output: [64]u8 = undefined;
var captured_len: usize = 0;

fn captureByte(byte: c_int) callconv(.c) c_int {
    if (captured_len < captured_output.len) {
        captured_output[captured_len] = @intCast(byte & 0xff);
        captured_len += 1;
    }
    return byte;
}

test "tputs emits through the callback with affcnt padding" {
    const sp = try testScreen("puts-term");
    defer releaseTestScreen(sp);
    const term = &sp.termtype.?;
    term.strings[testCapIndex("clear", .string)] = .{ .value = "CLR" };
    term.strings[testCapIndex("pad", .string)] = .{ .value = "*" };

    captured_len = 0;
    try testing.expectEqual(@as(c_int, OK), tputs("CLR", 1, captureByte));
    try testing.expectEqualStrings("CLR", captured_output[0..captured_len]);

    // $<n*> multiplies the delay by affcnt and emits that many pad chars.
    captured_len = 0;
    try testing.expectEqual(@as(c_int, OK), tputs("$<1*>", 3, captureByte));
    try testing.expectEqual(@as(usize, 3), captured_len);
    for (captured_output[0..captured_len]) |byte| try testing.expectEqual(@as(u8, '*'), byte);

    try testing.expectEqual(@as(c_int, ERR), tputs(null, 1, captureByte));
}

test "tputs without a callback writes to the screen descriptor" {
    const sp = try testScreen("puts-fd-term");
    defer releaseTestScreen(sp);
    sp.termtype.?.strings[testCapIndex("clear", .string)] = .{ .value = "FD" };

    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    sp.output_fd = fds[1];

    try testing.expectEqual(@as(c_int, OK), tputs("FD", 1, null));
    var output: [8]u8 = undefined;
    const count = try std.posix.read(fds[0], &output);
    try testing.expectEqualStrings("FD", output[0..count]);
}

test "tiscan_s reports parameter count and string mask" {
    var expected: c_int = -1;
    var mask: c_int = -1;

    try testing.expectEqual(@as(c_int, OK), tiscan_s(&expected, &mask, "\x1b[%i%p1%d;%p2%dH"));
    try testing.expectEqual(@as(c_int, 2), expected);
    try testing.expectEqual(@as(c_int, 0), mask);

    // %p1%s is a string parameter; %p2%d is a number.
    try testing.expectEqual(@as(c_int, OK), tiscan_s(&expected, &mask, "%p1%s-%p2%d"));
    try testing.expectEqual(@as(c_int, 2), expected);
    try testing.expectEqual(@as(c_int, 1), mask);

    // A bare %d has no explicit parameter, but the termcap hack feeds one.
    try testing.expectEqual(@as(c_int, OK), tiscan_s(&expected, &mask, "%d"));
    try testing.expectEqual(@as(c_int, 1), expected);
    try testing.expectEqual(@as(c_int, 0), mask);

    try testing.expectEqual(@as(c_int, ERR), tiscan_s(&expected, &mask, null));
    try testing.expectEqual(@as(c_int, ERR), tiscan_s(null, &mask, "%d"));
}

test "tiparm_s expands only matching formats" {
    const cup = tiparm_s(2, 0, "\x1b[%i%p1%d;%p2%dH", @as(c_int, 1), @as(c_int, 2)).?;
    try testing.expectEqualStrings("\x1b[2;3H", std.mem.span(cup));

    // One string parameter, one number.
    const mixed = tiparm_s(2, 1, "%p1%s-%p2%d", @as([*:0]const u8, "abc"), @as(c_int, 7)).?;
    try testing.expectEqualStrings("abc-7", std.mem.span(mixed));

    // Wrong count or mask returns null, and out-of-range limits do too.
    try testing.expectEqual(@as(?[*:0]u8, null), tiparm_s(1, 0, "%p1%d-%p2%d", @as(c_int, 1)));
    try testing.expectEqual(@as(?[*:0]u8, null), tiparm_s(2, 1, "%p1%d-%p2%d", @as(c_int, 1), @as(c_int, 2)));
    try testing.expectEqual(@as(?[*:0]u8, null), tiparm_s(10, 0, "%p1%d", @as(c_int, 1)));
    try testing.expectEqual(@as(?[*:0]u8, null), tiparm_s(-1, 0, "%p1%d", @as(c_int, 1)));
    try testing.expectEqual(@as(?[*:0]u8, null), tiparm_s(1, 7, "%p1%d", @as(c_int, 1)));
    try testing.expectEqual(@as(?[*:0]u8, null), tiparm_s(1, 0, null, @as(c_int, 1)));
}

test "unctrl follows the ncurses table and legacy coding" {
    lifecycle.setCurrentScreen(null);
    try testing.expectEqualStrings("^A", std.mem.span(unctrl(1).?));
    try testing.expectEqualStrings("^?", std.mem.span(unctrl(127).?));
    try testing.expectEqualStrings("~@", std.mem.span(unctrl(128).?));
    try testing.expectEqualStrings("M- ", std.mem.span(unctrl(160).?));
    try testing.expectEqualStrings("~?", std.mem.span(unctrl(255).?));
    try testing.expectEqualStrings("A", std.mem.span(unctrl('A').?));
    // Attribute bits are ignored; only the character part counts.
    try testing.expectEqualStrings("A", std.mem.span(unctrl(attr.Pack('A', attr.A_BOLD, 3)).?));

    const sp = try testScreen("unctrl-term");
    defer releaseTestScreen(sp);
    // legacy coding level 2 returns the raw upper-half bytes.
    sp.legacy_coding = 2;
    try testing.expectEqualStrings("\x80", std.mem.span(unctrl(128).?));
    // Level 0 keeps the escaped form.
    sp.legacy_coding = 0;
    try testing.expectEqualStrings("~@", std.mem.span(unctrl(128).?));
}

test "setupterm installs the entry and the output descriptor" {
    const sp = try testScreen("setup-term");
    defer releaseTestScreen(sp);

    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var errret: c_int = 99;
    try testing.expectEqual(@as(c_int, OK), setupterm("xterm", fds[1], &errret));
    try testing.expectEqual(@as(c_int, 1), errret);
    try testing.expectEqual(fds[1], sp.output_fd);
    try testing.expect(std.mem.startsWith(u8, sp.termtype.?.names, "xterm"));
    try testing.expectEqualStrings("xterm", std.mem.span(termname().?));

    // An unknown terminal reports 0 and leaves the entry in place.
    errret = 99;
    try testing.expectEqual(@as(c_int, ERR), setupterm("zz-no-such-term", fds[1], &errret));
    try testing.expectEqual(@as(c_int, 0), errret);
    try testing.expect(std.mem.startsWith(u8, sp.termtype.?.names, "xterm"));
}

test "setupterm without a screen or TERM reports the C errret" {
    lifecycle.setCurrentScreen(null);
    var errret: c_int = 99;
    try testing.expectEqual(@as(c_int, ERR), setupterm("xterm", 1, &errret));
    try testing.expectEqual(@as(c_int, -1), errret);
}

test "set_curterm swaps the entry and returns the previous one" {
    const sp = try testScreen("swap-term");
    defer releaseTestScreen(sp);
    saved_term_valid = false;

    var replacement: Termtype = .{ .names = "replacement" };
    const previous = set_curterm(&replacement).?;
    try testing.expectEqualStrings("swap-term", std.mem.span(@as([*:0]const u8, @ptrCast(previous.names.ptr))));
    try testing.expectEqualStrings("replacement", sp.termtype.?.names);

    // Restoring the returned handle swaps back.
    const current = set_curterm(previous).?;
    try testing.expectEqualStrings("swap-term", sp.termtype.?.names);
    try testing.expectEqualStrings("replacement", current.names);

    // A null argument detaches the entry and still reports the old one.
    const detached = set_curterm(null).?;
    try testing.expectEqualStrings("swap-term", detached.names);
    try testing.expectEqual(@as(?Termtype, null), sp.termtype);
}

test "del_curterm releases the screen-owned entry" {
    const sp = try testScreen("del-term");
    defer releaseTestScreen(sp);
    saved_term_valid = false;

    sp.terminfo_bytes = try testing.allocator.dupe(u8, "entry bytes");
    sp.termtype = .{ .names = sp.terminfo_bytes };

    try testing.expectEqual(@as(c_int, ERR), del_curterm(null));
    try testing.expectEqual(@as(c_int, OK), del_curterm(&sp.termtype.?));
    try testing.expectEqual(@as(?Termtype, null), sp.termtype);
    try testing.expectEqual(@as(usize, 0), sp.terminfo_bytes.len);

    // A foreign handle is accepted but touches nothing.
    var foreign: Termtype = .{ .names = "foreign" };
    try testing.expectEqual(@as(c_int, OK), del_curterm(&foreign));
}

test "restartterm re-reads the entry" {
    const sp = try testScreen("restart-term");
    defer releaseTestScreen(sp);

    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var errret: c_int = 99;
    try testing.expectEqual(@as(c_int, OK), restartterm("xterm", fds[1], &errret));
    try testing.expectEqual(@as(c_int, 1), errret);
    try testing.expect(std.mem.startsWith(u8, sp.termtype.?.names, "xterm"));
    // The input mode flags survive the restart.
    try testing.expect(sp.echo);
}

test "tgetent builds a termcap entry from the current termtype" {
    const sp = try testScreen("tget-term");
    defer releaseTestScreen(sp);
    const term = &sp.termtype.?;
    term.booleans[testCapIndex("am", .boolean)] = .on;
    term.numbers[testCapIndex("cols", .number)] = 80;
    term.strings[testCapIndex("cup", .string)] = .{ .value = "\x1b[%i%p1%d;%p2%dH" };
    term.strings[testCapIndex("clear", .string)] = .{ .value = "\x1b[H\x1b[2J" };

    var buffer: [TERMCAP_BUFFER_SIZE]u8 = @splat(0);
    try testing.expectEqual(@as(c_int, 1), tgetent(&buffer, "tget-term"));
    const entry = std.mem.sliceTo(&buffer, 0);
    try testing.expect(std.mem.indexOf(u8, entry, "am:") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "co#80:") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "cm=\\E[%i%p1%d;%p2%dH:") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "cl=\\E[H\\E[2J:") != null);
    // Every capability is colon terminated.
    try testing.expectEqual(@as(u8, ':'), entry[entry.len - 1]);

    // A null buffer still reports the entry.
    try testing.expectEqual(@as(c_int, 1), tgetent(null, "tget-term"));
    // An unknown terminal is 0.
    try testing.expectEqual(@as(c_int, 0), tgetent(&buffer, "zz-no-such-term"));
}

test "tgetent truncates an oversized entry to the termcap buffer" {
    const sp = try testScreen("big-term");
    defer releaseTestScreen(sp);
    const term = &sp.termtype.?;
    // Fill every string slot with a long value so the entry passes 1024.
    for (&term.strings) |*slot| slot.* = .{ .value = "0123456789abcdef" };

    var full: std.Io.Writer.Allocating = .init(testing.allocator);
    defer full.deinit();
    try writeTermcapEntry(&full.writer, term);
    const text = full.written();
    try testing.expect(text.len > TERMCAP_BUFFER_SIZE - 1);

    // One guard byte past the conventional buffer must stay untouched.
    var buffer: [TERMCAP_BUFFER_SIZE + 16]u8 = @splat(0xaa);
    try testing.expectEqual(@as(c_int, 1), tgetent(&buffer, "big-term"));
    const entry = std.mem.sliceTo(buffer[0..TERMCAP_BUFFER_SIZE], 0);
    // The kept text is a prefix cut at a capability boundary.
    try testing.expectEqual(text[entry.len - 1], @as(u8, ':'));
    try testing.expectEqualStrings(text[0..entry.len], entry);
    for (buffer[TERMCAP_BUFFER_SIZE..]) |byte| try testing.expectEqual(@as(u8, 0xaa), byte);
}

test "tgetent resolves a named entry without a screen" {
    lifecycle.setCurrentScreen(null);
    clearTermcapTerm();
    var buffer: [TERMCAP_BUFFER_SIZE]u8 = @splat(0);

    // The merged search reads the system database, then the built-in fallback.
    try testing.expectEqual(@as(c_int, 1), tgetent(&buffer, "xterm-256color"));
    try testing.expect(buffer[0] != 0);

    // Like C's cur_term, the entry stays current for the termcap lookups.
    try testing.expect(tgetnum("li") > 0);
    try testing.expect(tgetnum("co") > 0);
    try testing.expect(tgetstr("cm", null) != null);

    // An unknown name is 0 (not found), not an error, and clears the entry.
    try testing.expectEqual(@as(c_int, 0), tgetent(&buffer, "zz-no-such-term"));
    try testing.expectEqual(@as(c_int, -1), tgetnum("li"));
    try testing.expectEqual(@as(?[*:0]u8, null), tgetstr("cm", null));
}

/// termname is exported by cabi/terminfo.zig; call it through the C ABI.
extern fn termname() ?[*:0]u8;

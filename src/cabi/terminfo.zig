//! C ABI shims for terminfo queries, capability output, attribute output,
//! cursor motion, key definition and the small terminal helpers.
//!
//! Every export carries the full C signature from include/curses.h and
//! delegates to the merged core: capability queries read the current SCREEN's
//! Termtype (src/tinfo/termtype.zig), parameter expansion is
//! src/tinfo/tparm.zig, capability output with padding is
//! src/tinfo/tputs.zig, attribute selection is src/tty/vidattr.zig, cursor
//! motion is src/tty/mvcur.zig with src/tty/cost.zig, and key tries are
//! src/input/tries.zig. Screen and window access goes through
//! src/core/lifecycle.zig and src/core/screen.zig.
//!
//! Capability names resolve through src/tinfo/parse.zig `lookupCap`, the same
//! generated name table the terminfo programs use. This is the injected-index
//! style of the merged tty slices (`CapsView.Indices`): each consumer names
//! the capabilities it needs and gets standard string-table indices. The
//! generated `caps_table` module would be the alternative, but build.zig wires
//! it only into the zcurses module, not the C ABI module graph, and build.zig
//! is outside this change.
//!
//! Known gaps against the C library, all from merged APIs that are not wired:
//! - `define_key`, `key_defined`, `keybound`, `keyok` and `has_key` operate on
//!   this module's own key trie, seeded from the screen's terminfo entry.
//!   User mappings are also replayed into the wgetch trie by cabi/input.zig
//!   (see userMappings below), so they affect decoding too.
//! - `get_escdelay`/`set_escdelay` read and write data.zig's exported
//!   ESCDELAY, which the input module hands to every wgetch.
//! - The color hook resolves a pair through cabi/color.zig's pair table and
//!   emits `setaf`/`setab` (falling back to `set_color_pair` where a terminal
//!   only offers that), and `orig_pair` for pair 0 / default components.
//! - `curses_trace` stores the mask; the merged library has no trace points
//!   wired to it.
//! - `_nc_visbuf` rotates four 1 KiB static buffers and truncates longer
//!   strings.
//!
//! Names left stubbed (unmanifested) from the same header families: `trace`,
//! `erasewchar`, `killwchar`, `_tracef`, `_traceattr`, `_traceattr2`,
//! `_tracechar`, `_tracechtype`, `_tracechtype2`, `mcprint`.
//!
//! The names implemented here are listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its exports linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const attr = @import("../core/attr.zig");
const lifecycle = @import("../core/lifecycle.zig");
const screen = @import("../core/screen.zig");
const trace_core = @import("../core/trace.zig");
const visbuf_core = @import("../core/visbuf.zig");
const tries = @import("../input/tries.zig");
const parse = @import("../tinfo/parse.zig");
const termtype = @import("../tinfo/termtype.zig");
const tparm_core = @import("../tinfo/tparm.zig");
const tputs = @import("../tinfo/tputs.zig");
const mvcur_core = @import("../tty/mvcur.zig");
const vidattr_core = @import("../tty/vidattr.zig");
const color_mod = @import("color.zig");

const Screen = screen.Screen;
const Termtype = termtype.Termtype;
const ERR = cabi.ERR;
const OK = cabi.OK;

const allocator = std.heap.c_allocator;

/// C `int (*)(int)`, the output callback of vidputs.
const Outc = *const fn (c_int) callconv(.c) c_int;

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

/// C's `(char *)(-1)`: the tigetstr result for a non-string capability.
fn absentCString() [*:0]u8 {
    return @ptrFromInt(std.math.maxInt(usize));
}

fn currentTerm() ?*Termtype {
    const sp = lifecycle.currentScreen() orelse return null;
    if (sp.termtype) |*value| return value;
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

/// An owned NUL-terminated copy, for key sequences C returns as strings.
fn dupeZ(alloc: std.mem.Allocator, text: []const u8) ![:0]u8 {
    const copy = try alloc.allocSentinel(u8, text.len, 0);
    @memcpy(copy, text);
    return copy;
}

fn sleepMs(ms: u32) void {
    std.Io.sleep(processIo(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

// ---------------------------------------------------------------------------
// Capability name resolution
// ---------------------------------------------------------------------------

/// Standard capability index by name, checked against the expected kind at
/// compile time. Null when the generated table has no such capability.
pub fn capIndex(comptime name: []const u8, comptime kind: parse.CapKind) ?usize {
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

fn numberCap(term: *const Termtype, comptime name: []const u8) ?i32 {
    const index = comptime capIndex(name, .number) orelse return null;
    const value = term.numbers[index];
    return if (value >= 0) value else null;
}

fn booleanCap(term: *const Termtype, comptime name: []const u8) bool {
    const index = comptime capIndex(name, .boolean) orelse return false;
    return term.booleans[index].isTrue();
}

/// A standard capability string of the current terminal, if any.
fn currentString(comptime name: []const u8) ?[]const u8 {
    const term = currentTerm() orelse return null;
    return stringCap(term, name);
}

// ---------------------------------------------------------------------------
// Extended capability resolution
// ---------------------------------------------------------------------------

const ExtKind = enum { boolean, number, string };

const ExtRef = struct {
    kind: ExtKind,
    index: usize,
};

/// One extended capability by name. Extended names are ordered booleans,
/// numbers, then strings, so a string's table index is offset by the counts.
fn extendedRef(term: *const Termtype, name: []const u8) ?ExtRef {
    const ext = term.extended orelse return null;
    var index: usize = 0;
    while (index < ext.nameCount()) : (index += 1) {
        const candidate = ext.name(index).bytes() orelse continue;
        if (!std.mem.eql(u8, candidate, name)) continue;
        if (index < ext.bool_count) return .{ .kind = .boolean, .index = index };
        const after_bools = index - ext.bool_count;
        if (after_bools < ext.num_count) return .{ .kind = .number, .index = after_bools };
        return .{ .kind = .string, .index = after_bools - ext.num_count };
    }
    return null;
}

// ---------------------------------------------------------------------------
// Terminfo queries
// ---------------------------------------------------------------------------

export fn tigetflag(capname: ?[*:0]const u8) callconv(.c) c_int {
    const name = span(capname) orelse return ERR;
    if (name.len == 0) return ERR;
    const term = currentTerm() orelse return ERR;

    if (parse.lookupCap(name)) |cap| {
        if (cap.kind != .boolean) return ERR;
        // C only accepts the two valid boolean values; absent and cancelled
        // are both ERR.
        const value = term.booleans[cap.index];
        if (value != .on and value != .off) return ERR;
        return if (value.isTrue()) cabi.TRUE else cabi.FALSE;
    }
    if (extendedRef(term, name)) |ref| {
        if (ref.kind != .boolean) return ERR;
        const ext = term.extended.?;
        return if (ext.boolean(ref.index)) cabi.TRUE else cabi.FALSE;
    }
    return ERR;
}

export fn tigetnum(capname: ?[*:0]const u8) callconv(.c) c_int {
    // C defaults to CANCELLED_NUMERIC (-2) for unknown names, wrong kinds,
    // and no terminal; a found number that is absent or cancelled is -1.
    const name = span(capname) orelse return -2;
    if (name.len == 0) return -2;
    const term = currentTerm() orelse return -2;

    if (parse.lookupCap(name)) |cap| {
        if (cap.kind != .number) return -2;
        const value = term.numbers[cap.index];
        return if (value >= 0) value else ERR;
    }
    if (extendedRef(term, name)) |ref| {
        if (ref.kind != .number) return -2;
        const ext = term.extended.?;
        const value = ext.number(ref.index);
        return if (value >= 0) value else ERR;
    }
    return -2;
}

export fn tigetstr(capname: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    // C defaults to CANCELLED_STRING ((char *)-1) for unknown names, wrong
    // kinds, and no terminal; a found string that is absent or cancelled
    // is NULL because setupterm forces cancelled strings to null.
    const name = span(capname) orelse return absentCString();
    if (name.len == 0) return absentCString();
    const term = currentTerm() orelse return absentCString();

    if (parse.lookupCap(name)) |cap| {
        if (cap.kind != .string) return absentCString();
        const bytes = term.stringBytes(cap.index) orelse return null;
        return borrowedCString(bytes);
    }
    if (extendedRef(term, name)) |ref| {
        if (ref.kind != .string) return absentCString();
        const ext = term.extended.?;
        const bytes = ext.string(ref.index).bytes() orelse return null;
        return borrowedCString(bytes);
    }
    return absentCString();
}

/// Static copy for termname: C's `_nc_first_name` returns the first alias,
/// which is not NUL-terminated inside the entry's name list.
var short_name: [termtype.MAX_NAME_SIZE]u8 = undefined;

export fn termname() callconv(.c) ?[*:0]u8 {
    const term = currentTerm() orelse {
        short_name[0] = 0;
        return short_name[0..0 :0].ptr;
    };
    const end = std.mem.indexOfScalar(u8, term.names, '|') orelse term.names.len;
    const length = @min(end, short_name.len - 1);
    @memcpy(short_name[0..length], term.names[0..length]);
    short_name[length] = 0;
    return short_name[0..length :0].ptr;
}

/// Static copy for longname: C scans back to the last `|` and returns what
/// follows it, or an empty string when there is no terminal.
var long_name: [termtype.MAX_NAME_SIZE]u8 = undefined;

export fn longname() callconv(.c) ?[*:0]u8 {
    const term = currentTerm() orelse {
        long_name[0] = 0;
        return long_name[0..0 :0].ptr;
    };
    const start = if (std.mem.lastIndexOfScalar(u8, term.names, '|')) |pipe| pipe + 1 else 0;
    const tail = term.names[start..];
    const length = @min(tail.len, long_name.len - 1);
    @memcpy(long_name[0..length], tail[0..length]);
    long_name[length] = 0;
    return long_name[0..length :0].ptr;
}

export fn curses_version() callconv(.c) ?[*:0]const u8 {
    // Matches the NCURSES_VERSION macro in include/curses.h.
    return "6.4";
}

// ---------------------------------------------------------------------------
// Parameter expansion
// ---------------------------------------------------------------------------

/// Static result buffer, like C's tparm return storage: valid until the next
/// call.
var tparm_buffer: [1024]u8 = undefined;

/// Count the parameters a format string reads: the highest `%pN` reference,
/// or, for termcap-style formats with none, the number of bare conversions the
/// stack hack feeds, capped at two as `_nc_tparm_analyze` does.
fn paramCount(format: []const u8) usize {
    var highest: usize = 0;
    var bare: usize = 0;
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        if (format[i] != '%') continue;
        i += 1;
        while (i < format.len and
            std.mem.indexOfScalar(u8, ":-# 0123456789.", format[i]) != null) : (i += 1)
        {}
        if (i >= format.len) break;
        switch (format[i]) {
            'p' => {
                if (i + 1 < format.len) {
                    const digit = format[i + 1];
                    if (digit >= '1' and digit <= '9') {
                        highest = @max(highest, digit - '0');
                    }
                    i += 1;
                }
            },
            'd', 'o', 'x', 'X', 'c', 's', 'l' => bare += 1,
            else => {},
        }
    }
    if (highest != 0) return highest;
    return @min(bare, 2);
}

/// Collect up to nine parameters from the varargs list and expand `format`.
/// Overflow (a format needing more than the nine terminfo parameters, or an
/// expansion past the static buffer) returns null, C's failure convention.
fn expandVariadic(format: ?[*:0]const u8, ap: *std.builtin.VaList) ?[*:0]u8 {
    const fmt = span(format) orelse return null;
    var values: [tparm_core.max_params]tparm_core.Value = @splat(.{ .number = 0 });
    const count = paramCount(fmt);
    if (count > tparm_core.max_params) return null;
    for (0..count) |index| {
        const raw = @cVaArg(ap, c_long);
        values[index] = .{ .number = @truncate(raw) };
    }

    var writer = std.Io.Writer.fixed(&tparm_buffer);
    tparm_core.expand(&writer, fmt, values[0..count]) catch return null;
    const text = writer.buffered();
    if (text.len >= tparm_buffer.len) return null;
    tparm_buffer[text.len] = 0;
    return tparm_buffer[0..text.len :0].ptr;
}

export fn tparm(format: ?[*:0]const u8, ...) callconv(.c) ?[*:0]u8 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return expandVariadic(format, &ap);
}

export fn tiparm(format: ?[*:0]const u8, ...) callconv(.c) ?[*:0]u8 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return expandVariadic(format, &ap);
}

// ---------------------------------------------------------------------------
// Capability output
// ---------------------------------------------------------------------------

extern "c" fn cfgetospeed(termios_p: *const std.c.termios) std.c.speed_t;

fn speedValue(speed: std.c.speed_t) c_int {
    return switch (@typeInfo(std.c.speed_t)) {
        .@"enum" => @intCast(@backingInt(speed)),
        else => @intCast(speed),
    };
}

fn baudRate() u32 {
    const sp = lifecycle.currentScreen() orelse return 9600;
    const saved = sp.saved_termios orelse return 9600;
    const speed = speedValue(cfgetospeed(&saved));
    if (speed <= 0) return 9600;
    return @intCast(speed);
}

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

fn tputsOptions(always_delay: bool) tputs.Options {
    return .{
        .affcnt = 1,
        .pad_char = padByte(),
        .baud_rate = baudRate(),
        .padding = true,
        .always_delay = always_delay,
        .delay_sink = delaySink,
    };
}

/// Write one capability string through tputs to the screen's output
/// descriptor, interpreting `$<...>` padding.
fn emitCap(text: []const u8, always_delay: bool) c_int {
    var buffer: [1024]u8 = undefined;
    const file = std.Io.File{
        .handle = outputFd(),
        .flags = .{ .nonblocking = false },
    };
    var file_writer = file.writerStreaming(processIo(), &buffer);
    tputs.tputs(&file_writer.interface, text, tputsOptions(always_delay)) catch return ERR;
    file_writer.interface.flush() catch return ERR;
    return OK;
}

export fn putp(str: ?[*:0]const u8) callconv(.c) c_int {
    const text = span(str) orelse return ERR;
    _ = lifecycle.currentScreen() orelse return ERR;
    return emitCap(text, false);
}

export fn beep() callconv(.c) c_int {
    _ = lifecycle.currentScreen() orelse return ERR;
    return emitCap(currentString("bel") orelse "\x07", true);
}

export fn flash() callconv(.c) c_int {
    _ = lifecycle.currentScreen() orelse return ERR;
    if (currentString("flash")) |cap| return emitCap(cap, true);
    // No visible bell: C falls back to the audible one.
    return emitCap(currentString("bel") orelse "\x07", true);
}

export fn delay_output(ms: c_int) callconv(.c) c_int {
    if (ms <= 0) return ERR;
    const delay: u32 = @intCast(ms);
    if (padByte()) |pad| {
        // Same relationship tputs uses: milliseconds times baud over nine
        // bits per byte.
        const count: usize = @max(1, (@as(u64, delay) * baudRate()) / (9 * 1000));
        var chunk: [64]u8 = @splat(pad);
        const fd = outputFd();
        var remaining = count;
        while (remaining > 0) {
            const size = @min(remaining, chunk.len);
            writeBytes(fd, chunk[0..size]);
            remaining -= size;
        }
        return OK;
    }
    sleepMs(delay);
    return OK;
}

export fn napms(ms: c_int) callconv(.c) c_int {
    if (ms > 0) sleepMs(@intCast(ms));
    return OK;
}

// ---------------------------------------------------------------------------
// Terminal predicates and control characters
// ---------------------------------------------------------------------------

export fn has_ic() callconv(.c) bool {
    const term = currentTerm() orelse return false;
    const insert = stringCap(term, "ich1") != null or
        stringCap(term, "ich") != null or
        (stringCap(term, "smir") != null and stringCap(term, "rmir") != null);
    const delete = stringCap(term, "dch1") != null or stringCap(term, "dch") != null;
    return insert and delete;
}

export fn has_il() callconv(.c) bool {
    const term = currentTerm() orelse return false;
    const insert = stringCap(term, "il1") != null or stringCap(term, "il") != null;
    const delete = stringCap(term, "dl1") != null or stringCap(term, "dl") != null;
    return insert and delete;
}

fn ttyControl(index: std.c.V) c_char {
    const sp = lifecycle.currentScreen() orelse return 0;
    const saved = sp.saved_termios orelse return 0;
    return @bitCast(saved.cc[@backingInt(index)]);
}

export fn erasechar() callconv(.c) c_char {
    return ttyControl(.ERASE);
}

export fn killchar() callconv(.c) c_char {
    return ttyControl(.KILL);
}

// ---------------------------------------------------------------------------
// Attribute output
// ---------------------------------------------------------------------------

pub const attribute_indices: lifecycle.AttributeIndices = .{
    .exit_attribute_mode = capIndex("sgr0", .string),
    .exit_alt_charset_mode = capIndex("rmacs", .string),
    .enter_alt_charset_mode = capIndex("smacs", .string),
    .exit_underline_mode = capIndex("rmul", .string),
    .enter_underline_mode = capIndex("smul", .string),
    .exit_standout_mode = capIndex("rmso", .string),
    .enter_standout_mode = capIndex("smso", .string),
    .exit_italics_mode = capIndex("ritm", .string),
    .enter_italics_mode = capIndex("sitm", .string),
    .enter_blink_mode = capIndex("blink", .string),
    .enter_bold_mode = capIndex("bold", .string),
    .enter_dim_mode = capIndex("dim", .string),
    .enter_reverse_mode = capIndex("rev", .string),
    .enter_protected_mode = capIndex("prot", .string),
    .enter_secure_mode = capIndex("invis", .string),
    .enter_horizontal_hl_mode = capIndex("enter_horizontal_hl_mode", .string),
    .enter_left_hl_mode = capIndex("enter_left_hl_mode", .string),
    .enter_low_hl_mode = capIndex("enter_low_hl_mode", .string),
    .enter_right_hl_mode = capIndex("enter_right_hl_mode", .string),
    .enter_top_hl_mode = capIndex("enter_top_hl_mode", .string),
    .enter_vertical_hl_mode = capIndex("enter_vertical_hl_mode", .string),
    .set_attributes = capIndex("sgr", .string),
    .magic_cookie_glitch = capIndex("xmc", .number),
    .max_attributes = capIndex("max_attributes", .number),
    .no_color_video = capIndex("ncv", .number),
};

/// Attribute word kept across vidputs calls, like C's previous_attr.
var vid_state: vidattr_core.State = .{};

/// Expand a `sgr` capability for vidattr_core. The merged hook type only carries
/// writer errors, so a malformed format is reported as a write failure.
pub fn expandVidAttributes(writer: *std.Io.Writer, format: []const u8, params: [9]i32) vidattr_core.Error!void {
    var values: [tparm_core.max_params]tparm_core.Value = undefined;
    for (params, 0..) |param, index| values[index] = .{ .number = param };
    tparm_core.expand(writer, format, &values) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        else => return error.WriteFailed,
    };
}

/// The color hook shared by vidputs and doupdate: emit orig_pair for pair
/// zero, otherwise resolve the pair in cabi/color.zig's table and emit
/// setaf/setab for its components (orig_pair first when a component is the
/// terminal default), falling back to set_color_pair where offered.
pub const ColorEmitter = struct {
    writer: *std.Io.Writer,
    term: ?*const Termtype,
    failed: bool = false,

    pub fn hook(self: *ColorEmitter) vidattr_core.ColorHook {
        return .{ .context = self, .emit = emit };
    }

    fn emit(context: ?*anyopaque, old_pair: i32, pair: i32, reverse: bool) void {
        _ = old_pair;
        _ = reverse;
        const self: *ColorEmitter = @ptrCast(@alignCast(context.?));
        self.emitPair(pair);
    }

    fn emitCapValue(self: *ColorEmitter, cap: []const u8, value: i32) void {
        var values: [1]tparm_core.Value = .{.{ .number = value }};
        tparm_core.expand(self.writer, cap, &values) catch {
            self.failed = true;
        };
    }

    fn emitPair(self: *ColorEmitter, pair: i32) void {
        const term = self.term orelse return;
        const orig = stringCap(term, "op");
        if (pair == 0) {
            if (orig) |cap| self.writer.writeAll(cap) catch {
                self.failed = true;
            };
            return;
        }
        const setaf = stringCap(term, "setaf");
        const setab = stringCap(term, "setab");
        if ((setaf != null or setab != null) and color_mod.pairContentOrNull(pair) != null) {
            const content = color_mod.pairContentOrNull(pair).?;
            if (content.fg < 0 or content.bg < 0) {
                if (orig) |cap| self.writer.writeAll(cap) catch {
                    self.failed = true;
                };
            }
            if (content.fg >= 0) {
                if (setaf) |cap| self.emitCapValue(cap, content.fg);
            }
            if (content.bg >= 0) {
                if (setab) |cap| self.emitCapValue(cap, content.bg);
            }
            return;
        }
        const cap = stringCap(term, "scp") orelse return;
        self.emitCapValue(cap, pair);
    }
};

/// Run the merged vidputs and hand its bytes to `outc`, or to the screen's
/// output descriptor when there is no callback.
fn runVidputs(newmode: cabi.chtype, outc: ?Outc) c_int {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const term = currentTerm();
    const caps = if (term) |value|
        lifecycle.attributeCaps(value, attribute_indices)
    else
        vidattr_core.VidCaps{};

    var color: ColorEmitter = .{ .writer = &writer, .term = term };
    vidattr_core.vidputs(&writer, caps, .{}, &vid_state, newmode, .{
        .color = color.hook(),
        .expand = expandVidAttributes,
    }) catch return ERR;
    if (color.failed) return ERR;

    const bytes = writer.buffered();
    if (outc) |sink| {
        var list: std.Io.Writer.Allocating = .init(allocator);
        defer list.deinit();
        tputs.tputs(&list.writer, bytes, tputsOptions(false)) catch return ERR;
        for (list.written()) |byte| _ = sink(byte);
        return OK;
    }
    return emitCap(bytes, false);
}

export fn vidputs(newmode: cabi.chtype, outc: ?Outc) callconv(.c) c_int {
    return runVidputs(newmode, outc);
}

export fn vidattr(newmode: cabi.chtype) callconv(.c) c_int {
    return runVidputs(newmode, null);
}

export fn vid_attr(attrs: cabi.attr_t, pair: c_short, opts: ?*anyopaque) callconv(.c) c_int {
    _ = opts;
    return runVidputs(attrs | attr.ColorPair(@truncate(@as(u16, @bitCast(pair)))), null);
}

export fn vid_puts(
    attrs: cabi.attr_t,
    pair: c_short,
    opts: ?*anyopaque,
    outc: ?Outc,
) callconv(.c) c_int {
    _ = opts;
    return runVidputs(attrs | attr.ColorPair(@truncate(@as(u16, @bitCast(pair)))), outc);
}

fn termAttrs() cabi.attr_t {
    const term = currentTerm() orelse return attr.A_NORMAL;
    var result: cabi.attr_t = attr.A_NORMAL;
    if (stringCap(term, "smacs") != null) result |= attr.A_ALTCHARSET;
    if (stringCap(term, "blink") != null) result |= attr.A_BLINK;
    if (stringCap(term, "bold") != null) result |= attr.A_BOLD;
    if (stringCap(term, "dim") != null) result |= attr.A_DIM;
    if (stringCap(term, "rev") != null) result |= attr.A_REVERSE;
    if (stringCap(term, "prot") != null) result |= attr.A_PROTECT;
    if (stringCap(term, "smso") != null) result |= attr.A_STANDOUT;
    if (stringCap(term, "smul") != null) result |= attr.A_UNDERLINE;
    if (stringCap(term, "sitm") != null) result |= attr.A_ITALIC;
    if (stringCap(term, "invis") != null) result |= attr.A_INVIS;
    if (stringCap(term, "enter_horizontal_hl_mode") != null) result |= attr.A_HORIZONTAL;
    if (stringCap(term, "enter_left_hl_mode") != null) result |= attr.A_LEFT;
    if (stringCap(term, "enter_low_hl_mode") != null) result |= attr.A_LOW;
    if (stringCap(term, "enter_right_hl_mode") != null) result |= attr.A_RIGHT;
    if (stringCap(term, "enter_top_hl_mode") != null) result |= attr.A_TOP;
    if (stringCap(term, "enter_vertical_hl_mode") != null) result |= attr.A_VERTICAL;
    return result;
}

export fn termattrs() callconv(.c) cabi.chtype {
    return termAttrs();
}

export fn term_attrs() callconv(.c) cabi.attr_t {
    return termAttrs();
}

// ---------------------------------------------------------------------------
// Cursor motion
// ---------------------------------------------------------------------------

const move_indices: mvcur_core.CapsView.Indices = .{
    .cup = capIndex("cup", .string),
    .home = capIndex("home", .string),
    .cr = capIndex("cr", .string),
    .ll = capIndex("ll", .string),
    .cub1 = capIndex("cub1", .string),
    .cuf1 = capIndex("cuf1", .string),
    .cud1 = capIndex("cud1", .string),
    .cuu1 = capIndex("cuu1", .string),
    .cub = capIndex("cub", .string),
    .cuf = capIndex("cuf", .string),
    .cud = capIndex("cud", .string),
    .cuu = capIndex("cuu", .string),
    .hpa = capIndex("hpa", .string),
    .vpa = capIndex("vpa", .string),
};

/// Physical cursor as far as mvcur can account for it. C keeps one global
/// pair; this shim keeps one for the process, separate from the refresh
/// state in cabi/windows.zig.
var physical_cursor: mvcur_core.CursorState = .unknown();

export fn mvcur(oldrow: c_int, oldcol: c_int, newrow: c_int, newcol: c_int) callconv(.c) c_int {
    const sp = lifecycle.currentScreen() orelse return ERR;
    const term = if (sp.termtype) |*value| value else return ERR;
    const caps = mvcur_core.CapsView.fromTermtype(term, move_indices);
    const costs = mvcur_core.CostTable.fromCaps(caps) catch return ERR;

    physical_cursor = if (oldrow >= 0 and oldcol >= 0)
        mvcur_core.CursorState.at(oldrow, oldcol)
    else
        mvcur_core.CursorState.unknown();

    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    _ = mvcur_core.move(
        &writer,
        &physical_cursor,
        caps,
        costs,
        @intCast(sp.lines),
        @intCast(sp.columns),
        newrow,
        newcol,
    ) catch return ERR;
    return emitCap(writer.buffered(), false);
}

// ---------------------------------------------------------------------------
// Key definitions
// ---------------------------------------------------------------------------

pub const KeyMapping = struct {
    sequence: [:0]u8,
    keycode: i32,
};

/// User-defined mappings from define_key, replayed into the wgetch trie by
/// cabi/input.zig. The generation bumps on every change so the input side
/// rebuilds its trie instead of serving the stale one.
pub var user_key_mappings: std.ArrayList(KeyMapping) = .empty;
pub var user_key_generation: u32 = 0;

pub fn userMappings() []const KeyMapping {
    return user_key_mappings.items;
}

fn userRemoveBySequence(sequence: []const u8) void {
    var index = user_key_mappings.items.len;
    while (index > 0) {
        index -= 1;
        if (!std.mem.eql(u8, user_key_mappings.items[index].sequence, sequence)) continue;
        const mapping = user_key_mappings.orderedRemove(index);
        allocator.free(mapping.sequence);
    }
}

fn userRemoveByCode(keycode: i32) void {
    var index = user_key_mappings.items.len;
    while (index > 0) {
        index -= 1;
        if (user_key_mappings.items[index].keycode != keycode) continue;
        const mapping = user_key_mappings.orderedRemove(index);
        allocator.free(mapping.sequence);
    }
}

/// Key trie owned by this module. cabi/input.zig keeps its trie private, so
/// this one starts from the same terminfo keys and diverges only when a
/// define_key call changes it.
var key_trie: ?tries.Trie = null;
var key_mappings: std.ArrayList(KeyMapping) = .empty;
var key_disabled: std.ArrayList(i32) = .empty;
var key_screen: ?*Screen = null;

fn resetKeys() void {
    if (key_trie) |*trie| trie.deinit();
    key_trie = null;
    for (key_mappings.items) |mapping| allocator.free(mapping.sequence);
    key_mappings.clearRetainingCapacity();
    key_disabled.clearRetainingCapacity();
    for (user_key_mappings.items) |mapping| allocator.free(mapping.sequence);
    user_key_mappings.clearRetainingCapacity();
    user_key_generation += 1;
    key_screen = null;
}

/// Seed the trie from the current screen's terminfo entry, once per screen.
fn bindKeys() bool {
    const sp = lifecycle.currentScreen() orelse return false;
    if (key_screen == sp and key_trie != null) return true;
    resetKeys();
    key_screen = sp;
    const term = if (sp.termtype) |*value| value else return false;

    key_trie = tries.initFromTermtype(allocator, term, tries.terminfo_keys) catch return false;
    for (tries.terminfo_keys) |entry| {
        const sequence = term.stringBytes(entry.index) orelse continue;
        const copy = dupeZ(allocator, sequence) catch continue;
        key_mappings.append(allocator, .{ .sequence = copy, .keycode = entry.keycode }) catch {
            allocator.free(copy);
            continue;
        };
    }
    return true;
}

fn mappingIndexBySequence(sequence: []const u8) ?usize {
    for (key_mappings.items, 0..) |mapping, index| {
        if (std.mem.eql(u8, mapping.sequence, sequence)) return index;
    }
    return null;
}

fn removeMappingsBySequence(sequence: []const u8) void {
    while (mappingIndexBySequence(sequence)) |index| {
        const mapping = key_mappings.orderedRemove(index);
        allocator.free(mapping.sequence);
    }
}

fn removeMappingsByCode(keycode: i32) void {
    var index = key_mappings.items.len;
    while (index > 0) {
        index -= 1;
        if (key_mappings.items[index].keycode != keycode) continue;
        const mapping = key_mappings.orderedRemove(index);
        allocator.free(mapping.sequence);
    }
}

export fn define_key(sequence: ?[*:0]const u8, keycode: c_int) callconv(.c) c_int {
    if (!bindKeys()) return ERR;
    const trie = if (key_trie) |*value| value else return ERR;
    const text: ?[]const u8 = if (sequence) |value| std.mem.span(value) else null;
    const changed = trie.defineKey(text, keycode) catch return ERR;
    if (!changed) return ERR;

    if (keycode > 0) {
        if (text) |value| {
            removeMappingsBySequence(value);
            const copy = dupeZ(allocator, value) catch return OK;
            key_mappings.append(allocator, .{ .sequence = copy, .keycode = keycode }) catch {
                allocator.free(copy);
            };
            userRemoveBySequence(value);
            const user_copy = dupeZ(allocator, value) catch return OK;
            user_key_mappings.append(allocator, .{ .sequence = user_copy, .keycode = keycode }) catch {
                allocator.free(user_copy);
            };
        } else {
            removeMappingsByCode(keycode);
            userRemoveByCode(keycode);
        }
    } else if (text) |value| {
        removeMappingsBySequence(value);
        userRemoveBySequence(value);
    }
    user_key_generation += 1;
    return OK;
}

export fn key_defined(sequence: ?[*:0]const u8) callconv(.c) c_int {
    if (!bindKeys()) return 0;
    const text = span(sequence) orelse return 0;
    const trie = if (key_trie) |*value| value else return 0;
    return trie.defined(text);
}

/// C's keybound allocates its result with malloc and the caller frees it;
/// the c allocator is libc malloc, so duplicate the internal sequence.
fn copyKeySequence(sequence: []const u8) ?[*:0]u8 {
    const copy = dupeZ(allocator, sequence) catch return null;
    return copy.ptr;
}

export fn keybound(keycode: c_int, count: c_int) callconv(.c) ?[*:0]u8 {
    if (keycode < 0) return null;
    if (!bindKeys()) return null;
    if (count < 0) {
        var index = key_mappings.items.len;
        var remaining = count;
        while (index > 0) {
            index -= 1;
            const mapping = key_mappings.items[index];
            if (mapping.keycode != keycode) continue;
            remaining += 1;
            if (remaining == 0) return copyKeySequence(mapping.sequence);
        }
        return null;
    }
    var remaining = count;
    for (key_mappings.items) |mapping| {
        if (mapping.keycode != keycode) continue;
        if (remaining == 0) return copyKeySequence(mapping.sequence);
        remaining -= 1;
    }
    return null;
}

export fn keyok(keycode: c_int, enable: bool) callconv(.c) c_int {
    if (keycode < tries.KEY_MIN or keycode > tries.KEY_MAX) return ERR;
    if (!bindKeys()) return ERR;

    var disabled_index: ?usize = null;
    for (key_disabled.items, 0..) |value, index| {
        if (value == keycode) {
            disabled_index = index;
            break;
        }
    }
    const was_enabled = disabled_index == null;
    if (enable) {
        if (disabled_index) |index| _ = key_disabled.orderedRemove(index);
    } else if (disabled_index == null) {
        key_disabled.append(allocator, keycode) catch return ERR;
    }
    return if (was_enabled) cabi.TRUE else cabi.FALSE;
}

export fn has_key(ch: c_int) callconv(.c) c_int {
    if (!bindKeys()) return cabi.FALSE;
    for (key_mappings.items) |mapping| {
        if (mapping.keycode == ch) return cabi.TRUE;
    }
    return cabi.FALSE;
}

/// Names of the KEY_* codes this build knows, from tries.zig's constants.
fn keyCodeName(code: c_int) ?[*:0]const u8 {
    return switch (code) {
        tries.KEY_BREAK => "KEY_BREAK",
        tries.KEY_DOWN => "KEY_DOWN",
        tries.KEY_UP => "KEY_UP",
        tries.KEY_LEFT => "KEY_LEFT",
        tries.KEY_RIGHT => "KEY_RIGHT",
        tries.KEY_HOME => "KEY_HOME",
        tries.KEY_BACKSPACE => "KEY_BACKSPACE",
        tries.KEY_DL => "KEY_DL",
        tries.KEY_IL => "KEY_IL",
        tries.KEY_DC => "KEY_DC",
        tries.KEY_IC => "KEY_IC",
        tries.KEY_EIC => "KEY_EIC",
        tries.KEY_CLEAR => "KEY_CLEAR",
        tries.KEY_EOS => "KEY_EOS",
        tries.KEY_EOL => "KEY_EOL",
        tries.KEY_SF => "KEY_SF",
        tries.KEY_SR => "KEY_SR",
        tries.KEY_NPAGE => "KEY_NPAGE",
        tries.KEY_PPAGE => "KEY_PPAGE",
        tries.KEY_STAB => "KEY_STAB",
        tries.KEY_CTAB => "KEY_CTAB",
        tries.KEY_CATAB => "KEY_CATAB",
        tries.KEY_ENTER => "KEY_ENTER",
        tries.KEY_PRINT => "KEY_PRINT",
        tries.KEY_LL => "KEY_LL",
        tries.KEY_A1 => "KEY_A1",
        tries.KEY_A3 => "KEY_A3",
        tries.KEY_B2 => "KEY_B2",
        tries.KEY_C1 => "KEY_C1",
        tries.KEY_C3 => "KEY_C3",
        tries.KEY_BTAB => "KEY_BTAB",
        tries.KEY_BEG => "KEY_BEG",
        tries.KEY_CANCEL => "KEY_CANCEL",
        tries.KEY_CLOSE => "KEY_CLOSE",
        tries.KEY_COMMAND => "KEY_COMMAND",
        tries.KEY_COPY => "KEY_COPY",
        tries.KEY_CREATE => "KEY_CREATE",
        tries.KEY_END => "KEY_END",
        tries.KEY_EXIT => "KEY_EXIT",
        tries.KEY_FIND => "KEY_FIND",
        tries.KEY_HELP => "KEY_HELP",
        tries.KEY_MARK => "KEY_MARK",
        tries.KEY_MESSAGE => "KEY_MESSAGE",
        tries.KEY_MOVE => "KEY_MOVE",
        tries.KEY_NEXT => "KEY_NEXT",
        tries.KEY_OPEN => "KEY_OPEN",
        tries.KEY_OPTIONS => "KEY_OPTIONS",
        tries.KEY_PREVIOUS => "KEY_PREVIOUS",
        tries.KEY_REDO => "KEY_REDO",
        tries.KEY_REFERENCE => "KEY_REFERENCE",
        tries.KEY_REFRESH => "KEY_REFRESH",
        tries.KEY_REPLACE => "KEY_REPLACE",
        tries.KEY_RESTART => "KEY_RESTART",
        tries.KEY_RESUME => "KEY_RESUME",
        tries.KEY_SAVE => "KEY_SAVE",
        tries.KEY_SBEG => "KEY_SBEG",
        tries.KEY_SCANCEL => "KEY_SCANCEL",
        tries.KEY_SCOMMAND => "KEY_SCOMMAND",
        tries.KEY_SCOPY => "KEY_SCOPY",
        tries.KEY_SCREATE => "KEY_SCREATE",
        tries.KEY_SDC => "KEY_SDC",
        tries.KEY_SDL => "KEY_SDL",
        tries.KEY_SELECT => "KEY_SELECT",
        tries.KEY_SEND => "KEY_SEND",
        tries.KEY_SEOL => "KEY_SEOL",
        tries.KEY_SEXIT => "KEY_SEXIT",
        tries.KEY_SFIND => "KEY_SFIND",
        tries.KEY_SHELP => "KEY_SHELP",
        tries.KEY_SHOME => "KEY_SHOME",
        tries.KEY_SIC => "KEY_SIC",
        tries.KEY_SLEFT => "KEY_SLEFT",
        tries.KEY_SMESSAGE => "KEY_SMESSAGE",
        tries.KEY_SMOVE => "KEY_SMOVE",
        tries.KEY_SNEXT => "KEY_SNEXT",
        tries.KEY_SOPTIONS => "KEY_SOPTIONS",
        tries.KEY_SPREVIOUS => "KEY_SPREVIOUS",
        tries.KEY_SPRINT => "KEY_SPRINT",
        tries.KEY_SREDO => "KEY_SREDO",
        tries.KEY_SREPLACE => "KEY_SREPLACE",
        tries.KEY_SRIGHT => "KEY_SRIGHT",
        tries.KEY_SRSUME => "KEY_SRSUME",
        tries.KEY_SSAVE => "KEY_SSAVE",
        tries.KEY_SSUSPEND => "KEY_SSUSPEND",
        tries.KEY_SUNDO => "KEY_SUNDO",
        tries.KEY_SUSPEND => "KEY_SUSPEND",
        tries.KEY_UNDO => "KEY_UNDO",
        tries.KEY_MOUSE => "KEY_MOUSE",
        tries.KEY_RESIZE => "KEY_RESIZE",
        tries.KEY_RESET => "KEY_RESET",
        tries.KEY_SRESET => "KEY_SRESET",
        else => null,
    };
}

var keyname_buffer: [32]u8 = undefined;

/// C's safe_keyname: -1 is the literal "-1", the generated key table names
/// key codes, and 0..255 use the byte representation. C additionally searches
/// the terminal's extended strings for a bound code; this build has no
/// extended key codes, so every other code, including KEY_MAX and above, is
/// NULL.
export fn keyname(code: c_int) callconv(.c) ?[*:0]const u8 {
    if (code == -1) return "-1";
    if (code >= tries.KEY_F0 and code <= tries.KEY_F0 + 63) {
        const text = std.fmt.bufPrint(&keyname_buffer, "KEY_F({d})", .{code - tries.KEY_F0}) catch
            return null;
        keyname_buffer[text.len] = 0;
        return keyname_buffer[0..text.len :0].ptr;
    }
    if (keyCodeName(code)) |name| return name;
    if (code < 0 or code > 255) return null;

    // Byte codes use C's unctrl-like representation with the meta prefix
    // (safe_keyname with _use_meta, the usual CS8/!ISTRIP terminal).
    const byte: u8 = @intCast(code);
    var index: usize = 0;
    var value = byte;
    if (value >= 0x80) {
        keyname_buffer[index] = 'M';
        keyname_buffer[index + 1] = '-';
        index += 2;
        value -= 0x80;
    }
    if (value == 0x7f) {
        keyname_buffer[index] = '^';
        keyname_buffer[index + 1] = '?';
        index += 2;
    } else if (value < 0x20) {
        keyname_buffer[index] = '^';
        keyname_buffer[index + 1] = value + '@';
        index += 2;
    } else {
        keyname_buffer[index] = value;
        index += 1;
    }
    keyname_buffer[index] = 0;
    return keyname_buffer[0..index :0].ptr;
}

export fn key_name(code: c_int) callconv(.c) ?[*:0]const u8 {
    return keyname(code);
}

// ---------------------------------------------------------------------------
// Miscellaneous
// ---------------------------------------------------------------------------

/// C ESCDELAY lives in data.zig's exported variable; wgetch reads it from
/// there on every call, so direct assignments and set_escdelay agree.
export fn get_escdelay() callconv(.c) c_int {
    return @import("data.zig").ESCDELAY;
}

export fn set_escdelay(value: c_int) callconv(.c) c_int {
    if (value < 0) return ERR;
    @import("data.zig").ESCDELAY = value;
    return OK;
}

/// Runtime trace mask, like C `_nc_tracing`.
var trace_mask: c_uint = 0;

export fn curses_trace(mask: c_uint) callconv(.c) c_uint {
    const previous = trace_mask;
    if (mask != 0) {
        trace_mask = mask;
    } else {
        const env = std.c.getenv("NCURSES_TRACE");
        trace_mask = trace_core.maskFromEnv(if (env) |value| std.mem.span(value) else null);
    }
    return previous;
}

/// Rotating buffers for _nc_visbuf, like C's `_nc_trace_buf` set.
var vis_buffers: [visbuf_core.num_buffers][1024]u8 = undefined;
var vis_cursor: usize = 0;

/// One escaped byte, following `_nc_vischar` in src/core/visbuf.zig.
fn visByte(buffer: []u8, used: *usize, byte: u8) void {
    if (used.* >= buffer.len) return;
    if (byte == '"' or byte == '\\') {
        if (used.* + 2 > buffer.len) return;
        buffer[used.*] = '\\';
        buffer[used.* + 1] = byte;
        used.* += 2;
    } else if (std.ascii.isPrint(byte)) {
        buffer[used.*] = byte;
        used.* += 1;
    } else {
        const escaped: []const u8 = switch (byte) {
            '\n' => "\\n",
            '\r' => "\\r",
            0x08 => "\\b",
            '\t' => "\\t",
            0x1b => "\\e",
            0x7f => "\\^?",
            else => if (byte < 0x20) {
                if (used.* + 3 > buffer.len) return;
                buffer[used.*] = '\\';
                buffer[used.* + 1] = '^';
                buffer[used.* + 2] = '@' + byte;
                used.* += 3;
                return;
            } else {
                // Non-ASCII byte: C's \%03lo of the byte value.
                if (used.* + 4 > buffer.len) return;
                buffer[used.*] = '\\';
                buffer[used.* + 1] = '0' + (byte / 64);
                buffer[used.* + 2] = '0' + ((byte / 8) % 8);
                buffer[used.* + 3] = '0' + (byte % 8);
                used.* += 4;
                return;
            },
        };
        if (used.* + escaped.len > buffer.len) return;
        @memcpy(buffer[used.*..][0..escaped.len], escaped);
        used.* += escaped.len;
    }
}

export fn _nc_visbuf(string: ?[*:0]const u8) callconv(.c) ?[*:0]const u8 {
    const index = vis_cursor;
    vis_cursor = (vis_cursor + 1) % vis_buffers.len;
    const buffer = &vis_buffers[index];

    var used: usize = 0;
    if (string) |text| {
        const bytes = std.mem.span(text);
        for (bytes) |byte| {
            if (used + 5 > buffer.len) break;
            visByte(buffer, &used, byte);
        }
    }
    buffer[used] = 0;
    return buffer[0..used :0].ptr;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Install a screen with a hand-built terminfo entry as the current screen.
/// The returned screen must be released with releaseScreen.
fn makeScreen(names: []const u8) !*Screen {
    const sp = try screen.newterm(testing.allocator, 24, 80);
    sp.termtype = .{ .names = names };
    lifecycle.setCurrentScreen(sp);
    return sp;
}

fn releaseScreen(sp: *Screen) void {
    lifecycle.setCurrentScreen(null);
    screen.delscreen(sp);
}

test "tiget queries resolve against the current screen" {
    const sp = try makeScreen("qc-term|query test");
    defer releaseScreen(sp);
    const term = &sp.termtype.?;

    term.booleans[capIndex("am", .boolean).?] = .on;
    term.booleans[capIndex("xenl", .boolean).?] = .off;
    term.numbers[capIndex("cols", .number).?] = 132;
    term.numbers[capIndex("lines", .number).?] = 43;
    term.strings[capIndex("cup", .string).?] = .{ .value = "\x1b[%i%p1%d;%p2%dH" };
    term.strings[capIndex("bel", .string).?] = .{ .value = "\x07" };

    try testing.expectEqual(@as(c_int, 1), tigetflag("am"));
    try testing.expectEqual(@as(c_int, 0), tigetflag("xenl"));
    // Wrong kinds and unknown names are -1.
    try testing.expectEqual(@as(c_int, ERR), tigetflag("cup"));
    try testing.expectEqual(@as(c_int, ERR), tigetflag("zz-none"));

    try testing.expectEqual(@as(c_int, 132), tigetnum("cols"));
    try testing.expectEqual(@as(c_int, 43), tigetnum("lines"));
    // Wrong kinds and unknown names are CANCELLED_NUMERIC (-2); an absent
    // numeric such as widcs is -1.
    try testing.expectEqual(@as(c_int, -2), tigetnum("am"));
    try testing.expectEqual(@as(c_int, ERR), tigetnum("widcs"));
    try testing.expectEqual(@as(c_int, -2), tigetnum("zz-none"));

    const cup = tigetstr("cup").?;
    try testing.expectEqualStrings("\x1b[%i%p1%d;%p2%dH", std.mem.span(cup));
    // The long name resolves to the same slot.
    try testing.expectEqual(cup, tigetstr("cursor_address").?);
    // Non-strings and unknown names are (char *)(-1); a found string that
    // is absent (rfi here) is NULL.
    try testing.expectEqual(@as(?[*:0]u8, null), tigetstr("smcup"));
    try testing.expectEqual(@as(usize, std.math.maxInt(usize)), @intFromPtr(tigetstr("cols").?));
    try testing.expectEqual(@as(?[*:0]u8, null), tigetstr("rfi"));
    try testing.expectEqual(@as(usize, std.math.maxInt(usize)), @intFromPtr(tigetstr("zz-none").?));

    try testing.expectEqualStrings("qc-term", std.mem.span(termname().?));
    try testing.expectEqualStrings("query test", std.mem.span(longname().?));
}

test "tiget queries with no screen take the C failure values" {
    lifecycle.setCurrentScreen(null);
    try testing.expectEqual(@as(c_int, ERR), tigetflag("am"));
    try testing.expectEqual(@as(c_int, -2), tigetnum("cols"));
    try testing.expectEqual(@as(usize, std.math.maxInt(usize)), @intFromPtr(tigetstr("cup").?));
    try testing.expectEqualStrings("", std.mem.span(termname().?));
    try testing.expectEqualStrings("", std.mem.span(longname().?));
}

test "extended capabilities resolve after the standard table" {
    const sp = try makeScreen("ext-term");
    defer releaseScreen(sp);
    const term = &sp.termtype.?;

    var booleans: [1]u8 = .{1};
    var numbers: [4]u8 = .{ 5, 0, 0, 0 };
    // str_count string offsets, then one name offset per capability:
    // "EXT" for the string, "eb", "en", "es" for the names.
    var offsets: [8]u8 = .{
        0, 0, // the string starts at table offset 0
        0, 0, // eb
        3, 0, // en
        6, 0, // es
    };
    term.extended = .{
        .magic = .magic2,
        .bool_count = 1,
        .num_count = 1,
        .str_count = 1,
        .str_usage = 4,
        .raw_booleans = &booleans,
        .raw_numbers = &numbers,
        .raw_offsets = &offsets,
        .string_table = "EXT\x00",
        .names_table = "eb\x00en\x00es\x00",
    };

    try testing.expectEqual(@as(c_int, 1), tigetflag("eb"));
    try testing.expectEqual(@as(c_int, 5), tigetnum("en"));
    try testing.expectEqualStrings("EXT", std.mem.span(tigetstr("es").?));
    try testing.expectEqual(@as(c_int, ERR), tigetflag("es"));
    try testing.expectEqual(@as(c_int, -2), tigetnum("eb"));
}

test "tparm expands variadic parameters" {
    const cup = "\x1b[%i%p1%d;%p2%dH";
    const result = tparm(cup, @as(c_int, 1), @as(c_int, 2)).?;
    try testing.expectEqualStrings("\x1b[2;3H", std.mem.span(result));

    const tiparm_result = tiparm("%p1%d-%p2%d", @as(c_int, 7), @as(c_int, 9)).?;
    try testing.expectEqualStrings("7-9", std.mem.span(tiparm_result));

    // Bare %d converts through the termcap hack.
    try testing.expectEqualStrings("5;10", std.mem.span(tparm("%d;%d", @as(c_int, 5), @as(c_int, 10)).?));

    // The static buffer is reused, so the previous result now reads newer text.
    const first = tparm("plain").?;
    _ = tparm("other");
    try testing.expectEqualStrings("other", std.mem.span(first));

    // A malformed format reports null.
    try testing.expectEqual(@as(?[*:0]u8, null), tparm("%q"));
    try testing.expectEqual(@as(?[*:0]u8, null), tparm("%p1%d%d", @as(c_int, 1)));
}

test "keyname covers byte codes and key codes" {
    try testing.expectEqualStrings("a", std.mem.span(keyname('a').?));
    try testing.expectEqualStrings("^A", std.mem.span(keyname(1).?));
    try testing.expectEqualStrings("^?", std.mem.span(keyname(0x7f).?));
    // Bytes above 127 take C's meta prefix when _use_meta is set.
    try testing.expectEqualStrings("M-^@", std.mem.span(keyname(0x80).?));
    try testing.expectEqualStrings("M- ", std.mem.span(keyname(0xa0).?));
    try testing.expectEqualStrings("KEY_UP", std.mem.span(keyname(tries.KEY_UP).?));
    try testing.expectEqualStrings("KEY_F(1)", std.mem.span(keyname(tries.KEY_F(1)).?));
    try testing.expectEqualStrings("KEY_MOUSE", std.mem.span(keyname(tries.KEY_MOUSE).?));
    try testing.expectEqualStrings("KEY_UP", std.mem.span(key_name(tries.KEY_UP).?));
    // C's safe_keyname returns "-1" for -1 and NULL for every other code it
    // has no name for: below zero, at KEY_MAX and above, and unnamed codes
    // between 256 and KEY_MAX.
    try testing.expectEqualStrings("-1", std.mem.span(keyname(-1).?));
    try testing.expectEqual(@as(?[*:0]const u8, null), keyname(-2));
    try testing.expectEqual(@as(?[*:0]const u8, null), keyname(256));
    try testing.expectEqual(@as(?[*:0]const u8, null), keyname(tries.KEY_MAX));
    try testing.expectEqual(@as(?[*:0]const u8, null), keyname(tries.KEY_MAX + 1));
    try testing.expectEqual(@as(?[*:0]const u8, null), keyname(2000));
}

test "escdelay round trips and rejects negatives" {
    const previous = get_escdelay();
    defer _ = set_escdelay(previous);
    try testing.expectEqual(@as(c_int, OK), set_escdelay(25));
    try testing.expectEqual(@as(c_int, 25), get_escdelay());
    try testing.expectEqual(@as(c_int, ERR), set_escdelay(-1));
    try testing.expectEqual(@as(c_int, 25), get_escdelay());
}

test "curses_trace returns the previous mask" {
    const previous = curses_trace(0);
    defer _ = curses_trace(previous);
    try testing.expectEqual(@as(c_uint, 0), curses_trace(0x20));
    try testing.expectEqual(@as(c_uint, 0x20), curses_trace(0x8));
}

test "_nc_visbuf escapes and rotates buffers" {
    const first = _nc_visbuf("plain").?;
    try testing.expectEqualStrings("plain", std.mem.span(first));
    const second = _nc_visbuf("a\nb\tc\x1b").?;
    try testing.expectEqualStrings("a\\nb\\tc\\e", std.mem.span(second));
    // The first buffer is untouched by the second call.
    try testing.expectEqualStrings("plain", std.mem.span(first));
    const third = _nc_visbuf("q\"\\").?;
    try testing.expectEqualStrings("q\\\"\\\\", std.mem.span(third));
    // A null string yields an empty buffer.
    try testing.expectEqualStrings("", std.mem.span(_nc_visbuf(null).?));
}

test "key definition family shares one trie" {
    const sp = try makeScreen("keys-term");
    defer {
        resetKeys();
        releaseScreen(sp);
    }
    const term = &sp.termtype.?;
    term.strings[capIndex("kcuu1", .string).?] = .{ .value = "\x1b[A" };

    // The terminfo key is present after the lazy bind.
    try testing.expectEqual(@as(c_int, 1), has_key(tries.KEY_UP));
    try testing.expectEqual(@as(c_int, tries.KEY_UP), key_defined("\x1b[A"));
    try testing.expectEqual(@as(c_int, 0), key_defined("\x1b[B"));

    try testing.expectEqual(@as(c_int, OK), define_key("\x1b[Z", tries.KEY_F(1)));
    try testing.expectEqual(@as(c_int, tries.KEY_F(1)), key_defined("\x1b[Z"));
    try testing.expectEqual(@as(c_int, 1), has_key(tries.KEY_F(1)));

    // A prefix of a longer sequence is -1, and cannot be defined.
    try testing.expectEqual(@as(c_int, -1), key_defined("\x1b["));
    try testing.expectEqual(@as(c_int, ERR), define_key("\x1b[", tries.KEY_HOME));

    const bound = keybound(tries.KEY_F(1), 0).?;
    try testing.expectEqualStrings("\x1b[Z", std.mem.span(bound));
    // keybound returns a malloc'd copy, so libc free accepts it; the internal
    // mapping stays owned by the module.
    std.c.free(@ptrCast(bound));
    const again = keybound(tries.KEY_F(1), 0).?;
    try testing.expectEqualStrings("\x1b[Z", std.mem.span(again));
    std.c.free(@ptrCast(again));

    // keyok reports the previous state.
    try testing.expectEqual(@as(c_int, cabi.TRUE), keyok(tries.KEY_F(1), false));
    try testing.expectEqual(@as(c_int, cabi.FALSE), keyok(tries.KEY_F(1), true));
    try testing.expectEqual(@as(c_int, ERR), keyok(0, true));

    // Zero removes by sequence, a null sequence removes by key.
    try testing.expectEqual(@as(c_int, OK), define_key("\x1b[Z", 0));
    try testing.expectEqual(@as(c_int, 0), key_defined("\x1b[Z"));
    try testing.expectEqual(@as(c_int, OK), define_key("\x1b[Y", tries.KEY_END));
    try testing.expectEqual(@as(c_int, OK), define_key(null, tries.KEY_END));
    try testing.expectEqual(@as(c_int, 0), key_defined("\x1b[Y"));
}

test "attribute helpers read the current terminal" {
    const sp = try makeScreen("attr-term");
    defer releaseScreen(sp);
    const term = &sp.termtype.?;
    term.strings[capIndex("bold", .string).?] = .{ .value = "\x1b[1m" };
    term.strings[capIndex("sgr0", .string).?] = .{ .value = "\x1b[m" };
    term.strings[capIndex("smul", .string).?] = .{ .value = "\x1b[4m" };

    try testing.expect(termattrs() & attr.A_BOLD != 0);
    try testing.expect(termattrs() & attr.A_UNDERLINE != 0);
    try testing.expect(termattrs() & attr.A_BLINK == 0);
    try testing.expectEqual(termattrs(), term_attrs());

    // No screen: C reports no attributes.
    lifecycle.setCurrentScreen(null);
    try testing.expectEqual(@as(cabi.chtype, attr.A_NORMAL), termattrs());
}

test "putp and friends reject a missing screen" {
    lifecycle.setCurrentScreen(null);
    try testing.expectEqual(@as(c_int, ERR), putp("x"));
    try testing.expectEqual(@as(c_int, ERR), beep());
    try testing.expectEqual(@as(c_int, ERR), flash());
    try testing.expectEqual(@as(c_int, OK), napms(0));
    try testing.expectEqual(@as(c_int, ERR), mvcur(0, 0, 1, 1));
    try testing.expectEqual(@as(c_char, 0), erasechar());
    try testing.expectEqual(@as(c_char, 0), killchar());
}

test "has_ic and has_il follow the insert and delete caps" {
    const sp = try makeScreen("pred-term");
    defer releaseScreen(sp);
    const term = &sp.termtype.?;

    try testing.expect(!has_ic());
    try testing.expect(!has_il());
    term.strings[capIndex("ich1", .string).?] = .{ .value = "\x1b[@" };
    term.strings[capIndex("dch1", .string).?] = .{ .value = "\x1b[P" };
    term.strings[capIndex("il1", .string).?] = .{ .value = "\x1b[L" };
    term.strings[capIndex("dl1", .string).?] = .{ .value = "\x1b[M" };
    try testing.expect(has_ic());
    try testing.expect(has_il());
}

test "mvcur emits a cursor-address sequence" {
    const sp = try makeScreen("move-term");
    defer releaseScreen(sp);
    const term = &sp.termtype.?;
    term.strings[capIndex("cup", .string).?] = .{ .value = "\x1b[%i%p1%d;%p2%dH" };

    var fds: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    sp.output_fd = fds[1];

    try testing.expectEqual(@as(c_int, OK), mvcur(-1, -1, 4, 8));
    var output: [64]u8 = undefined;
    const count = try std.posix.read(fds[0], &output);
    try testing.expectEqualStrings("\x1b[5;9H", output[0..count]);
}

//! Terminal mode and initialization-string helpers shared by tset and reset.
//!
//! Ports ncurses 6.4 `progs/reset_cmd.c` over the merged `tty/termios.zig`,
//! `tinfo/tparm.zig` and `tinfo/tputs.zig` modules. The mode fixups are pure
//! transforms of a Termios value (`resetMode`, `controlCharsTransform`,
//! `conversionsTransform`, `modeTransform`) with `apply` as the wrapper that
//! writes them back to a descriptor. Init strings are expanded with tparm and
//! sent through tputs to a caller-supplied writer.

const std = @import("std");
const builtin = @import("builtin");
const tt = @import("../tinfo/termtype.zig");
const termios = @import("../tty/termios.zig");
const tparm = @import("../tinfo/tparm.zig");
const tputs = @import("../tinfo/tputs.zig");
const helpers = @import("helpers.zig");

pub const Termios = termios.Termios;
pub const TermiosError = termios.TermiosError;

/// Control-character defaults from the platform's `<sys/ttydefaults.h>`,
/// which `reset_cmd.c` gets through `<termios.h>`.
pub const control_defaults = struct {
    pub const eof: u8 = 0x04; // ^D
    pub const erase: u8 = 0x7f; // DEL
    pub const intr: u8 = 0x03; // ^C
    pub const kill: u8 = 0x15; // ^U
    pub const lnext: u8 = 0x16; // ^V
    pub const reprint: u8 = 0x12; // ^R
    pub const quit: u8 = 0x1c; // ^\ (FS)
    pub const start: u8 = 0x11; // ^Q
    pub const stop: u8 = 0x13; // ^S
    pub const susp: u8 = 0x1a; // ^Z
    pub const discard: u8 = 0x0f; // ^O
    pub const werase: u8 = 0x17; // ^W
};

/// `_POSIX_VDISABLE`: 0 on Linux, 0377 on the BSDs and macOS.
const posix_vdisable: std.c.cc_t = if (builtin.os.tag == .linux) 0 else 0xff;

/// C's `DISABLED`: the value is unset either by the platform sentinel or by
/// a plain zero.
fn disabled(value: std.c.cc_t) bool {
    return value == posix_vdisable or value == 0;
}

// --- capability lookup -----------------------------------------------------

/// A standard or extended string capability, or null when absent.
pub fn capString(entry: *const tt.Termtype, name: []const u8) ?[]const u8 {
    const cap = helpers.lookupCap(entry, name) orelse return null;
    if (cap.kind != .string) return null;
    return if (cap.extended)
        entry.extended.?.string(cap.index).bytes()
    else
        entry.strings[cap.index].bytes();
}

/// A standard or extended numeric capability, or null when absent. The raw
/// value is returned so callers can apply C's `VALID_NUMERIC` themselves.
pub fn capNumber(entry: *const tt.Termtype, name: []const u8) ?i32 {
    const cap = helpers.lookupCap(entry, name) orelse return null;
    if (cap.kind != .number) return null;
    return if (cap.extended)
        entry.extended.?.number(cap.index)
    else
        entry.numbers[cap.index];
}

/// C's `VALID_BOOLEAN` check: true only for an explicit `on`.
pub fn capBool(entry: *const tt.Termtype, name: []const u8) bool {
    const cap = helpers.lookupCap(entry, name) orelse return false;
    if (cap.kind != .boolean) return false;
    return if (cap.extended)
        entry.extended.?.boolean(cap.index)
    else
        entry.booleans[cap.index].isTrue();
}

// --- termios flag helpers ---------------------------------------------------

fn FlagBits(comptime F: type) type {
    return @Int(.unsigned, @bitSizeOf(F));
}

fn flagBits(flags: anytype) FlagBits(@TypeOf(flags)) {
    return @bitCast(flags);
}

/// All bits of the named fields, for masking. Boolean fields become true,
/// integer fields all ones and enum fields their highest value; names the
/// platform's struct does not have are skipped.
fn flagMask(comptime F: type, comptime names: anytype) FlagBits(F) {
    var value: F = std.mem.zeroes(F);
    inline for (names) |name| {
        if (@hasField(F, name)) {
            const Field = @FieldType(F, name);
            switch (@typeInfo(Field)) {
                .bool => @field(value, name) = true,
                .int => @field(value, name) = std.math.maxInt(Field),
                .@"enum" => |info| @field(value, name) = @fromBackingInt(@intCast(
                    std.math.maxInt(info.tag_type),
                )),
                else => @compileError("unsupported termios flag field"),
            }
        }
    }
    return @bitCast(value);
}

fn cc(tty: *Termios, comptime name: []const u8) ?*std.c.cc_t {
    if (!@hasField(std.c.V, name)) return null;
    return &tty.cc[@backingInt(@field(std.c.V, name))];
}

/// C's `CHK`: keep a usable value, otherwise substitute the default.
fn checked(value: std.c.cc_t, default: u8) u8 {
    return if (disabled(value)) default else value;
}

fn resetChar(tty: *Termios, comptime name: []const u8, default: u8) void {
    const slot = cc(tty, name) orelse return;
    slot.* = checked(slot.*, default);
}

/// The control characters `reset_tty_settings` forces back to defaults.
/// `VFLUSH` shares the `VDISCARD` slot, so it is covered by the first line.
fn resetChars(tty: *Termios) void {
    resetChar(tty, "DISCARD", control_defaults.discard);
    resetChar(tty, "EOF", control_defaults.eof);
    resetChar(tty, "ERASE", control_defaults.erase);
    resetChar(tty, "ERASE2", control_defaults.werase);
    resetChar(tty, "INTR", control_defaults.intr);
    resetChar(tty, "KILL", control_defaults.kill);
    resetChar(tty, "LNEXT", control_defaults.lnext);
    resetChar(tty, "QUIT", control_defaults.quit);
    resetChar(tty, "REPRINT", control_defaults.reprint);
    resetChar(tty, "START", control_defaults.start);
    resetChar(tty, "STOP", control_defaults.stop);
    resetChar(tty, "SUSP", control_defaults.susp);
    resetChar(tty, "WERASE", control_defaults.werase);
}

/// Port of `reset_tty_settings`' pure part: restore a sane canonical mode
/// after a child program left the terminal in raw mode.
pub fn resetMode(current: Termios) Termios {
    var tty = current;
    resetChars(&tty);

    tty.iflag = @bitCast(flagBits(tty.iflag) & ~flagMask(std.c.tc_iflag_t, .{
        "IGNBRK", "PARMRK", "INPCK", "ISTRIP", "INLCR", "IGNCR", "IUCLC", "IXANY", "IXOFF",
    }));
    tty.iflag = @bitCast(flagBits(tty.iflag) | flagMask(std.c.tc_iflag_t, .{
        "BRKINT", "IGNPAR", "ICRNL", "IXON", "IMAXBEL",
    }));

    tty.oflag = @bitCast(flagBits(tty.oflag) & ~flagMask(std.c.tc_oflag_t, .{
        "OLCUC", "OCRNL", "ONOCR",  "ONLRET", "OFILL", "OFDEL",
        "NLDLY", "CRDLY", "TABDLY", "BSDLY",  "VTDLY", "FFDLY",
    }));
    tty.oflag = @bitCast(flagBits(tty.oflag) | flagMask(std.c.tc_oflag_t, .{ "OPOST", "ONLCR" }));

    tty.cflag = @bitCast(flagBits(tty.cflag) & ~flagMask(std.c.tc_cflag_t, .{
        "CSIZE", "CSTOPB", "PARENB", "PARODD", "CLOCAL",
    }));
    tty.cflag.CSIZE = .CS8;
    tty.cflag.CREAD = true;

    // reset_cmd.c tests `ECHOPTR`, a misspelling of ECHOPRT, so the real
    // flag is never cleared; the port keeps that behavior.
    tty.lflag = @bitCast(flagBits(tty.lflag) & ~flagMask(std.c.tc_lflag_t, .{
        "ECHONL", "NOFLSH", "TOSTOP", "XCASE",
    }));
    tty.lflag = @bitCast(flagBits(tty.lflag) | flagMask(std.c.tc_lflag_t, .{
        "ISIG", "ICANON", "ECHO", "ECHOE", "ECHOK", "ECHOCTL", "ECHOKE",
    }));
    return tty;
}

/// C's `default_erase`, loosely based on the BSD4.4 logic: the backspace key
/// from the entry when the terminal overstrikes, otherwise DEL.
fn defaultErase(entry: *const tt.Termtype) u8 {
    if (capBool(entry, "over_strike")) {
        if (capString(entry, "key_backspace")) |kbs| {
            if (kbs.len == 1) return kbs[0];
        }
    }
    return control_defaults.erase;
}

/// Port of `set_control_chars`: restore erase, interrupt and kill, keeping a
/// usable current value unless the caller named one.
pub fn controlCharsTransform(
    entry: *const tt.Termtype,
    current: Termios,
    erase: ?u8,
    intr: ?u8,
    kill: ?u8,
) Termios {
    var tty = current;
    if (cc(&tty, "ERASE")) |slot| {
        if (disabled(slot.*) or erase != null) {
            slot.* = erase orelse defaultErase(entry);
        }
    }
    if (cc(&tty, "INTR")) |slot| {
        if (disabled(slot.*) or intr != null) {
            slot.* = intr orelse control_defaults.intr;
        }
    }
    if (cc(&tty, "KILL")) |slot| {
        if (disabled(slot.*) or kill != null) {
            slot.* = kill orelse control_defaults.kill;
        }
    }
    return tty;
}

/// Port of `set_conversions`: set the parity, tab, return, echo and case
/// conversions the entry implies.
pub fn conversionsTransform(entry: *const tt.Termtype, current: Termios) Termios {
    var tty = current;
    tty.oflag.ONLCR = true;
    tty.iflag.ICRNL = true;
    tty.lflag.ECHO = true;
    if (@hasField(std.c.tc_oflag_t, "OXTABS")) tty.oflag.OXTABS = true;

    // "Newline, not linefeed": the terminal translates by itself.
    if (capString(entry, "newline")) |newline| {
        if (newline.len == 1 and newline[0] == '\n') {
            tty.oflag.ONLCR = false;
            tty.iflag.ICRNL = false;
        }
    }
    if (@hasField(std.c.tc_oflag_t, "OXTABS") and
        capString(entry, "set_tab") != null and
        capString(entry, "clear_all_tabs") != null)
    {
        tty.oflag.OXTABS = false;
    }
    tty.lflag.ECHOE = true;
    tty.lflag.ECHOK = true;
    return tty;
}

pub const ModeOptions = struct {
    /// Run the `reset_tty_settings` fixups (invoked as reset).
    reset: bool = false,
    /// Run `set_control_chars`.
    control_chars: bool = true,
    erase: ?u8 = null,
    intr: ?u8 = null,
    kill: ?u8 = null,
};

/// The full mode computation tset performs: the reset fixups, then the
/// control characters and conversions.
pub fn modeTransform(
    entry: *const tt.Termtype,
    current: Termios,
    options: ModeOptions,
) Termios {
    var mode = current;
    if (options.reset) mode = resetMode(mode);
    if (options.control_chars) {
        mode = controlCharsTransform(entry, mode, options.erase, options.intr, options.kill);
    }
    return conversionsTransform(entry, mode);
}

/// Apply a computed mode through the merged termios wrapper.
pub fn apply(fd: std.posix.fd_t, mode: Termios) TermiosError!void {
    return termios.apply(fd, mode);
}

// --- baud rate -------------------------------------------------------------

extern "c" fn cfgetospeed(termios_p: *const std.c.termios) std.c.speed_t;

/// The numeric baud rate a termios speed stands for, decoded from the
/// platform's `B<rate>` tag names.
pub fn baudRate(speed: std.c.speed_t) u32 {
    return switch (@typeInfo(std.c.speed_t)) {
        .@"enum" => |info| blk: {
            const raw = @backingInt(speed);
            inline for (info.field_names, info.field_values) |name, value| {
                if (value == raw) {
                    if (baudFromName(name)) |baud| break :blk baud;
                }
            }
            break :blk 0;
        },
        .int => @intCast(speed),
        else => 0,
    };
}

/// Parse a `B9600`-style tag name into 9600. Aliases without digits (`EXTA`)
/// yield null.
fn baudFromName(name: []const u8) ?u32 {
    if (name.len < 2 or name[0] != 'B') return null;
    var value: u32 = 0;
    for (name[1..]) |ch| {
        if (ch < '0' or ch > '9') return null;
        value = value * 10 + (ch - '0');
    }
    return value;
}

/// C's `ospeed = cfgetospeed(&mode)` reduced to bits per second.
pub fn outputSpeed(mode: Termios) u32 {
    return baudRate(cfgetospeed(&mode));
}

// --- init strings ----------------------------------------------------------

pub const WindowSize = struct {
    rows: i32 = 0,
    cols: i32 = 0,
};

const supports_winsize = switch (builtin.os.tag) {
    .linux, .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

const ioctl_get_winsize: c_ulong = switch (builtin.os.tag) {
    .linux => 0x5413,
    .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .netbsd, .openbsd, .dragonfly => 0x40087468,
    else => 0,
};

const ioctl_set_winsize: c_ulong = switch (builtin.os.tag) {
    .linux => 0x5414,
    .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .netbsd, .openbsd, .dragonfly => 0x80087467,
    else => 0,
};

/// The libc ioctl takes an unsigned long request on the platforms handled
/// here; std.c's declaration narrows it to c_int, which cannot hold the
/// Darwin values.
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

/// Port of `set_window_size`: keep the kernel size when it is set, otherwise
/// push the terminfo-derived size into it, and report the effective size.
pub fn windowSize(fd: std.posix.fd_t, size: WindowSize) WindowSize {
    if (!supports_winsize) return size;
    var winsize: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    _ = ioctl(fd, ioctl_get_winsize, &winsize);
    if (winsize.row == 0 and winsize.col == 0) {
        if (size.rows > 0 and size.cols > 0) {
            winsize.row = @intCast(size.rows);
            winsize.col = @intCast(size.cols);
            _ = ioctl(fd, ioctl_set_winsize, &winsize);
        }
    } else if (winsize.row > 0 and winsize.col > 0) {
        return .{ .rows = winsize.row, .cols = winsize.col };
    }
    return size;
}

/// The pre-init output fixup `send_init_strings` performs: when the old
/// settings carry output delays, keep only those bits and write the result
/// back before the init strings. Returns null when nothing would change.
pub fn preInitMode(old: Termios) ?Termios {
    const delay_mask = flagMask(std.c.tc_oflag_t, .{ "ONLCR", "OCRNL", "ONLRET" }) |
        tabDelayBits();
    if (flagBits(old.oflag) & delay_mask == 0) return null;
    var adjusted = old;
    adjusted.oflag = @bitCast(flagBits(old.oflag) & delay_mask);
    return adjusted;
}

/// `TAB3`'s bits: the BSDs spell it `OXTABS`, Linux uses the top of TABDLY.
fn tabDelayBits() FlagBits(std.c.tc_oflag_t) {
    var value: std.c.tc_oflag_t = std.mem.zeroes(std.c.tc_oflag_t);
    if (@hasField(std.c.tc_oflag_t, "OXTABS")) {
        value.OXTABS = true;
    } else if (@hasField(std.c.tc_oflag_t, "TABDLY")) {
        value.TABDLY = std.math.maxInt(@FieldType(std.c.tc_oflag_t, "TABDLY"));
    }
    return @bitCast(value);
}

/// The `pad` capability's padding character, which setupterm exposes as the
/// global `PC`.
pub fn padCharacter(entry: *const tt.Termtype) u8 {
    const pad = capString(entry, "pad") orelse return 0;
    return if (pad.len > 0) pad[0] else 0;
}

pub const ProgramRunner = struct {
    context: ?*anyopaque = null,
    exec: *const fn (context: ?*anyopaque, command: []const u8) void,
};

pub const InitOptions = struct {
    /// Invoked as reset: use the reset strings and file where present.
    reset: bool = false,
    /// Output speed for padding, from `outputSpeed`.
    baud_rate: u32 = 9600,
    /// C's global `PC`: the padding character (NUL by default).
    pad_char: ?u8 = 0,
    /// Terminal width, from the `columns` capability or the kernel size.
    columns: i32 = 80,
    /// Runs the `init_prog` command; the library never executes one itself.
    program: ?ProgramRunner = null,
};

pub const InitError = std.Io.Writer.Error || tparm.FormatError || std.Io.Dir.ReadFileAllocError;

/// Port of `send_init_strings`: emit the terminal's initialization (or reset)
/// strings, margins and tab stops to `writer`. Returns whether anything was
/// sent, which the caller answers with a newline and a settle delay.
pub fn sendInitStrings(
    allocator: std.mem.Allocator,
    io: std.Io,
    entry: *const tt.Termtype,
    options: InitOptions,
    writer: *std.Io.Writer,
) InitError!bool {
    var need_flush = false;
    const out = tputsOptions(entry, options);

    if (options.program) |runner| {
        if (capString(entry, "init_prog")) |command| runner.exec(runner.context, command);
    }

    if (try sentString(writer, chosen(entry, options.reset, "reset_1string", "init_1string"), out)) {
        need_flush = true;
    }
    if (try sentString(writer, chosen(entry, options.reset, "reset_2string", "init_2string"), out)) {
        need_flush = true;
    }

    if (capString(entry, "clear_margins")) |mgc| {
        if (try sentString(writer, mgc, out)) need_flush = true;
    } else if (capString(entry, "set_lr_margin")) |smglr| {
        if (try sentParm(allocator, writer, smglr, &.{
            .{ .number = 0 },
            .{ .number = options.columns - 1 },
        }, out)) need_flush = true;
    } else if (capString(entry, "set_left_margin_parm") != null and
        capString(entry, "set_right_margin_parm") != null)
    {
        if (try sentParm(allocator, writer, capString(entry, "set_left_margin_parm").?, &.{
            .{ .number = 0 },
        }, out)) need_flush = true;
        if (try sentParm(allocator, writer, capString(entry, "set_right_margin_parm").?, &.{
            .{ .number = options.columns - 1 },
        }, out)) need_flush = true;
    } else if (capString(entry, "set_left_margin") != null and
        capString(entry, "set_right_margin") != null)
    {
        if (try toLeftMargin(writer, entry, out)) need_flush = true;
        if (try sentString(writer, capString(entry, "set_left_margin"), out)) need_flush = true;
        if (capString(entry, "parm_right_cursor")) |cuf| {
            if (try sentParm(allocator, writer, cuf, &.{
                .{ .number = options.columns - 1 },
            }, out)) need_flush = true;
        } else {
            var i: i32 = 0;
            while (i < options.columns - 1) : (i += 1) {
                try writer.writeByte(' ');
                need_flush = true;
            }
        }
        if (try sentString(writer, capString(entry, "set_right_margin"), out)) need_flush = true;
        if (try toLeftMargin(writer, entry, out)) need_flush = true;
    }

    if (try resetTabstops(writer, entry, options.columns, out)) need_flush = true;

    if (try catFile(allocator, io, writer, chosen(entry, options.reset, "reset_file", "init_file"))) {
        need_flush = true;
    }

    if (try sentString(writer, chosen(entry, options.reset, "reset_3string", "init_3string"), out)) {
        need_flush = true;
    }

    return need_flush;
}

/// The reset capability when invoked as reset and it exists, else the init
/// one: `(use_reset && reset_x != 0) ? reset_x : init_x`.
fn chosen(
    entry: *const tt.Termtype,
    reset: bool,
    reset_name: []const u8,
    init_name: []const u8,
) ?[]const u8 {
    if (reset) {
        if (capString(entry, reset_name)) |value| return value;
    }
    return capString(entry, init_name);
}

/// tputs options matching the C program's globals: `PC` as the padding
/// character, `ospeed` as the rate and `xon_xoff`/`padding_baud_rate` for the
/// normal-delay switch.
fn tputsOptions(entry: *const tt.Termtype, options: InitOptions) tputs.Options {
    const padding_baud = capNumber(entry, "padding_baud_rate") orelse 0;
    return .{
        .affcnt = 0,
        .pad_char = options.pad_char,
        .baud_rate = options.baud_rate,
        .padding = !capBool(entry, "xon_xoff") and
            options.baud_rate >= @as(u32, @intCast(@max(padding_baud, 0))),
    };
}

fn sentString(
    writer: *std.Io.Writer,
    text: ?[]const u8,
    options: tputs.Options,
) std.Io.Writer.Error!bool {
    const value = text orelse return false;
    try tputs.tputs(writer, value, options);
    return true;
}

/// Expand a parameterized capability with tparm and send the result through
/// tputs, as `TIPARM_n` plus `sent_string` does in C.
fn sentParm(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    format: []const u8,
    params: []const tparm.Value,
    options: tputs.Options,
) tparm.Error!bool {
    var expanded: std.Io.Writer.Allocating = .init(allocator);
    defer expanded.deinit();
    try tparm.expand(&expanded.writer, format, params);
    try tputs.tputs(writer, expanded.written(), options);
    return true;
}

fn toLeftMargin(
    writer: *std.Io.Writer,
    entry: *const tt.Termtype,
    options: tputs.Options,
) std.Io.Writer.Error!bool {
    if (capString(entry, "carriage_return")) |cr| {
        try tputs.tputs(writer, cr, options);
    } else {
        try writer.writeByte('\r');
    }
    return true;
}

/// Port of `reset_tabstops`: reprogram hardware tab stops from the `it`,
/// `hts` and `tbc` capabilities. Returns whether any were set.
fn resetTabstops(
    writer: *std.Io.Writer,
    entry: *const tt.Termtype,
    columns: i32,
    options: tputs.Options,
) std.Io.Writer.Error!bool {
    const init_tabs = capNumber(entry, "init_tabs") orelse return false;
    if (init_tabs == 8 or init_tabs < 0) return false;
    const set_tab = capString(entry, "set_tab") orelse return false;
    const clear_all_tabs = capString(entry, "clear_all_tabs") orelse return false;

    _ = try toLeftMargin(writer, entry, options);
    try tputs.tputs(writer, clear_all_tabs, options);
    if (init_tabs > 1) {
        var tabs = init_tabs;
        if (tabs > columns) tabs = columns;
        var c: i32 = tabs;
        while (c < columns) : (c += tabs) {
            try writer.splatByteAll(' ', @intCast(tabs));
            try tputs.tputs(writer, set_tab, options);
        }
        _ = try toLeftMargin(writer, entry, options);
    }
    return true;
}

/// Port of `cat_file`: copy the init or reset file to the writer. Returns
/// whether any bytes were sent.
fn catFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    path: ?[]const u8,
) InitError!bool {
    const file = path orelse return false;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .unlimited);
    defer allocator.free(bytes);
    try writer.writeAll(bytes);
    return bytes.len != 0;
}

// --- diagnostics -----------------------------------------------------------

/// Port of `print_tty_chars`: report erase, kill and interrupt changes.
pub fn printTtyChars(
    entry: *const tt.Termtype,
    old: Termios,
    new: Termios,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try showTtyChange(writer, entry, old, new, "Erase", .ERASE, control_defaults.erase);
    try showTtyChange(writer, entry, old, new, "Kill", .KILL, control_defaults.kill);
    try showTtyChange(writer, entry, old, new, "Interrupt", .INTR, control_defaults.intr);
}

fn showTtyChange(
    writer: *std.Io.Writer,
    entry: *const tt.Termtype,
    old: Termios,
    new: Termios,
    name: []const u8,
    comptime which: std.c.V,
    default: u8,
) std.Io.Writer.Error!void {
    const index = @backingInt(which);
    const older = old.cc[index];
    const newer = new.cc[index];
    if (older == newer and older == default) return;

    try writer.print("{s} {s} ", .{ name, if (older == newer) "is" else "set to" });
    if (disabled(newer)) {
        try writer.writeAll("undef.\n");
    } else if (newer == 0o177) {
        try writer.writeAll("delete.\n");
    } else if (capString(entry, "key_backspace")) |kbs| {
        if (kbs.len == 1 and newer == kbs[0]) {
            try writer.writeAll("backspace.\n");
            return;
        }
        try writeCharName(writer, newer);
    } else {
        try writeCharName(writer, newer);
    }
}

fn writeCharName(writer: *std.Io.Writer, value: u8) std.Io.Writer.Error!void {
    if (value < 0o40) {
        const named = value ^ 0o100;
        try writer.print("control-{c} (^{c}).\n", .{ named, named });
    } else {
        try writer.print("{c}.\n", .{value});
    }
}

const testing = std.testing;
const parse = @import("../tinfo/parse.zig");

fn baseMode() Termios {
    var tty: Termios = std.mem.zeroes(Termios);
    tty.iflag.IGNBRK = true;
    tty.iflag.PARMRK = true;
    tty.oflag.OPOST = false;
    tty.oflag.ONLCR = false;
    tty.lflag.ECHONL = true;
    tty.lflag.ISIG = false;
    tty.cc[@backingInt(std.c.V.ERASE)] = 0; // disabled
    tty.cc[@backingInt(std.c.V.INTR)] = 'x';
    tty.cc[@backingInt(std.c.V.KILL)] = posix_vdisable;
    return tty;
}

test "resetMode restores sane flags and control characters" {
    const mode = resetMode(baseMode());

    try testing.expect(!mode.iflag.IGNBRK);
    try testing.expect(!mode.iflag.PARMRK);
    try testing.expect(mode.iflag.BRKINT);
    try testing.expect(mode.iflag.IGNPAR);
    try testing.expect(mode.iflag.ICRNL);
    try testing.expect(mode.iflag.IXON);

    try testing.expect(mode.oflag.OPOST);
    try testing.expect(mode.oflag.ONLCR);

    try testing.expectEqual(std.c.CSIZE.CS8, mode.cflag.CSIZE);
    try testing.expect(mode.cflag.CREAD);

    try testing.expect(mode.lflag.ISIG);
    try testing.expect(mode.lflag.ICANON);
    try testing.expect(mode.lflag.ECHO);
    try testing.expect(!mode.lflag.ECHONL);

    // Disabled entries get the platform default, usable ones are kept.
    try testing.expectEqual(control_defaults.erase, mode.cc[@backingInt(std.c.V.ERASE)]);
    try testing.expectEqual(@as(std.c.cc_t, 'x'), mode.cc[@backingInt(std.c.V.INTR)]);
    try testing.expectEqual(control_defaults.kill, mode.cc[@backingInt(std.c.V.KILL)]);
}

/// Build a Termtype from terminfo source text. The arena keeps the borrowed
/// strings alive after the resolver's frees become no-ops.
fn fixtureEntry(arena: std.mem.Allocator, source: []const u8) !tt.Termtype {
    const entries = try parse.parseSource(arena, source);
    var resolver = try parse.Resolver.init(arena, entries);
    return resolver.resolveIndex(0);
}

const fixture_source =
    "zz-fixture|fixture terminal,\n" ++
    "\tcols#80,\n" ++
    "\tit#8,\n" ++
    "\tis1=I1,\n" ++
    "\tis2=I2,\n" ++
    "\tis3=I3,\n" ++
    "\trs1=R1,\n" ++
    "\trs2=R2,\n" ++
    "\tcr=\\r,\n" ++
    "\tnel=\\n,\n" ++
    "\thts=\\EH,\n" ++
    "\ttbc=\\E[3g,\n" ++
    "\tkbs=^?,\n" ++
    "\tos,\n";

test "conversions follow the newline and tab capabilities" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry = try fixtureEntry(arena, fixture_source);

    const mode = conversionsTransform(&entry, std.mem.zeroes(Termios));
    // nw is a plain LF, so the terminal does the translation itself.
    try testing.expect(!mode.oflag.ONLCR);
    try testing.expect(!mode.iflag.ICRNL);
    try testing.expect(mode.lflag.ECHO);
    try testing.expect(mode.lflag.ECHOE);
    try testing.expect(mode.lflag.ECHOK);
    if (@hasField(std.c.tc_oflag_t, "OXTABS")) {
        // hts and tbc are both present.
        try testing.expect(!mode.oflag.OXTABS);
    }
}

test "conversions keep CR/NL translation without a newline capability" {
    const entry: tt.Termtype = .{};
    const mode = conversionsTransform(&entry, std.mem.zeroes(Termios));
    try testing.expect(mode.oflag.ONLCR);
    try testing.expect(mode.iflag.ICRNL);
    try testing.expect(mode.lflag.ECHO);
}

test "controlChars keeps usable characters and fills disabled ones" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry = try fixtureEntry(
        arena,
        "zz-erase|erase fixture,\n" ++
            "\tos,\n" ++
            "\tkbs=^H,\n",
    );

    var base: Termios = std.mem.zeroes(Termios);
    base.cc[@backingInt(std.c.V.ERASE)] = 0; // disabled
    base.cc[@backingInt(std.c.V.INTR)] = 'z'; // usable
    base.cc[@backingInt(std.c.V.KILL)] = 0; // disabled

    // over_strike plus a one-byte backspace makes ^H the erase default.
    const filled = controlCharsTransform(&entry, base, null, null, null);
    try testing.expectEqual(@as(std.c.cc_t, 8), filled.cc[@backingInt(std.c.V.ERASE)]);
    try testing.expectEqual(@as(std.c.cc_t, 'z'), filled.cc[@backingInt(std.c.V.INTR)]);
    try testing.expectEqual(control_defaults.kill, filled.cc[@backingInt(std.c.V.KILL)]);

    // An explicit value wins over the current one.
    const overridden = controlCharsTransform(&entry, base, 'q', 'w', 'e');
    try testing.expectEqual(@as(std.c.cc_t, 'q'), overridden.cc[@backingInt(std.c.V.ERASE)]);
    try testing.expectEqual(@as(std.c.cc_t, 'w'), overridden.cc[@backingInt(std.c.V.INTR)]);
    try testing.expectEqual(@as(std.c.cc_t, 'e'), overridden.cc[@backingInt(std.c.V.KILL)]);
}

test "sendInitStrings emits the init strings in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry = try fixtureEntry(arena, fixture_source);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const sent = try sendInitStrings(arena, testing.io, &entry, .{ .columns = 80 }, &out.writer);
    try testing.expect(sent);
    try testing.expectEqualStrings("I1I2I3", out.written());
}

test "sendInitStrings prefers reset strings when invoked as reset" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry = try fixtureEntry(arena, fixture_source);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try sendInitStrings(arena, testing.io, &entry, .{ .reset = true, .columns = 80 }, &out.writer);
    // rs3 is absent, so reset falls back to is3.
    try testing.expectEqualStrings("R1R2I3", out.written());
}

test "sendInitStrings reprograms hardware tab stops" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry = try fixtureEntry(
        arena,
        "zz-tabs|tab fixture,\n" ++
            "\tit#4,\n" ++
            "\thts=\\t,\n" ++
            "\ttbc=T,\n" ++
            "\tcr=\\r,\n",
    );

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const sent = try sendInitStrings(arena, testing.io, &entry, .{ .columns = 10 }, &out.writer);
    try testing.expect(sent);
    try testing.expectEqualStrings("\rT    \t    \t\r", out.written());
}

test "sendInitStrings pads only when xon_xoff allows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = try fixtureEntry(arena, "zz-pad|pad fixture,\n\tis2=A$<1>B,\n");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try sendInitStrings(arena, testing.io, &plain, .{ .baud_rate = 9600 }, &out.writer);
    // 1 ms at 9600 baud is one NUL.
    try testing.expectEqualStrings("A\x00B", out.written());

    const xon = try fixtureEntry(arena, "zz-pad-x|pad fixture,\n\tis2=A$<1>B,\n\txon,\n");
    var xon_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer xon_out.deinit();
    _ = try sendInitStrings(arena, testing.io, &xon, .{ .baud_rate = 9600 }, &xon_out.writer);
    try testing.expectEqualStrings("AB", xon_out.written());
}

test "preInitMode narrows output flags before init strings" {
    var base: Termios = std.mem.zeroes(Termios);
    base.oflag.OPOST = true;
    base.oflag.ONLCR = true;
    base.oflag.OCRNL = true;

    const adjusted = preInitMode(base).?;
    try testing.expect(!adjusted.oflag.OPOST);
    try testing.expect(adjusted.oflag.ONLCR);
    try testing.expect(adjusted.oflag.OCRNL);

    try testing.expect(preInitMode(std.mem.zeroes(Termios)) == null);
}

test "outputSpeed decodes the platform speed tags" {
    try testing.expectEqual(@as(u32, 9600), baudRate(.B9600));
    try testing.expectEqual(@as(u32, 0), baudRate(.B0));
}

test "modeTransform composes the three fixups" {
    const entry: tt.Termtype = .{};
    const base = baseMode();
    const combined = modeTransform(&entry, base, .{ .reset = true });
    const manual = conversionsTransform(
        &entry,
        controlCharsTransform(&entry, resetMode(base), null, null, null),
    );
    try testing.expectEqualSlices(u8, std.mem.asBytes(&manual), std.mem.asBytes(&combined));

    // Without the reset step the original flags survive.
    const plain = modeTransform(&entry, base, .{});
    try testing.expect(plain.iflag.IGNBRK);
}

test "apply reports a non-terminal descriptor" {
    const fd = std.c.open("/dev/null", .{});
    try testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try testing.expectError(error.NotATerminal, apply(fd, std.mem.zeroes(Termios)));
}

test "printTtyChars reports changed control characters" {
    var old: Termios = std.mem.zeroes(Termios);
    var new: Termios = std.mem.zeroes(Termios);
    old.cc[@backingInt(std.c.V.ERASE)] = 'a';
    new.cc[@backingInt(std.c.V.ERASE)] = 0o177;
    old.cc[@backingInt(std.c.V.KILL)] = control_defaults.kill;
    new.cc[@backingInt(std.c.V.KILL)] = control_defaults.kill;
    old.cc[@backingInt(std.c.V.INTR)] = control_defaults.intr;
    new.cc[@backingInt(std.c.V.INTR)] = control_defaults.intr;

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const entry: tt.Termtype = .{};
    try printTtyChars(&entry, old, new, &out.writer);
    try testing.expectEqualStrings("Erase set to delete.\n", out.written());
}

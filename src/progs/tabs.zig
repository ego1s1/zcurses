//! `tabs`: set terminal hard-tabstops.
//!
//! Ports the tab-stop setting path of ncurses `progs/tabs.c`: build a tab-stop
//! list (predefined formats, an explicit list, or the default `-8` interval),
//! reset the terminal's tabs, optionally set a left margin, then walk the list
//! emitting spaces and `set_tab`. When stdout is a terminal the output flag
//! `OCRNL` is cleared for the duration so a bare `\r` is not translated, and
//! the original settings are restored afterwards.
//!
//! `decodeTabs`, `doTabs`, `ansiClearTabs` and `noCarriageReturn` are the
//! testable pure core; `run` drives the merged terminfo reader and tputs;
//! `main` is the CLI wrapper.

const std = @import("std");
const tt = @import("../tinfo/termtype.zig");
const setup = @import("../tinfo/setup.zig");
const tparm = @import("../tinfo/tparm.zig");
const tputs = @import("../tinfo/tputs.zig");
const termios = @import("../tty/termios.zig");
const tty_settings = @import("tty_settings.zig");

// Capability indexes from the generated term.h table (see src/gen/caps).
const CLEAR_ALL_TABS = 4; // tbc
const COLUMNS = 0; // cols
const COLUMN_ADDRESS = 8; // hpa
const PARM_RIGHT_CURSOR = 112; // cuf
const SET_TAB = 132; // hts
const CLEAR_MARGINS = 270; // mgc
const SET_LEFT_MARGIN = 271; // smgl
const SET_LEFT_MARGIN_PARM = 342; // smglp
const SET_RIGHT_MARGIN_PARM = 343; // smgrp
const SET_LR_MARGIN = 368; // smglr

pub const version = "ncurses 6.4.0";

pub const Options = struct {
    /// Tab list after `add_to_tab_list` folding; null means the default `8`.
    tab_list: ?[]const u8 = null,
    /// Left margin, `-1` when unset.
    margin: i32 = -1,
    /// `-d`: show the ruler and expected/actual stops.
    debug: bool = false,
    /// `-n`: do not modify the terminal.
    no_op: bool = false,
    /// Terminal type; null reads TERM.
    term: ?[]const u8 = null,
    /// Diagnostics destination; null discards them.
    log: ?*std.Io.Writer = null,
};

pub const RunError = setup.SetupError || tputs.TgotoError || error{
    CannotResetTabs,
    CannotSetTabs,
    IllegalTabList,
    TabStopsNotIncreasing,
    OutOfMemory,
};

/// Drive the ported tabs path. `writer` receives everything C writes to
/// stdout; `tty` is the saved terminal settings used for the OCRNL window, and
/// `stdout_is_tty` mirrors C's `isatty(STDOUT_FILENO)` check.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: setup.Env,
    options: Options,
    writer: *std.Io.Writer,
    tty: ?*tty_settings.TtySettings,
    stdout_is_tty: bool,
) RunError!void {
    const entry = try setup.setupTerm(allocator, io, env, options.term);

    var max_cols: i32 = if (entry.numbers[COLUMNS] > 0) entry.numbers[COLUMNS] else 80;
    if (options.margin > 0) max_cols -= options.margin;

    const clear_all_tabs = entry.stringBytes(CLEAR_ALL_TABS) orelse {
        logMessage(options.log, "tabs: terminal type '{s}' cannot reset tabs\n", .{
            options.term orelse "TERM",
        });
        return error.CannotResetTabs;
    };
    const set_tab = entry.stringBytes(SET_TAB) orelse {
        logMessage(options.log, "tabs: terminal type '{s}' cannot set tabs\n", .{
            options.term orelse "TERM",
        });
        return error.CannotSetTabs;
    };

    const tab_list = options.tab_list orelse "8";
    if (tabListProblem(tab_list)) |problem| {
        switch (problem) {
            .unexpected_character => |ch| logMessage(
                options.log,
                "tabs: unexpected character found '{c}'\n",
                .{ch},
            ),
            .trailing_comma => logMessage(
                options.log,
                "tabs: trailing comma found '{s}'\n",
                .{tab_list},
            ),
        }
        return error.IllegalTabList;
    }

    var margin = options.margin;
    var new_line: []const u8 = "\n";
    var change_tty = false;
    defer if (change_tty) {
        if (tty) |settings| settings.restore();
    };

    if (!options.no_op) {
        if (stdout_is_tty) {
            if (tty) |settings| {
                const changed = noCarriageReturn(settings.original);
                settings.update(&settings.original, &changed);
                change_tty = true;
                new_line = "\r\n";
            }
        }
        if (!ansiClearTabs(clear_all_tabs)) try writer.writeByte('\r');
        try tputs.tputs(writer, clear_all_tabs, .{ .affcnt = 1 });
    }

    if (margin >= 0) {
        try writer.writeByte('\r');
        if (margin > 0) {
            // Reset an existing margin first, to reduce problems moving left
            // of the current one.
            if (try doSetMargin(allocator, writer, &entry, 0, max_cols, options.no_op)) {
                try writer.writeByte('\r');
            }
        }
        if (try doSetMargin(allocator, writer, &entry, margin, max_cols, options.no_op)) {
            margin = -1;
        }
    }

    const decoded = decodeTabs(allocator, tab_list, margin, max_cols) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotIncreasing => {
            logMessage(options.log, "tabs: tab-stops are not in increasing order\n", .{});
            return error.TabStopsNotIncreasing;
        },
    };
    defer allocator.free(decoded);

    if (!options.no_op) try doTabs(writer, decoded, max_cols, set_tab);

    if (options.debug) {
        try writer.print("tabs {s}{s}", .{ tab_list, new_line });
        try printRuler(writer, decoded, new_line, max_cols);
        try writeTabs(writer, decoded, new_line, max_cols);
    }
}

fn logMessage(log: ?*std.Io.Writer, comptime format: []const u8, args: anytype) void {
    const writer = log orelse return;
    writer.print(format, args) catch {};
}

/// Port of `decode_tabs`: turn a comma-separated list into a zero-terminated
/// array of column numbers. A single number is an interval option (`-8`), and
/// `+` makes the next value relative to the previous stop. `margin` is added
/// to every value when the terminal could not apply it itself.
pub fn decodeTabs(
    allocator: std.mem.Allocator,
    tab_list: []const u8,
    margin_in: i32,
    max_cols: i32,
) DecodeError![]i32 {
    // C allocates strlen(tab_list) + max_cols ints; one extra slot keeps the
    // final terminator in bounds even for an empty list.
    const capacity = tab_list.len + @as(usize, @intCast(@max(max_cols, 0))) + 1;
    const result = try allocator.alloc(i32, capacity);
    @memset(result, 0);
    errdefer allocator.free(result);

    const margin: i32 = @max(margin_in, 0);
    var n: usize = 0;
    var value: i32 = 0;
    var prior: i32 = 0;
    for (tab_list) |ch| {
        if (std.ascii.isDigit(ch)) {
            value = value * 10 + (ch - '0');
            if (value > max_cols) value = max_cols;
        } else if (ch == ',') {
            result[n] = value + prior + margin;
            if (n > 0 and result[n] <= result[n - 1]) return error.NotIncreasing;
            n += 1;
            value = 0;
            prior = 0;
        } else if (ch == '+') {
            if (n > 0) prior = result[n - 1];
        }
    }

    // With a single value and no comma, the list was an interval option.
    if (n == 0 and value > 0) {
        const step = value;
        value = 1;
        while (n < @as(usize, @intCast(@max(max_cols - 1, 0)))) {
            result[n] = value + margin;
            n += 1;
            value += step;
        }
    }

    result[n] = value + prior + margin;
    n += 1;
    result[n] = 0;
    return allocator.realloc(result, n + 1);
}

pub const DecodeError = error{ OutOfMemory, NotIncreasing };

/// Port of `do_tabs`: walk the stops writing spaces up to each one and the
/// terminal's set-tab capability. The list ends at the first non-positive
/// value.
pub fn doTabs(
    writer: *std.Io.Writer,
    tab_list: []const i32,
    max_cols: i32,
    set_tab: []const u8,
) tputs.Error!void {
    var last: i32 = 1;
    var first = true;
    for (tab_list) |stop| {
        if (stop <= 0) break;
        if (first) {
            first = false;
            try writer.writeByte('\r');
        }
        if (last < stop) {
            while (last < stop) {
                last += 1;
                if (last > max_cols) break;
                try writer.writeByte(' ');
            }
        }
        if (stop <= max_cols) {
            try tputs.tputs(writer, set_tab, .{ .affcnt = 1 });
            last = stop;
        } else break;
    }
    try writer.writeByte('\r');
}

/// Port of `ansi_clear_tabs`: true when the capability is CSI 3 g, in which
/// case the cursor does not need to be moved to the left margin first.
pub fn ansiClearTabs(clear_all_tabs: []const u8) bool {
    return std.mem.eql(u8, skipCsi(clear_all_tabs), "3g");
}

fn skipCsi(value: []const u8) []const u8 {
    if (value.len > 0 and value[0] == 0x9b) return value[1..];
    if (std.mem.startsWith(u8, value, "\x1b[")) return value[2..];
    return value;
}

/// The termios transform tabs applies while it writes `\r` directly: clear
/// OCRNL so the terminal driver does not map carriage return to newline.
pub fn noCarriageReturn(tty: termios.Termios) termios.Termios {
    var result = tty;
    result.oflag.OCRNL = false;
    return result;
}

/// Port of `legal_tab_list`'s checks, reported as a value instead of printed.
pub const TabListProblem = union(enum) {
    unexpected_character: u8,
    trailing_comma,
};

pub fn tabListProblem(tab_list: ?[]const u8) ?TabListProblem {
    const list = tab_list orelse return null;
    if (list.len == 0) return null;
    if (!commaNeeded(list)) return .trailing_comma;
    for (list) |ch| {
        if (!(std.ascii.isDigit(ch) or ch == ',' or ch == '+')) {
            return .{ .unexpected_character = ch };
        }
    }
    return null;
}

pub fn commaNeeded(source: ?[]const u8) bool {
    const text = source orelse return false;
    if (text.len == 0) return false;
    return text[text.len - 1] != ',';
}

/// Port of `trimmed_tab_list`: trim blanks, turn embedded blanks into commas,
/// and drop blanks after a comma.
pub fn trimmedTabList(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    const scratch = try allocator.alloc(u8, source.len + 1);
    defer allocator.free(scratch);
    var j: usize = 0;
    var k: usize = 0;
    var last: u8 = 0;
    while (j < source.len) : (j += 1) {
        var ch = source[j];
        if (std.ascii.isWhitespace(ch)) {
            if (last == 0) continue;
            if (std.ascii.isDigit(last) or last == ',') ch = ',';
        } else if (ch == ',') {
            // Commas are only written once a following value appears.
        } else {
            if (last == ',') {
                scratch[k] = last;
                k += 1;
            }
            scratch[k] = ch;
            k += 1;
        }
        last = ch;
    }
    return allocator.dupe(u8, scratch[0..k]);
}

/// Port of `add_to_tab_list`: fold a command-line value into the accumulated
/// list, inserting a comma when one is needed. Ownership of `append` moves to
/// the returned slice.
pub fn addToTabList(allocator: std.mem.Allocator, append: *?[]u8, value: []const u8) ![]const u8 {
    const copied = try trimmedTabList(allocator, value);
    defer allocator.free(copied);

    if (copied.len == 0) return append.* orelse "";
    var comma: []const u8 = ",";
    if (copied[0] == ',') {
        comma = "";
    } else if (!commaNeeded(append.*)) {
        comma = "";
    }

    const previous = append.* orelse "";
    const result = try allocator.alloc(u8, previous.len + comma.len + copied.len);
    @memcpy(result[0..previous.len], previous);
    @memcpy(result[previous.len..][0..comma.len], comma);
    @memcpy(result[previous.len + comma.len ..][0..copied.len], copied);
    if (append.*) |old| allocator.free(old);
    append.* = result;
    return result;
}

/// Port of `do_set_margin`: (re)set the left margin when the terminal has a
/// capability for it. Returns true when it was handled.
fn doSetMargin(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    entry: *const tt.Termtype,
    margin_in: i32,
    max_cols: i32,
    no_op: bool,
) RunError!bool {
    var margin = margin_in;
    if (margin == 0) { // 0 is the special case for resetting
        const cap = entry.stringBytes(CLEAR_MARGINS) orelse return false;
        if (!no_op) try tputs.tputs(writer, cap, .{ .affcnt = 1 });
        return true;
    }

    margin -= 1; // zero-based from here on
    if (margin < 0) return true;

    if (entry.stringBytes(SET_LEFT_MARGIN)) |cap| {
        if (!no_op) {
            // Assume column 0, move to the column where the margin is set.
            if (entry.stringBytes(COLUMN_ADDRESS)) |column| {
                try putp(allocator, writer, column, &.{.{ .number = margin }});
            } else if (margin >= 1) {
                if (entry.stringBytes(PARM_RIGHT_CURSOR)) |right| {
                    try putp(allocator, writer, right, &.{.{ .number = margin }});
                } else {
                    var spaces = margin;
                    while (spaces > 0) : (spaces -= 1) try writer.writeByte(' ');
                }
            }
            try tputs.tputs(writer, cap, .{ .affcnt = 1 });
        }
        return true;
    } else if (entry.stringBytes(SET_LEFT_MARGIN_PARM)) |cap| {
        if (!no_op) {
            if (entry.stringBytes(SET_RIGHT_MARGIN_PARM) != null) {
                try putp(allocator, writer, cap, &.{.{ .number = margin }});
            } else {
                try putp(allocator, writer, cap, &.{
                    .{ .number = margin },
                    .{ .number = max_cols },
                });
            }
        }
        return true;
    } else if (entry.stringBytes(SET_LR_MARGIN)) |cap| {
        if (!no_op) try putp(allocator, writer, cap, &.{
            .{ .number = margin },
            .{ .number = max_cols },
        });
        return true;
    }
    return false;
}

/// Expand a parameterized capability and pass the result through tputs, as
/// the C `tputs(TIPARM_n(...), 1, putch)` calls do.
fn putp(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    format: []const u8,
    params: []const tparm.Value,
) RunError!void {
    var expanded: std.Io.Writer.Allocating = .init(allocator);
    defer expanded.deinit();
    try tparm.expand(&expanded.writer, format, params);
    try tputs.tputs(writer, expanded.written(), .{ .affcnt = 1 });
}

/// Port of `print_ruler`: a readable ruler, then `*` at each stop.
fn printRuler(
    writer: *std.Io.Writer,
    tab_list: []const i32,
    new_line: []const u8,
    max_cols: i32,
) !void {
    var n: i32 = 0;
    while (n < max_cols) : (n += 10) {
        const ch: i32 = 1 + @divTrunc(n, 10);
        const code: i32 = if (ch < 10) ch + '0' else ch + 'A' - 10;
        var buffer: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "----+----{c}", .{
            @as(u8, @truncate(@as(u32, @bitCast(code)))),
        }) catch unreachable;
        const width: usize = @intCast(@min(10, max_cols - n));
        try writer.writeAll(text[0..width]);
    }
    try writer.writeAll(new_line);

    var last: i32 = 0;
    for (tab_list) |stop| {
        if (stop <= 0 or last >= max_cols) break;
        while (last < stop) {
            last += 1;
            if (last >= stop) break;
            if (last <= max_cols) {
                try writer.writeByte('-');
            } else break;
        }
        if (last <= max_cols) {
            try writer.writeByte('*');
            last = stop;
        } else break;
    }
    while (last < max_cols) {
        last += 1;
        try writer.writeByte('-');
    }
    try writer.writeAll(new_line);
}

/// Port of `write_tabs`: a `*` at each stop separated by real tabs.
fn writeTabs(
    writer: *std.Io.Writer,
    tab_list: []const i32,
    new_line: []const u8,
    max_cols: i32,
) !void {
    var stop: i32 = 0;
    for (tab_list) |value| {
        stop = value;
        if (stop <= 0 or stop > max_cols) break;
        try writer.writeAll(if (stop == 1) "*" else "\t*");
    }
    // Also show a tab past the stops.
    if (stop < max_cols) try writer.writeAll("\t+");
    try writer.writeAll(new_line);
}

/// Thin CLI wrapper: `tabs [options] [tabstop-list]`.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const env_map = init.environ_map;

    var term_name: []const u8 = env_map.get("TERM") orelse "ansi+tabs";
    var tab_list: ?[]const u8 = null;
    var append: ?[]u8 = null;
    var margin: i32 = -1;
    var debug = false;
    var no_op = false;

    var n: usize = 1;
    while (n < args.len) : (n += 1) {
        const arg = args[n];
        if (arg.len == 0) continue;
        if (arg[0] == '-') {
            var at: usize = 1;
            while (at < arg.len) : (at += 1) {
                switch (arg[at]) {
                    'a' => {
                        if (at + 1 < arg.len and arg[at + 1] == '2') {
                            tab_list = "1,10,16,40,72";
                            at += 1;
                        } else {
                            tab_list = "1,10,16,36,72";
                        }
                    },
                    'c' => {
                        if (at + 1 < arg.len and arg[at + 1] == '2') {
                            tab_list = "1,6,10,14,49";
                            at += 1;
                        } else if (at + 1 < arg.len and arg[at + 1] == '3') {
                            tab_list = "1,6,10,14,18,22,26,30,34,38,42,46,50,54,58,62,67";
                            at += 1;
                        } else {
                            tab_list = "1,8,12,16,20,55";
                        }
                    },
                    'd' => debug = true,
                    'f' => tab_list = "1,7,11,15,19,23",
                    'n' => no_op = true,
                    'p' => tab_list = "1,5,9,13,17,21,25,29,33,37,41,45,49,53,57,61",
                    's' => tab_list = "1,10,55",
                    'u' => tab_list = "1,12,20,44",
                    'T' => {
                        if (at + 1 < arg.len) {
                            term_name = arg[at + 1 ..];
                        } else {
                            n += 1;
                            if (n >= args.len) usage(io);
                            term_name = args[n];
                        }
                        at = arg.len;
                    },
                    'V' => {
                        try printVersion(io);
                        std.process.exit(0);
                    },
                    else => {
                        if (std.ascii.isDigit(arg[at])) {
                            const rest = arg[at..];
                            const skipped = skipList(rest).len;
                            tab_list = try arena.dupe(u8, rest[0 .. rest.len - skipped]);
                            at += rest.len - skipped;
                            at -= 1;
                        } else usage(io);
                    },
                }
            }
        } else if (arg[0] == '+') {
            if (arg.len > 1) {
                if (arg[1] == 'm') {
                    var digits: usize = 0;
                    var number: i32 = 0;
                    for (arg[2..]) |ch| {
                        if (std.ascii.isDigit(ch)) {
                            digits += 1;
                            number = number * 10 + (ch - '0');
                        } else usage(io);
                    }
                    if (digits == 0) number = 10;
                    margin = number;
                } else {
                    tab_list = try addToTabList(arena, &append, arg);
                }
            }
        } else {
            if (append) |old| {
                if (tab_list == null or tab_list.?.ptr != old.ptr) {
                    // A predefined option replaced the accumulated list.
                    arena.free(old);
                    append = null;
                }
            }
            tab_list = try addToTabList(arena, &append, arg);
        }
    }

    var tty: tty_settings.TtySettings = .{};
    _ = try tty.save(false);

    var buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    const writer = &stdout.interface;
    var error_buffer: [512]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &error_buffer);

    run(
        arena,
        io,
        .{ .map = env_map },
        .{
            .tab_list = tab_list,
            .margin = margin,
            .debug = debug,
            .no_op = no_op,
            .term = term_name,
            .log = &stderr.interface,
        },
        writer,
        &tty,
        std.c.isatty(std.posix.STDOUT_FILENO) != 0,
    ) catch |err| {
        writer.flush() catch {};
        stderr.interface.flush() catch {};
        switch (err) {
            error.CannotResetTabs => fail(
                io,
                "terminal type '{s}' cannot reset tabs",
                .{term_name},
            ),
            error.CannotSetTabs => fail(
                io,
                "terminal type '{s}' cannot set tabs",
                .{term_name},
            ),
            else => fail(io, "{s}", .{@errorName(err)}),
        }
    };
    try stderr.interface.flush();
    try writer.flush();
}

fn skipList(value: []const u8) []const u8 {
    var index: usize = 0;
    while (index < value.len and
        (std.ascii.isDigit(value[index]) or
            std.ascii.isWhitespace(value[index]) or
            value[index] == '+' or value[index] == ','))
    {
        index += 1;
    }
    return value[index..];
}

fn printVersion(io: std.Io) !void {
    var buffer: [64]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    try stdout.interface.print("{s}\n", .{version});
    try stdout.interface.flush();
}

fn fail(io: std.Io, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    stderr.interface.print("tabs: " ++ format ++ "\n", args) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(1);
}

fn usage(io: std.Io) noreturn {
    var buffer: [1024]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    stderr.interface.writeAll(
        \\Usage: tabs [options] [tabstop-list]
        \\
        \\Options:
        \\  -0       reset tabs
        \\  -8       set tabs to standard interval
        \\  -a       Assembler, IBM S/370, first format
        \\  -a2      Assembler, IBM S/370, second format
        \\  -c       COBOL, normal format
        \\  -c2      COBOL compact format
        \\  -c3      COBOL compact format extended
        \\  -d       debug (show ruler with expected/actual tab positions)
        \\  -f       FORTRAN
        \\  -n       no-op (do not modify terminal settings)
        \\  -p       PL/I
        \\  -s       SNOBOL
        \\  -u       UNIVAC 1100 Assembler
        \\  -T name  use terminal type 'name'
        \\  -V       print version
        \\
        \\A tabstop-list is an ordered list of column numbers, e.g., 1,11,21
        \\or 1,+10,+10 which is the same.
        \\
    ) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(1);
}

const testing = std.testing;

fn expectStops(expected: []const i32, actual: []const i32) !void {
    try testing.expectEqualSlices(i32, expected, actual);
}

test "decodeTabs expands an interval option" {
    const stops = try decodeTabs(testing.allocator, "8", -1, 4);
    defer testing.allocator.free(stops);
    // The interval is capped to max_cols first, exactly as C does, so the
    // stops step by 4 and the always-appended tail value follows.
    try expectStops(&.{ 1, 5, 9, 13, 0 }, stops);
}

test "decodeTabs handles explicit and relative lists" {
    const plain = try decodeTabs(testing.allocator, "1,10,16", 0, 80);
    defer testing.allocator.free(plain);
    try expectStops(&.{ 1, 10, 16, 0 }, plain);

    const relative = try decodeTabs(testing.allocator, "1,+10,+10", 0, 80);
    defer testing.allocator.free(relative);
    try expectStops(&.{ 1, 11, 21, 0 }, relative);

    const shifted = try decodeTabs(testing.allocator, "1,10", 2, 80);
    defer testing.allocator.free(shifted);
    // No trailing comma, so only the two stops get the margin added.
    try expectStops(&.{ 3, 12, 0 }, shifted);
}

test "decodeTabs rejects decreasing stops" {
    try testing.expectError(
        error.NotIncreasing,
        decodeTabs(testing.allocator, "10,5,20", 0, 80),
    );
}

test "ansiClearTabs recognizes CSI 3 g in both encodings" {
    try testing.expect(ansiClearTabs("\x1b[3g"));
    try testing.expect(ansiClearTabs("\x9b3g"));
    try testing.expect(!ansiClearTabs("\x1b[4g"));
    try testing.expect(!ansiClearTabs(""));
    try testing.expect(!ansiClearTabs("\x1b["));
}

test "noCarriageReturn clears only OCRNL" {
    var tty: termios.Termios = std.mem.zeroes(termios.Termios);
    tty.oflag.OPOST = true;
    tty.oflag.ONLCR = true;
    tty.oflag.OCRNL = true;
    tty.lflag.ECHO = true;

    const changed = noCarriageReturn(tty);
    try testing.expect(!changed.oflag.OCRNL);
    try testing.expect(changed.oflag.ONLCR);
    try testing.expect(changed.oflag.OPOST);
    try testing.expect(changed.lflag.ECHO);
    // Everything outside the flag word is untouched.
    try testing.expectEqualSlices(
        u8,
        std.mem.asBytes(&tty.cc),
        std.mem.asBytes(&changed.cc),
    );
}

test "doTabs writes spaces and the set-tab capability" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try doTabs(&out.writer, &.{ 1, 5, 0 }, 10, "\t");
    try testing.expectEqualStrings("\r\t    \t\r", out.written());
}

test "tabListProblem reports the C diagnostics" {
    try testing.expect(tabListProblem(null) == null);
    try testing.expect(tabListProblem("") == null);
    try testing.expect(tabListProblem("1,10,+10") == null);
    try testing.expectEqual(
        TabListProblem.trailing_comma,
        tabListProblem("1,10,").?,
    );
    switch (tabListProblem("1,x").?) {
        .unexpected_character => |ch| try testing.expectEqual(@as(u8, 'x'), ch),
        else => return error.TestUnexpectedResult,
    }
}

test "trimmedTabList and addToTabList fold command-line values" {
    const trimmed = try trimmedTabList(testing.allocator, " 1  10  ");
    defer testing.allocator.free(trimmed);
    try testing.expectEqualStrings("1,10", trimmed);

    var append: ?[]u8 = null;
    defer if (append) |value| testing.allocator.free(value);
    _ = try addToTabList(testing.allocator, &append, "8");
    _ = try addToTabList(testing.allocator, &append, "10");
    const joined = try addToTabList(testing.allocator, &append, ",6");
    try testing.expectEqualStrings("8,10,6", joined);
}

/// Minimal MAGIC2 entry with `columns`, a string count and selected string
/// capabilities, used to drive `run` end to end.
fn buildFixture(
    buffer: []u8,
    names: []const u8,
    columns: i32,
    str_count: usize,
    values: []const struct { index: usize, text: []const u8 },
) []const u8 {
    var table: [256]u8 = undefined;
    var table_len: usize = 0;
    var offsets: [tt.STRCOUNT]u16 = @splat(0xffff);
    for (values) |value| {
        offsets[value.index] = @intCast(table_len);
        @memcpy(table[table_len..][0..value.text.len], value.text);
        table_len += value.text.len;
        table[table_len] = 0;
        table_len += 1;
    }

    var len: usize = 0;
    putU16(buffer, &len, tt.MAGIC2);
    putU16(buffer, &len, @intCast(names.len + 1));
    putU16(buffer, &len, 0); // booleans
    putU16(buffer, &len, 1); // numbers
    putU16(buffer, &len, @intCast(str_count));
    putU16(buffer, &len, @intCast(table_len));
    @memcpy(buffer[len..][0..names.len], names);
    buffer[len + names.len] = 0;
    len += names.len + 1;
    if ((names.len + 1) % 2 != 0) {
        buffer[len] = 0xaa; // even_boundary
        len += 1;
    }
    const raw: u32 = @bitCast(columns);
    putU16(buffer, &len, @truncate(raw));
    putU16(buffer, &len, @truncate(raw >> 16));
    for (offsets[0..str_count]) |offset| putU16(buffer, &len, offset);
    @memcpy(buffer[len..][0..table_len], table[0..table_len]);
    len += table_len;
    return buffer[0..len];
}

fn putU16(buffer: []u8, at: *usize, value: u16) void {
    buffer[at.*] = @truncate(value);
    buffer[at.* + 1] = @truncate(value >> 8);
    at.* += 2;
}

fn tmpPath(allocator: std.mem.Allocator, tmp: *testing.TmpDir) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
}

test "run clears and sets tabs from a fixture entry" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var entry_buffer: [1024]u8 = undefined;
    const entry = buildFixture(&entry_buffer, "zz-tabs-fixture", 80, 133, &.{
        .{ .index = CLEAR_ALL_TABS, .text = "\x1b[3g" },
        .{ .index = SET_TAB, .text = "\t" },
    });
    try tmp.dir.createDirPath(testing.io, "7a");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "7a/zz-tabs-fixture", .data = entry });

    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmpPath(arena, &tmp);
    const env: setup.Env = .{ .pairs = &.{
        .{ .name = "TERMINFO", .value = root },
    } };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try run(arena, testing.io, env, .{
        .tab_list = "4,8",
        .term = "zz-tabs-fixture",
    }, &out.writer, null, false);

    // CSI 3 g needs no leading CR; stops at 4 and 8 emit spaces then a tab.
    try testing.expectEqualStrings("\x1b[3g\r   \t    \t\r", out.written());
}

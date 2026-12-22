//! `tput`: shell access to terminal capabilities.
//!
//! Ports the command loop of ncurses `progs/tput.c` over the merged
//! `setupterm`, `tparm` and `tputs` modules: resolve TERM (or `-T`) once,
//! answer boolean and numeric capabilities, expand string capabilities with
//! integer parameters, and run the `clear`, `init` and `reset` commands.
//! `run` is the testable core; `main` is the thin CLI wrapper that reports
//! diagnostics.

const std = @import("std");
const tt = @import("../tinfo/termtype.zig");
const setup = @import("../tinfo/setup.zig");
const db = @import("../tinfo/db.zig");
const tparm = @import("../tinfo/tparm.zig");
const tputs = @import("../tinfo/tputs.zig");
const helpers = @import("helpers.zig");

pub const version = "ncurses 6.4.0";

/// Exit codes from ncurses `progs/progs.priv.h`.
pub const ErrUsage: u8 = 2;
pub const ErrTermType: u8 = 3;
pub const ErrCapName: u8 = 4;

/// A diagnostic tput's `quit` prints to stderr.
pub const Message = union(enum) {
    usage,
    no_terminal,
    unknown_terminal: []const u8,
    unknown_capability: []const u8,

    /// Render the message without the trailing newline.
    pub fn write(self: Message, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .usage => try writer.writeAll("Usage: tput [options] [command]"),
            .no_terminal => try writer.writeAll("No value for $TERM and no -T specified"),
            .unknown_terminal => |name| try writer.print("unknown terminal \"{s}\"", .{name}),
            .unknown_capability => |name| try writer.print("unknown terminfo capability '{s}'", .{name}),
        }
    }
};

/// The process exit code and, when C's `quit` would run, its message.
pub const Result = struct {
    code: u8 = 0,
    message: ?Message = null,
};

pub const RunError = error{OutOfMemory} || tparm.Error;

/// Run the tput command line `args` (including the program name) against
/// `env`, writing capability output to `writer`.
///
/// Expected CLI failures (no terminal type, unknown terminal, unknown
/// capability) are returned in `Result` instead of as errors, mirroring the
/// exit codes of the C program.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    env: setup.Env,
    writer: *std.Io.Writer,
) RunError!Result {
    const program = if (args.len > 0) helpers.rootName(args[0]) else "tput";
    const is_alias = identify(program) != .capability;

    var term: ?[]const u8 = null;
    var legacy = false;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (arg.len == 0 or arg[0] != '-' or std.mem.eql(u8, arg, "-")) break;
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            break;
        }
        var at: usize = 1;
        while (at < arg.len) : (at += 1) {
            switch (arg[at]) {
                'T' => {
                    if (at + 1 < arg.len) {
                        term = arg[at + 1 ..];
                        at = arg.len - 1;
                    } else {
                        index += 1;
                        if (index >= args.len) return .{ .code = ErrUsage, .message = .usage };
                        term = args[index];
                    }
                },
                'V' => {
                    try writer.print("{s}\n", .{version});
                    return .{};
                },
                'x' => legacy = true,
                // -S reads commands from standard input; not part of this
                // slice.
                'S' => return .{ .code = ErrUsage, .message = .usage },
                else => return .{ .code = ErrUsage, .message = .usage },
            }
        }
    }

    const term_name = term orelse env.get("TERM") orelse "";
    if (term_name.len == 0) return .{ .code = ErrUsage, .message = .no_terminal };

    const entry = setup.setupTerm(allocator, io, env, term_name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TermNotSet => return .{ .code = ErrUsage, .message = .no_terminal },
        else => return .{ .code = ErrTermType, .message = .{ .unknown_terminal = term_name } },
    };

    if (is_alias) {
        // Invoked as clear, init or reset: the program name is the command
        // and later arguments are dropped, as the C alias path does.
        const single = [_][]const u8{program};
        return runCommands(allocator, io, &entry, &single, env, term_name, legacy, writer);
    }
    const commands = args[index..];
    if (commands.len == 0) return .{ .code = ErrUsage, .message = .usage };
    return runCommands(allocator, io, &entry, commands, env, term_name, legacy, writer);
}

const Command = enum { capability, init, reset, clear };

/// Port of `check_aliases`: the command word (or program name) picks the
/// init, reset or clear command.
fn identify(word: []const u8) Command {
    if (helpers.sameProgram(word, "init")) return .init;
    if (helpers.sameProgram(word, "reset")) return .reset;
    if (helpers.sameProgram(word, "clear")) return .clear;
    return .capability;
}

const Outcome = struct {
    /// Arguments consumed by this command, including the capability name.
    used: usize = 1,
    code: u8 = 0,
    message: ?Message = null,
};

/// Execute `commands` in order until one fails, returning the last outcome.
fn runCommands(
    allocator: std.mem.Allocator,
    io: std.Io,
    entry: *const tt.Termtype,
    commands: []const []const u8,
    env: setup.Env,
    term_name: []const u8,
    legacy: bool,
    writer: *std.Io.Writer,
) RunError!Result {
    var index: usize = 0;
    var result: Result = .{};
    while (index < commands.len) {
        const outcome = try runCommand(
            allocator,
            io,
            entry,
            commands[index..],
            env,
            term_name,
            legacy,
            writer,
        );
        index += outcome.used;
        result = .{ .code = outcome.code, .message = outcome.message };
        if (outcome.code != 0) break;
    }
    return result;
}

fn runCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    entry: *const tt.Termtype,
    args: []const []const u8,
    env: setup.Env,
    term_name: []const u8,
    legacy: bool,
    writer: *std.Io.Writer,
) RunError!Outcome {
    const name = args[0];
    switch (identify(name)) {
        .clear => {
            helpers.clearCommand(allocator, io, env, term_name, legacy, writer) catch |err| switch (err) {
                error.MissingClearCapability => return .{ .code = ErrUsage },
                error.OutOfMemory => return error.OutOfMemory,
                error.TermNotSet,
                error.InvalidName,
                error.NameTooLong,
                error.NotFound,
                => return .{
                    .code = ErrTermType,
                    .message = .{ .unknown_terminal = term_name },
                },
                else => |other| return other,
            };
            return .{};
        },
        .init => {
            try writeInitStrings(entry, writer, false);
            return .{};
        },
        .reset => {
            try writeInitStrings(entry, writer, true);
            return .{};
        },
        .capability => {},
    }

    if (std.mem.eql(u8, name, "longname")) {
        try writer.writeAll(longName(entry.names));
        return .{};
    }

    const cap = helpers.lookupCap(entry, name) orelse return .{
        .code = ErrCapName,
        .message = .{ .unknown_capability = name },
    };

    switch (cap.kind) {
        .boolean => {
            const value = if (cap.extended)
                entry.extended.?.boolean(cap.index)
            else
                entry.booleans[cap.index].isTrue();
            return .{ .code = if (value) 0 else 1 };
        },
        .number => {
            const value = if (cap.extended)
                entry.extended.?.number(cap.index)
            else
                entry.numbers[cap.index];
            try writer.print("{d}\n", .{value});
            return .{};
        },
        .string => {
            const value = if (cap.extended)
                entry.extended.?.string(cap.index).bytes()
            else
                entry.strings[cap.index].bytes();
            const text = value orelse return .{ .code = 1 };
            if (args.len > 1) {
                const consumed = try expandCapability(allocator, writer, name, text, args[1..]);
                return .{ .used = 1 + consumed };
            }
            try tputs.tputs(writer, text, .{ .affcnt = 1 });
            return .{};
        },
    }
}

/// Expand a parameterized capability and write it through tputs, returning
/// how many command-line parameters it consumed.
fn expandCapability(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    name: []const u8,
    format: []const u8,
    args: []const []const u8,
) RunError!usize {
    var values: [tparm.max_params]tparm.Value = @splat(.{ .number = 0 });
    const given = @min(args.len, tparm.max_params);
    const kind = helpers.tparmType(name);
    // tput passes parameters 2 and 3 as strings for the pkey capabilities.
    const string_params: usize = switch (kind) {
        .numbers => 0,
        .num_str => 2,
        .num_str_str => 3,
    };
    for (0..given) |i| {
        values[i] = if (i + 1 <= string_params)
            .{ .string = args[i] }
        else
            .{ .number = parseParam(args[i]) };
    }

    var expanded: std.Io.Writer.Allocating = .init(allocator);
    defer expanded.deinit();
    try tparm.expand(&expanded.writer, format, &values);
    try tputs.tputs(writer, expanded.written(), .{ .affcnt = 1 });

    const popcount = parameterCount(format);
    return switch (kind) {
        .numbers => popcount,
        .num_str => @max(2, popcount),
        .num_str_str => @max(3, popcount),
    };
}

/// Write is1/is2/is3, or rs1/rs2/rs3 when `reset` and the reset string exists.
///
/// The tty-mode, margin, tab-stop and init/reset file handling of
/// `reset_cmd.c` is not part of this slice.
fn writeInitStrings(entry: *const tt.Termtype, writer: *std.Io.Writer, reset: bool) RunError!void {
    const init_names = [_][]const u8{ "is1", "is2", "is3" };
    const reset_names = [_][]const u8{ "rs1", "rs2", "rs3" };
    for (init_names, reset_names) |init_name, reset_name| {
        var text: ?[]const u8 = null;
        if (reset) text = capabilityString(entry, reset_name);
        if (text == null) text = capabilityString(entry, init_name);
        if (text) |value| try tputs.tputs(writer, value, .{ .affcnt = 0 });
    }
}

fn capabilityString(entry: *const tt.Termtype, name: []const u8) ?[]const u8 {
    const cap = helpers.lookupCap(entry, name) orelse return null;
    if (cap.kind != .string) return null;
    return if (cap.extended)
        entry.extended.?.string(cap.index).bytes()
    else
        entry.strings[cap.index].bytes();
}

/// Port of `longname()`: the text after the last '|' in the name list.
fn longName(names: []const u8) []const u8 {
    const bar = std.mem.lastIndexOfScalar(u8, names, '|') orelse return names;
    return names[bar + 1 ..];
}

/// C's `strtol(text, &tmp, 0)` followed by tput's "not a full number" check:
/// a value with trailing junk becomes zero.
fn parseParam(text: []const u8) i32 {
    const trimmed = std.mem.trimStart(u8, text, " \t\n\r\x0b\x0c");
    var i: usize = 0;
    var negative = false;
    if (i < trimmed.len and (trimmed[i] == '+' or trimmed[i] == '-')) {
        negative = trimmed[i] == '-';
        i += 1;
    }
    var base: u8 = 10;
    if (i < trimmed.len and trimmed[i] == '0') {
        if (i + 1 < trimmed.len and (trimmed[i + 1] == 'x' or trimmed[i + 1] == 'X')) {
            base = 16;
            i += 2;
        } else {
            base = 8;
            i += 1;
        }
    }
    var value: i64 = 0;
    while (i < trimmed.len) : (i += 1) {
        const digit = std.fmt.charToDigit(trimmed[i], base) catch return 0;
        value = value *| base +| digit;
    }
    if (negative) value = -value;
    return @truncate(value);
}

/// The highest `%pN` parameter referenced by a format string.
///
/// This is the popcount half of ncurses' `_nc_tparm_analyze`; the merged
/// tparm keeps its own analysis private, so tput counts parameters here to
/// know how many arguments a capability consumes.
fn parameterCount(format: []const u8) usize {
    var highest: usize = 0;
    var i: usize = 0;
    while (i < format.len) {
        if (format[i] != '%') {
            i += 1;
            continue;
        }
        i += 1;
        while (i < format.len and
            (format[i] == '#' or format[i] == ' ' or format[i] == ':' or
                format[i] == '-' or format[i] == '.' or std.ascii.isDigit(format[i])))
        {
            i += 1;
        }
        if (i >= format.len) break;
        if (format[i] == 'p' and i + 1 < format.len and
            format[i + 1] >= '1' and format[i + 1] <= '9')
        {
            highest = @max(highest, format[i + 1] - '0');
            i += 2;
            continue;
        }
        i += 1;
    }
    return highest;
}

/// Thin CLI wrapper: `tput [-T TERM] [-V] [-x] [command ...]`.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    const writer = &stdout.interface;

    const result = run(arena, io, args, .{ .map = init.environ_map }, writer) catch |err| {
        writer.flush() catch {};
        fail(io, "{s}", .{@errorName(err)});
    };
    try writer.flush();

    if (result.message) |message| {
        var error_buffer: [512]u8 = undefined;
        var stderr: std.Io.File.Writer = .init(.stderr(), io, &error_buffer);
        const out = &stderr.interface;
        out.writeAll("tput: ") catch {};
        message.write(out) catch {};
        out.writeByte('\n') catch {};
        out.flush() catch {};
    }
    std.process.exit(result.code);
}

fn fail(io: std.Io, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    stderr.interface.print("tput: " ++ format ++ "\n", args) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(1);
}

const testing = std.testing;

const terminfo_dir = "/usr/share/terminfo";

/// Usual system database roots: macOS and newer Debian/Ubuntu use
/// /usr/share/terminfo, older Debian/Ubuntu packages /lib/terminfo.
const terminfo_roots = [_][]const u8{ "/usr/share/terminfo", "/lib/terminfo" };

/// First root that holds `term` in either leaf layout, so the spawned system
/// tput reads the same entry as the library.
fn systemTerminfoRoot(allocator: std.mem.Allocator, term: []const u8) ![]const u8 {
    for (terminfo_roots) |root| {
        const path = try db.entryPath(allocator, root, term);
        defer allocator.free(path);
        std.Io.Dir.cwd().access(testing.io, path, .{}) catch continue;
        return root;
    }
    return error.SkipZigTest;
}

/// ncurses 6.1 and later append the E3 scrollback clear to `tput clear`;
/// older releases (macOS) do not. E3 is a separate capability, so compare
/// the clear-screen sequence without it.
fn stripE3(bytes: []const u8) []const u8 {
    const e3 = "\x1b[3J";
    return if (std.mem.endsWith(u8, bytes, e3)) bytes[0 .. bytes.len - e3.len] else bytes;
}

const xterm_env: setup.Env = .{ .pairs = &.{
    .{ .name = "TERM", .value = "xterm-256color" },
    .{ .name = "TERMINFO", .value = terminfo_dir },
} };

const unknown_term_env: setup.Env = .{ .pairs = &.{
    .{ .name = "TERM", .value = "zz_no_such_terminal" },
} };

/// One row of the fixed comparison table: our argv and the equivalent
/// system tput argv.
const Case = struct {
    ours: []const []const u8,
    system: []const []const u8,
};

const cases = [_]Case{
    .{ .ours = &.{ "tput", "cols" }, .system = &.{"cols"} },
    .{ .ours = &.{ "tput", "lines" }, .system = &.{"lines"} },
    .{ .ours = &.{ "tput", "colors" }, .system = &.{"colors"} },
    // The system tput predates E3 handling in clear_cmd, so compare the
    // legacy -x output; the default clear is checked against the C 6.4
    // reference below.
    .{ .ours = &.{ "tput", "-x", "clear" }, .system = &.{"clear"} },
    .{ .ours = &.{ "tput", "cup", "3", "5" }, .system = &.{ "cup", "3", "5" } },
    .{ .ours = &.{ "tput", "bold" }, .system = &.{"bold"} },
    .{ .ours = &.{ "tput", "sgr0" }, .system = &.{"sgr0"} },
    .{ .ours = &.{ "tput", "longname" }, .system = &.{"longname"} },
};

fn runSystem(
    allocator: std.mem.Allocator,
    term: []const u8,
    argv: []const []const u8,
) !std.process.RunResult {
    const term_env = try std.fmt.allocPrint(allocator, "TERM={s}", .{term});
    defer allocator.free(term_env);
    const root = try systemTerminfoRoot(allocator, term);
    const terminfo_env = try std.fmt.allocPrint(allocator, "TERMINFO={s}", .{root});
    defer allocator.free(terminfo_env);

    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(allocator);
    try full.appendSlice(allocator, &.{ "/usr/bin/env", term_env, terminfo_env, "tput" });
    try full.appendSlice(allocator, argv);

    return std.process.run(allocator, testing.io, .{
        .argv = full.items,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
    });
}

fn exitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        else => 255,
    };
}

/// Run with an arena, as the merged setup module expects: the terminal entry
/// borrows its storage from the allocator and is released with the arena.
fn runTest(args: []const []const u8, env: setup.Env, writer: *std.Io.Writer) !Result {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    return run(arena_state.allocator(), testing.io, args, env, writer);
}

test "capability table matches system tput for xterm-256color and screen" {
    for ([_][]const u8{ "xterm-256color", "screen" }) |term| {
        for (cases) |case| {
            const env: setup.Env = .{ .pairs = &.{
                .{ .name = "TERM", .value = term },
                .{ .name = "TERMINFO", .value = terminfo_dir },
            } };
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            const result = try runTest(case.ours, env, &out.writer);
            try testing.expectEqual(@as(u8, 0), result.code);

            const system = try runSystem(testing.allocator, term, case.system);
            defer testing.allocator.free(system.stdout);
            defer testing.allocator.free(system.stderr);
            try testing.expectEqual(exitCode(system.term), result.code);
            try testing.expectEqualStrings(stripE3(system.stdout), stripE3(out.written()));
        }
    }
}

test "default clear matches the C 6.4 reference including E3" {
    const reference = "/Users/priyanshu/git/ncurses/build-wide/progs/tput";
    std.Io.Dir.cwd().access(testing.io, reference, .{ .execute = true }) catch
        return error.SkipZigTest;

    for ([_][]const u8{ "xterm-256color", "screen" }) |term| {
        const env: setup.Env = .{ .pairs = &.{
            .{ .name = "TERM", .value = term },
            .{ .name = "TERMINFO", .value = terminfo_dir },
        } };
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const result = try runTest(&.{ "tput", "clear" }, env, &out.writer);
        try testing.expectEqual(@as(u8, 0), result.code);

        // The system tput predates E3, so run the 6.4 reference directly.
        const term_env = try std.fmt.allocPrint(testing.allocator, "TERM={s}", .{term});
        defer testing.allocator.free(term_env);
        const terminfo_env = try std.fmt.allocPrint(testing.allocator, "TERMINFO={s}", .{terminfo_dir});
        defer testing.allocator.free(terminfo_env);
        const system = try std.process.run(testing.allocator, testing.io, .{
            .argv = &.{ "/usr/bin/env", term_env, terminfo_env, reference, "clear" },
            .stdout_limit = .limited(1 << 16),
            .stderr_limit = .limited(1 << 16),
        });
        defer testing.allocator.free(system.stdout);
        defer testing.allocator.free(system.stderr);
        try testing.expectEqual(@as(u8, 0), exitCode(system.term));
        try testing.expectEqualStrings(system.stdout, out.written());
    }
}

test "boolean capabilities exit true or false without output" {
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const am = try runTest(&.{ "tput", "am" }, xterm_env, &out.writer);
        try testing.expectEqual(@as(u8, 0), am.code);
        try testing.expectEqualStrings("", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const hs = try runTest(&.{ "tput", "hs" }, xterm_env, &out.writer);
        try testing.expectEqual(@as(u8, 1), hs.code);
        try testing.expectEqualStrings("", out.written());
    }
}

test "unknown capability and missing terminal type use tput exit codes" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const unknown = try runTest(&.{ "tput", "zz_nonexistent" }, xterm_env, &out.writer);
    try testing.expectEqual(ErrCapName, unknown.code);
    try testing.expectEqualStrings("zz_nonexistent", unknown.message.?.unknown_capability);
    try testing.expectEqualStrings("", out.written());

    const missing = try runTest(&.{ "tput", "cols" }, .empty, &out.writer);
    try testing.expectEqual(ErrUsage, missing.code);
    try testing.expectEqual(Message.no_terminal, missing.message.?);

    const unknown_term = try runTest(&.{ "tput", "cols" }, unknown_term_env, &out.writer);
    try testing.expectEqual(ErrTermType, unknown_term.code);
    try testing.expectEqualStrings("zz_no_such_terminal", unknown_term.message.?.unknown_terminal);
}

test "error exit codes match system tput" {
    const unknown = try runSystem(testing.allocator, "xterm-256color", &.{"zz_nonexistent"});
    defer testing.allocator.free(unknown.stdout);
    defer testing.allocator.free(unknown.stderr);
    try testing.expectEqual(ErrCapName, exitCode(unknown.term));

    const missing = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "/usr/bin/env", "-u", "TERM", "tput", "cols" },
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
    });
    defer testing.allocator.free(missing.stdout);
    defer testing.allocator.free(missing.stderr);
    try testing.expectEqual(ErrUsage, exitCode(missing.term));

    const unknown_term = try runSystem(testing.allocator, "zz_no_such_terminal", &.{"cols"});
    defer testing.allocator.free(unknown_term.stdout);
    defer testing.allocator.free(unknown_term.stderr);
    try testing.expectEqual(ErrTermType, exitCode(unknown_term.term));
}

test "init and reset emit the init and reset strings" {
    var entry: tt.Termtype = .{ .names = "fake" };
    const is1 = helpers.lookupCap(&entry, "is1").?.index;
    const is2 = helpers.lookupCap(&entry, "is2").?.index;
    const is3 = helpers.lookupCap(&entry, "is3").?.index;
    const rs1 = helpers.lookupCap(&entry, "rs1").?.index;
    const rs2 = helpers.lookupCap(&entry, "rs2").?.index;
    entry.strings[is1] = .{ .value = "i1" };
    entry.strings[is2] = .{ .value = "i2" };
    entry.strings[is3] = .{ .value = "i3" };
    entry.strings[rs1] = .{ .value = "r1" };
    entry.strings[rs2] = .{ .value = "r2" };

    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        _ = try runCommand(testing.allocator, testing.io, &entry, &.{"init"}, .empty, "fake", false, &out.writer);
        try testing.expectEqualStrings("i1i2i3", out.written());
    }
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        _ = try runCommand(testing.allocator, testing.io, &entry, &.{"reset"}, .empty, "fake", false, &out.writer);
        // rs3 is absent, so reset falls back to is3.
        try testing.expectEqualStrings("r1r2i3", out.written());
    }
}

test "parseParam follows strtol base zero and rejects trailing junk" {
    try testing.expectEqual(@as(i32, 42), parseParam("42"));
    try testing.expectEqual(@as(i32, -7), parseParam("-7"));
    try testing.expectEqual(@as(i32, 16), parseParam("0x10"));
    try testing.expectEqual(@as(i32, 8), parseParam("010"));
    try testing.expectEqual(@as(i32, 0), parseParam("12x"));
    try testing.expectEqual(@as(i32, 0), parseParam("abc"));
    try testing.expectEqual(@as(i32, 5), parseParam(" 5"));
}

test "parameterCount finds the highest %pN reference" {
    try testing.expectEqual(@as(usize, 2), parameterCount("\x1b[%i%p1%d;%p2%dH"));
    try testing.expectEqual(@as(usize, 0), parameterCount("\x1b[1m"));
    try testing.expectEqual(@as(usize, 1), parameterCount("%?%p1%{8}%<%t%p1%d%e%p1%{16}%<%t9%e%p1%{2}%-%d%;"));
    // An escaped percent does not start a parameter reference, and printf
    // modifiers before the directive are skipped.
    try testing.expectEqual(@as(usize, 0), parameterCount("%%p1"));
    try testing.expectEqual(@as(usize, 1), parameterCount("%2p1%d"));
    try testing.expectEqual(@as(usize, 3), parameterCount("%2p3%03d"));
}

test "longName takes the text after the last bar" {
    try testing.expectEqualStrings("xterm with 256 colors", longName("xterm-256color|xterm with 256 colors"));
    try testing.expectEqualStrings("screen", longName("screen"));
}

test "-T overrides TERM" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const separate = try runTest(&.{ "tput", "-T", "screen", "cols" }, .empty, &out.writer);
    try testing.expectEqual(@as(u8, 0), separate.code);
    try testing.expectEqualStrings("80\n", out.written());
}

test "-Tscreen attaches the terminal name" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const result = try runTest(&.{ "tput", "-Tscreen", "cols" }, .empty, &out.writer);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("80\n", out.written());
}

test "-V prints the curses version" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const result = try runTest(&.{ "tput", "-V" }, .empty, &out.writer);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("ncurses 6.4.0\n", out.written());
}

test "program aliases run their command" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // Invoked as clear, the program name is the command and -x is honored.
    const result = try runTest(&.{ "clear", "-x" }, xterm_env, &out.writer);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("\x1b[H\x1b[2J", out.written());
}

test "commands run in sequence" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const result = try runTest(&.{ "tput", "bold", "sgr0" }, xterm_env, &out.writer);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expectEqualStrings("\x1b[1m\x1b(B\x1b[m", out.written());
}

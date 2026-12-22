//! `clear`: emit the terminal's clear-screen capability.
//!
//! Ports ncurses `progs/clear.c` and `progs/clear_cmd.c` over the merged
//! `setupterm` and `tputs` modules. `clearTerminal` is the testable core: it
//! resolves TERM (or `-T`), writes the clear capability to a caller writer,
//! and appends the E3 scrollback clear unless `-x` was given. `main` is the
//! thin CLI wrapper.

const std = @import("std");
const tt = @import("../tinfo/termtype.zig");
const setup = @import("../tinfo/setup.zig");
const db = @import("../tinfo/db.zig");
const tputs = @import("../tinfo/tputs.zig");

/// clear_screen, from the generated term.h table.
const CLEAR_SCREEN = 5;
/// lines, from the generated term.h table.
const LINES = 2;

pub const version = "ncurses 6.4.0";

pub const Options = struct {
    /// `-T TERM`: use this name instead of $TERM.
    term: ?[]const u8 = null,
    /// `-x`: do not try to clear the scrollback buffer.
    legacy: bool = false,
};

pub const ClearError = setup.SetupError || tputs.Error || error{
    /// The entry has no clear_screen capability, which tputs reports as ERR.
    MissingClearCapability,
};

/// Port of `clear_cmd`: write clear_screen, then E3 when the caller did not
/// ask for legacy output. `affcnt` is the terminal height, as in C.
pub fn clearTerminal(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: setup.Env,
    options: Options,
    writer: *std.Io.Writer,
) ClearError!void {
    const entry = try setup.setupTerm(allocator, io, env, options.term);
    const lines: i32 = if (entry.numbers[LINES] > 0) entry.numbers[LINES] else 1;

    const clear_screen = entry.stringBytes(CLEAR_SCREEN) orelse
        return error.MissingClearCapability;
    try tputs.tputs(writer, clear_screen, .{ .affcnt = lines });

    if (!options.legacy) {
        if (extendedString(&entry, "E3")) |e3| {
            try tputs.tputs(writer, e3, .{ .affcnt = lines });
        }
    }
}

/// Look up an extended string capability by name. Extended names are stored
/// after the string offsets in boolean, number, string order, so string `k`
/// is named at index `bool_count + num_count + k`.
fn extendedString(entry: *const tt.Termtype, wanted: []const u8) ?[]const u8 {
    const ext = entry.extended orelse return null;
    const first_string = ext.bool_count + ext.num_count;
    for (0..ext.str_count) |index| {
        const name = ext.name(first_string + index).bytes() orelse continue;
        if (!std.mem.eql(u8, name, wanted)) continue;
        return ext.string(index).bytes();
    }
    return null;
}

/// Thin CLI wrapper: `clear [-T TERM] [-x] [-V]`.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var options: Options = .{};
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "-T")) {
            index += 1;
            if (index >= args.len) usage(io);
            options.term = args[index];
        } else if (arg.len > 2 and std.mem.startsWith(u8, arg, "-T")) {
            options.term = arg[2..];
        } else if (std.mem.eql(u8, arg, "-x")) {
            options.legacy = true;
        } else if (std.mem.eql(u8, arg, "-V")) {
            try printVersion(io);
            std.process.exit(0);
        } else {
            usage(io);
        }
    }

    var buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    const writer = &stdout.interface;

    const env: setup.Env = .{ .map = init.environ_map };
    clearTerminal(arena, io, env, options, writer) catch |err| {
        // C's setupterm and clear_cmd paths end the process on failure.
        writer.print("clear: {s}\n", .{@errorName(err)}) catch {};
        writer.flush() catch {};
        std.process.exit(1);
    };
    try writer.flush();
}

fn printVersion(io: std.Io) !void {
    var buffer: [64]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    try stdout.interface.print("{s}\n", .{version});
    try stdout.interface.flush();
}

fn usage(io: std.Io) noreturn {
    var buffer: [512]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    const writer = &stderr.interface;
    writer.writeAll(
        \\Usage: clear [options]
        \\
        \\Options:
        \\  -T TERM     use this instead of $TERM
        \\  -V          print curses-version
        \\  -x          do not try to clear scrollback
        \\
    ) catch {};
    writer.flush() catch {};
    std.process.exit(1);
}

const testing = std.testing;

fn putU16(buffer: []u8, at: *usize, value: u16) void {
    buffer[at.*] = @truncate(value);
    buffer[at.* + 1] = @truncate(value >> 8);
    at.* += 2;
}

/// Minimal MAGIC2 entry: one name, no booleans or numbers, and six string
/// slots whose last (clear_screen) holds `clear`.
fn buildClearEntry(buffer: []u8, name: []const u8, clear: []const u8) []const u8 {
    var len: usize = 0;
    putU16(buffer, &len, tt.MAGIC2);
    putU16(buffer, &len, @intCast(name.len + 1));
    putU16(buffer, &len, 0); // booleans
    putU16(buffer, &len, 0); // numbers
    putU16(buffer, &len, 6); // strings
    putU16(buffer, &len, @intCast(clear.len + 1)); // string table size
    @memcpy(buffer[len..][0..name.len], name);
    buffer[len + name.len] = 0;
    len += name.len + 1;
    if ((name.len + 1) % 2 != 0) {
        buffer[len] = 0xaa; // even_boundary
        len += 1;
    }
    for (0..5) |_| putU16(buffer, &len, 0xffff); // absent
    putU16(buffer, &len, 0); // clear_screen at offset 0 of the table
    @memcpy(buffer[len..][0..clear.len], clear);
    len += clear.len;
    buffer[len] = 0;
    len += 1;
    return buffer[0..len];
}

fn tmpPath(allocator: std.mem.Allocator, tmp: *testing.TmpDir) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
}

test "clearTerminal reads TERMINFO and emits the clear capability" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var entry_buffer: [128]u8 = undefined;
    const entry = buildClearEntry(&entry_buffer, "zz-clear-fixture", "\x1b[Z");
    try tmp.dir.createDirPath(testing.io, "7a");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "7a/zz-clear-fixture", .data = entry });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmpPath(arena, &tmp);
    const env: setup.Env = .{ .pairs = &.{
        .{ .name = "TERMINFO", .value = root },
    } };

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try clearTerminal(arena, testing.io, env, .{ .term = "zz-clear-fixture" }, &out.writer);
    try testing.expectEqualStrings("\x1b[Z", out.written());
}

test "extendedString finds E3 among the extended names" {
    var offsets: [4]u8 = undefined;
    var at: usize = 0;
    putU16(&offsets, &at, 0); // string 0 at table offset 0
    putU16(&offsets, &at, 0); // name 0 at names offset 0
    const entry: tt.Termtype = .{
        .extended = .{
            .str_count = 1,
            .raw_offsets = &offsets,
            .string_table = "E3value\x00",
            .names_table = "E3\x00",
            .str_limit = "E3value\x00E3\x00".len,
        },
    };
    try testing.expectEqualStrings("E3value", extendedString(&entry, "E3").?);
    try testing.expect(extendedString(&entry, "other") == null);
}

test "clear -x output equals tput clear for xterm-256color and screen" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "xterm-256color", "screen" }) |name| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try clearTerminal(arena, testing.io, .empty, .{
            .term = name,
            .legacy = true,
        }, &out.writer);

        // Prefer a root that actually holds the entry; Debian and Ubuntu
        // install the base database in /lib/terminfo.
        const dir = for ([_][]const u8{ "/usr/share/terminfo", "/lib/terminfo" }) |candidate| {
            const path = try db.entryPath(arena, candidate, name);
            std.Io.Dir.cwd().access(testing.io, path, .{}) catch continue;
            break candidate;
        } else return error.SkipZigTest;

        const term_env = try std.fmt.allocPrint(arena, "TERM={s}", .{name});
        const terminfo_env = try std.fmt.allocPrint(arena, "TERMINFO={s}", .{dir});
        const run = try std.process.run(allocator, testing.io, .{
            .argv = &.{ "/usr/bin/env", terminfo_env, term_env, "tput", "clear" },
            .stdout_limit = .limited(1 << 16),
            .stderr_limit = .limited(1 << 16),
        });
        defer allocator.free(run.stdout);
        defer allocator.free(run.stderr);
        try testing.expect(run.term.success());
        // ncurses 6.1 and later append the E3 scrollback clear to
        // `tput clear`; older releases do not. E3 is a separate
        // capability, so compare the clear-screen sequence without it.
        const e3 = "\x1b[3J";
        const system_out = if (std.mem.endsWith(u8, run.stdout, e3))
            run.stdout[0 .. run.stdout.len - e3.len]
        else
            run.stdout;
        try testing.expectEqualStrings(system_out, out.written());
    }
}

test "default clear matches the C 6.4 reference including E3" {
    const reference = "/Users/priyanshu/git/ncurses/build-wide/progs/clear";
    std.Io.Dir.cwd().access(testing.io, reference, .{ .execute = true }) catch
        return error.SkipZigTest;

    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "xterm-256color", "screen" }) |name| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try clearTerminal(arena, testing.io, .empty, .{ .term = name }, &out.writer);

        const term_env = try std.fmt.allocPrint(arena, "TERM={s}", .{name});
        const run = try std.process.run(allocator, testing.io, .{
            .argv = &.{ "/usr/bin/env", "TERMINFO=/usr/share/terminfo", term_env, reference },
            .stdout_limit = .limited(1 << 16),
            .stderr_limit = .limited(1 << 16),
        });
        defer allocator.free(run.stdout);
        defer allocator.free(run.stderr);
        try testing.expect(run.term.success());
        try testing.expectEqualStrings(run.stdout, out.written());
    }
}

//! `infocmp`: decompile one terminal entry.
//!
//! Ports the single-entry listing path of ncurses `progs/infocmp.c` over the
//! merged `setupterm` and `dump_entry` modules: resolve the terminal name,
//! read the compiled entry, and dump it. `run` is the testable core; `main`
//! is the thin CLI wrapper that reports diagnostics.

const std = @import("std");
const setup = @import("../tinfo/setup.zig");
const dump_entry = @import("dump_entry.zig");

pub const version = "ncurses 6.4.0";

/// A diagnostic infocmp prints to stderr before exiting.
pub const Message = union(enum) {
    usage,
    no_terminal,
    /// The C program prints the resolved terminfo path here; the merged
    /// `setupTerm` does not expose it, so this carries the terminal name.
    unknown_terminal: []const u8,

    /// Render the message without the trailing newline.
    pub fn write(self: Message, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .usage => try writer.writeAll("Usage: infocmp [-1] [-T term] [termname]"),
            .no_terminal => try writer.writeAll("environment variable TERM not set"),
            .unknown_terminal => |name| try writer.print("couldn't open terminfo file {s}.", .{name}),
        }
    }
};

/// The process exit code and, when the C program would report one, a message.
pub const Result = struct {
    code: u8 = 0,
    message: ?Message = null,
};

pub const RunError = dump_entry.Error;

/// Run the infocmp command line `args` (including the program name) against
/// `env`, writing the listing to `writer`.
///
/// A positional name selects the terminal, else `-T name` (or `-Tname`),
/// else `$TERM`. `-1` selects one capability per line.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    env: setup.Env,
    writer: *std.Io.Writer,
) RunError!Result {
    var one_per_line = false;
    var term_override: ?[]const u8 = null;
    var positional: ?[]const u8 = null;

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (arg.len == 0 or arg[0] != '-' or std.mem.eql(u8, arg, "-")) {
            if (positional != null) return .{ .code = 1, .message = .usage };
            positional = arg;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            while (index < args.len) : (index += 1) {
                if (positional != null) return .{ .code = 1, .message = .usage };
                positional = args[index];
            }
            break;
        }
        var at: usize = 1;
        while (at < arg.len) : (at += 1) {
            switch (arg[at]) {
                '1' => one_per_line = true,
                'T' => {
                    if (at + 1 < arg.len) {
                        term_override = arg[at + 1 ..];
                        at = arg.len - 1;
                    } else {
                        index += 1;
                        if (index >= args.len) return .{ .code = 1, .message = .usage };
                        term_override = args[index];
                    }
                },
                'V' => {
                    try writer.print("{s}\n", .{version});
                    return .{};
                },
                else => return .{ .code = 1, .message = .usage },
            }
        }
    }

    const name = positional orelse term_override orelse env.get("TERM") orelse
        return .{ .code = 1, .message = .no_terminal };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entry = setup.setupTerm(arena, io, env, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TermNotSet => return .{ .code = 1, .message = .no_terminal },
        else => return .{ .code = 1, .message = .{ .unknown_terminal = name } },
    };

    try dump_entry.dumpEntry(arena, writer, &entry, .{ .one_per_line = one_per_line });
    return .{};
}

/// Thin CLI wrapper: `infocmp [-1] [-T term] [termname]`.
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
        out.writeAll("infocmp: ") catch {};
        message.write(out) catch {};
        out.writeByte('\n') catch {};
        out.flush() catch {};
    }
    std.process.exit(result.code);
}

fn fail(io: std.Io, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    stderr.interface.print("infocmp: " ++ format ++ "\n", args) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(1);
}

const testing = std.testing;

const terminfo_dir = "/usr/share/terminfo";

const xterm_env: setup.Env = .{ .pairs = &.{
    .{ .name = "TERM", .value = "xterm" },
    .{ .name = "TERMINFO", .value = terminfo_dir },
} };

const unknown_term_env: setup.Env = .{ .pairs = &.{
    .{ .name = "TERM", .value = "zz_no_such_terminal" },
} };

/// Run with an arena, as the merged setup module expects: the entry borrows
/// its storage from the allocator and is released with the arena.
fn runTest(args: []const []const u8, env: setup.Env, writer: *std.Io.Writer) !Result {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    return run(arena_state.allocator(), testing.io, args, env, writer);
}

test "dumps the xterm entry with names and capabilities" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const result = try runTest(&.{"infocmp"}, xterm_env, &out.writer);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expect(result.message == null);

    const text = out.written();
    try testing.expect(std.mem.startsWith(u8, text, "xterm|xterm terminal emulator (X Window System),\n\t"));
    try testing.expect(std.mem.indexOf(u8, text, "cup=\\E[%i%p1%d;%p2%dH,") != null);
    try testing.expect(std.mem.endsWith(u8, text, ",\n"));
}

test "-1 writes one capability per line" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const result = try runTest(&.{ "infocmp", "-1" }, xterm_env, &out.writer);
    try testing.expectEqual(@as(u8, 0), result.code);

    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "\n\tam,\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n\tcup=\\E[%i%p1%d;%p2%dH,\n") != null);
    // One capability per line: no ", " separator inside a line.
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next(); // names
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try testing.expect(line[0] == '\t');
        try testing.expect(line[line.len - 1] == ',');
        try testing.expect(std.mem.indexOf(u8, line, ", ") == null);
    }
}

test "-T overrides TERM and attaches to the option" {
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const result = try runTest(&.{ "infocmp", "-T", "xterm" }, .empty, &out.writer);
        try testing.expectEqual(@as(u8, 0), result.code);
        try testing.expect(std.mem.startsWith(u8, out.written(), "xterm|"));
    }
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const result = try runTest(&.{ "infocmp", "-Tscreen" }, .empty, &out.writer);
        try testing.expectEqual(@as(u8, 0), result.code);
        try testing.expect(std.mem.startsWith(u8, out.written(), "screen|"));
    }
}

test "a positional name selects the entry" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const result = try runTest(&.{ "infocmp", "screen" }, .empty, &out.writer);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expect(std.mem.startsWith(u8, out.written(), "screen|"));
}

test "unknown and missing terminals report messages" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const unknown = try runTest(&.{"infocmp"}, unknown_term_env, &out.writer);
    try testing.expectEqual(@as(u8, 1), unknown.code);
    try testing.expectEqualStrings("zz_no_such_terminal", unknown.message.?.unknown_terminal);
    try testing.expectEqualStrings("", out.written());

    const missing = try runTest(&.{"infocmp"}, .empty, &out.writer);
    try testing.expectEqual(@as(u8, 1), missing.code);
    try testing.expectEqual(Message.no_terminal, missing.message.?);
}

test "usage errors and -V" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const two_names = try runTest(&.{ "infocmp", "xterm", "screen" }, .empty, &out.writer);
    try testing.expectEqual(@as(u8, 1), two_names.code);
    try testing.expectEqual(Message.usage, two_names.message.?);

    const bad_option = try runTest(&.{ "infocmp", "-Z" }, .empty, &out.writer);
    try testing.expectEqual(@as(u8, 1), bad_option.code);
    try testing.expectEqual(Message.usage, bad_option.message.?);

    const version_result = try runTest(&.{ "infocmp", "-V" }, .empty, &out.writer);
    try testing.expectEqual(@as(u8, 0), version_result.code);
    try testing.expectEqualStrings("ncurses 6.4.0\n", out.written());
}

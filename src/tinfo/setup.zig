//! setupterm: resolve a terminal name through the terminfo search list,
//! the merged reader, and the compiled-in fallback table.
//!
//! Ports the lookup flow of `_nc_setupterm` in ncurses
//! `ncurses/tinfo/lib_setup.c`: TERM resolution, `_nc_read_entry2` over the
//! `_nc_first_db`/`_nc_next_db` list, then `_nc_fallback2` when the entry is
//! not on disk.

const std = @import("std");
const db = @import("db.zig");
const read = @import("read.zig");
const tt = @import("termtype.zig");
const fallback = @import("../gen/fallback.zig");

pub const Env = db.Env;
pub const Termtype = tt.Termtype;

pub const SetupError = error{
    /// No name was given and TERM is unset or empty.
    TermNotSet,
    /// The name is empty, a dot segment, or contains '/', ':' or NUL.
    InvalidName,
    /// The name is longer than ncurses' MAX_NAME_SIZE.
    NameTooLong,
    /// Neither the database nor the fallback table has the name.
    NotFound,
    OutOfMemory,
};

/// Resolve `name`, or TERM when `name` is null, to a compiled terminfo entry.
///
/// `io` supplies filesystem access for the database search. `env` is the
/// injected environment; tests pass literal pairs instead of the process
/// environment.
///
/// The returned Termtype borrows its names and string values from memory
/// allocated with `allocator`, or from static fallback data. Callers that
/// need to release it should pass an arena: Termtype carries no owning
/// pointer, so a plain allocator would leak the file bytes.
pub fn setupTerm(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: Env,
    name: ?[]const u8,
) SetupError!Termtype {
    return setupTermConfig(allocator, io, env, name, .{});
}

fn setupTermConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: Env,
    name: ?[]const u8,
    config: db.Config,
) SetupError!Termtype {
    const requested = name orelse (env.get("TERM") orelse return error.TermNotSet);
    if (name == null and requested.len == 0) return error.TermNotSet;
    db.validateName(requested) catch |err| switch (err) {
        error.InvalidName => return error.InvalidName,
        error.NameTooLong => return error.NameTooLong,
    };

    var list = try db.searchListConfig(allocator, env, config);
    defer list.deinit();

    for (list.items) |target| {
        switch (target) {
            .quickdump => |value| {
                const buffer = allocator.alloc(u8, db.MAX_ENTRY_SIZE) catch
                    return error.OutOfMemory;
                const used = db.decodeQuickDump(buffer, value);
                const entry: ?Termtype = if (used == 0)
                    null
                else
                    read.parseEntry(buffer[0..used]) catch null;
                if (entry) |candidate| {
                    if (fallback.matchesName(candidate.names, requested)) {
                        return candidate;
                    }
                }
                allocator.free(buffer);
            },
            .dir => |dir| {
                const path = db.entryPath(allocator, dir, requested) catch
                    return error.OutOfMemory;
                defer allocator.free(path);
                const bytes = std.Io.Dir.cwd().readFileAlloc(
                    io,
                    path,
                    allocator,
                    .limited(db.MAX_ENTRY_SIZE + 1),
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                const entry = read.parseEntry(bytes) catch {
                    allocator.free(bytes);
                    continue;
                };
                if (fallback.matchesName(entry.names, requested)) return entry;
                allocator.free(bytes);
            },
        }
    }

    if (fallback.lookup(requested)) |spec| return materialize(spec);
    return error.NotFound;
}

/// Build a Termtype from a fallback entry. All values are static literals.
fn materialize(spec: fallback.Entry) Termtype {
    var result: Termtype = .{ .names = spec.names };
    for (spec.booleans) |cap| result.booleans[cap.index] = if (cap.value) .on else .off;
    for (spec.numbers) |cap| result.numbers[cap.index] = cap.value;
    for (spec.strings) |cap| result.strings[cap.index] = .{ .value = cap.value };
    return result;
}

const testing = std.testing;

fn putU16(buffer: []u8, at: *usize, value: u16) void {
    buffer[at.*] = @truncate(value);
    buffer[at.* + 1] = @truncate(value >> 8);
    at.* += 2;
}

/// Minimal MAGIC2 entry: a name list, no booleans, one number (columns) and
/// no strings. Enough for the reader and for telling databases apart.
fn buildEntry(buffer: []u8, name: []const u8, columns: i32) []const u8 {
    var len: usize = 0;
    putU16(buffer, &len, tt.MAGIC2);
    putU16(buffer, &len, @intCast(name.len + 1));
    putU16(buffer, &len, 0); // booleans
    putU16(buffer, &len, 1); // numbers
    putU16(buffer, &len, 0); // strings
    putU16(buffer, &len, 0); // string table size
    @memcpy(buffer[len..][0..name.len], name);
    buffer[len + name.len] = 0;
    len += name.len + 1;
    if ((name.len + 1) % 2 != 0) {
        buffer[len] = 0xaa; // even_boundary
        len += 1;
    }
    const raw: u32 = @bitCast(columns);
    putU16(buffer, &len, @truncate(raw));
    putU16(buffer, &len, @truncate(raw >> 16));
    return buffer[0..len];
}

fn hexEncode(buffer: []u8, bytes: []const u8) []const u8 {
    const digits = "0123456789abcdef";
    for (bytes, 0..) |byte, index| {
        buffer[index * 2] = digits[byte >> 4];
        buffer[index * 2 + 1] = digits[byte & 0xf];
    }
    return buffer[0 .. bytes.len * 2];
}

test "setupTerm reads the system xterm entry end to end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const entry = try setupTerm(arena, io, .empty, "xterm");
    try testing.expect(std.mem.startsWith(u8, entry.names, "xterm"));
    try testing.expectEqual(@as(i32, 80), entry.numbers[0]); // columns
    try testing.expect(entry.strings[5].isValid()); // clear_screen
    try testing.expect(entry.strings[10].isValid()); // cursor_address

    // The result equals the merged reader over the same file.
    const path = try db.entryPath(arena, db.default_terminfo, "xterm");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(db.MAX_ENTRY_SIZE + 1),
    );
    const direct = try read.parseEntry(bytes);
    try testing.expectEqualStrings(direct.names, entry.names);
    try testing.expectEqual(direct.bool_count, entry.bool_count);
    try testing.expectEqual(direct.num_count, entry.num_count);
    try testing.expectEqual(direct.str_count, entry.str_count);
    try testing.expectEqual(direct.numbers[0], entry.numbers[0]);
}

test "TERM unset, invalid names and unknown names take the documented branches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    try testing.expectError(error.TermNotSet, setupTerm(arena, io, .empty, null));

    const empty_term: Env = .{ .pairs = &.{
        .{ .name = "TERM", .value = "" },
    } };
    try testing.expectError(error.TermNotSet, setupTerm(arena, io, empty_term, null));

    // A set TERM is used when no name is passed.
    const xterm_term: Env = .{ .pairs = &.{
        .{ .name = "TERM", .value = "xterm" },
    } };
    const from_env = try setupTerm(arena, io, xterm_term, null);
    try testing.expect(std.mem.startsWith(u8, from_env.names, "xterm"));

    try testing.expectError(error.InvalidName, setupTerm(arena, io, .empty, "dir/xterm"));
    try testing.expectError(error.InvalidName, setupTerm(arena, io, .empty, ".."));
    try testing.expectError(error.NotFound, setupTerm(arena, io, .empty, "zz-no-such-term"));
}

test "search precedence: TERMINFO over HOME over TERMINFO_DIRS" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "env/78");
    try tmp.dir.createDirPath(io, "env/73");
    try tmp.dir.createDirPath(io, "home/.terminfo/78");
    try tmp.dir.createDirPath(io, "home/.terminfo/73");
    try tmp.dir.createDirPath(io, "dirs/78");
    try tmp.dir.createDirPath(io, "dirs/73");
    try tmp.dir.createDirPath(io, "dirs/76");

    var buffer: [128]u8 = undefined;
    // xterm exists everywhere: TERMINFO must win.
    try tmp.dir.writeFile(io, .{ .sub_path = "env/78/xterm", .data = buildEntry(&buffer, "xterm", 100) });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.terminfo/78/xterm", .data = buildEntry(&buffer, "xterm", 200) });
    try tmp.dir.writeFile(io, .{ .sub_path = "dirs/78/xterm", .data = buildEntry(&buffer, "xterm", 300) });
    // screen exists in HOME and TERMINFO_DIRS: HOME must win.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.terminfo/73/screen", .data = buildEntry(&buffer, "screen", 201) });
    try tmp.dir.writeFile(io, .{ .sub_path = "dirs/73/screen", .data = buildEntry(&buffer, "screen", 301) });
    // vt100 exists only in TERMINFO_DIRS.
    try tmp.dir.writeFile(io, .{ .sub_path = "dirs/76/vt100", .data = buildEntry(&buffer, "vt100", 302) });

    const base = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const env_dir = try std.fmt.allocPrint(arena, "{s}/env", .{base});
    const home_dir = try std.fmt.allocPrint(arena, "{s}/home", .{base});
    const dirs_dir = try std.fmt.allocPrint(arena, "{s}/dirs", .{base});

    const env: Env = .{ .pairs = &.{
        .{ .name = "TERMINFO", .value = env_dir },
        .{ .name = "HOME", .value = home_dir },
        .{ .name = "TERMINFO_DIRS", .value = dirs_dir },
    } };

    const xterm = try setupTerm(arena, io, env, "xterm");
    try testing.expectEqual(@as(i32, 100), xterm.numbers[fallback.caps.numbers.cols]);

    const screen = try setupTerm(arena, io, env, "screen");
    try testing.expectEqual(@as(i32, 201), screen.numbers[fallback.caps.numbers.cols]);

    const vt100 = try setupTerm(arena, io, env, "vt100");
    try testing.expectEqual(@as(i32, 302), vt100.numbers[fallback.caps.numbers.cols]);
}

test "quick-dump TERMINFO_DIRS value is decoded and read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var entry_buffer: [128]u8 = undefined;
    const entry = buildEntry(&entry_buffer, "qtest", 42);
    var hex_buffer: [256]u8 = undefined;
    const value = try std.fmt.allocPrint(arena, "hex:{s}", .{hexEncode(&hex_buffer, entry)});

    const env: Env = .{ .pairs = &.{
        .{ .name = "TERMINFO_DIRS", .value = value },
    } };
    const result = try setupTerm(arena, io, env, "qtest");
    try testing.expectEqualStrings("qtest", result.names);
    try testing.expectEqual(@as(i32, 42), result.numbers[fallback.caps.numbers.cols]);
}

test "fallback selects a builtin entry when the database lookup fails" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "empty");

    const base = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const empty_dir = try std.fmt.allocPrint(arena, "{s}/empty", .{base});
    const env: Env = .{ .pairs = &.{
        .{ .name = "TERMINFO", .value = empty_dir },
    } };
    // Point the compiled-in default away from the real database so only the
    // temp tree and the fallback table are in play.
    const config: db.Config = .{ .terminfo = "/nonexistent", .dirs = &.{} };

    const xterm = try setupTermConfig(arena, io, env, "xterm", config);
    try testing.expect(std.mem.startsWith(u8, xterm.names, "xterm"));
    try testing.expect(xterm.strings[fallback.caps.strings.cup].isValid());

    const vt100 = try setupTermConfig(arena, io, env, "vt100-am", config);
    try testing.expect(std.mem.startsWith(u8, vt100.names, "vt100"));

    try testing.expectError(
        error.NotFound,
        setupTermConfig(arena, io, env, "no-such-term", config),
    );
}

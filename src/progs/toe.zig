//! `toe`: list terminfo entries.
//!
//! Ports the `typelist` walk of ncurses `progs/toe.c` over the merged database
//! search list and reader. Every leaf file under a terminfo directory is read,
//! and a name is listed only when the file name equals the entry's primary
//! name: alias links are skipped, exactly as the C hook sees them.
//!
//! `listEntries` is the testable core; it returns names sorted the way
//! `toe -s` orders them (by name, then database index). `main` is the thin CLI
//! wrapper that prints one name per line.

const std = @import("std");
const db = @import("../tinfo/db.zig");
const read = @import("../tinfo/read.zig");
const tt = @import("../tinfo/termtype.zig");

pub const version = "ncurses 6.4.0";

pub const Entry = struct {
    /// Primary terminfo name, owned by the listing.
    name: []const u8,
    /// Index of the database directory the entry came from.
    db_index: usize,
};

pub const Options = struct {
    /// Visit every database in the search list (`toe -a`); otherwise only the
    /// first directory, like plain `toe`.
    all: bool = false,
};

pub const ListError = error{OutOfMemory};

/// List entries using the compiled-in database layout.
pub fn listEntries(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: db.Env,
    options: Options,
) ListError![]Entry {
    return listEntriesConfig(allocator, io, env, .{}, options);
}

/// List entries over an explicit database configuration, as `setupTerm`
/// resolves the search order for a terminal name.
pub fn listEntriesConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: db.Env,
    config: db.Config,
    options: Options,
) ListError![]Entry {
    var search = db.searchListConfig(allocator, env, config) catch return error.OutOfMemory;
    defer search.deinit();

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.name);
        entries.deinit(allocator);
    }

    var db_index: usize = 0;
    for (search.items) |target| {
        const dir = switch (target) {
            .dir => |path| path,
            .quickdump => continue,
        };
        // Without -a, C toe stops after the first database that exists;
        // a missing directory (the usual macOS first entry) is skipped.
        if (try collectDir(allocator, io, dir, db_index, &entries)) {
            db_index += 1;
            if (!options.all) break;
        }
    }

    std.mem.sort(Entry, entries.items, {}, lessThan);
    return entries.toOwnedSlice(allocator) catch error.OutOfMemory;
}

pub fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    for (entries) |entry| allocator.free(entry.name);
    allocator.free(entries);
}

/// Walk `<dir>/<subdir>/<leaf>` and append each readable entry whose primary
/// name is the leaf name. Unreadable directories and files are skipped, as the
/// C loop continues past its perror calls.
fn collectDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    db_index: usize,
    entries: *std.ArrayList(Entry),
) ListError!bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer dir.close(io);

    var subdirs = dir.iterate();
    while (subdirs.next(io) catch return true) |subdir| {
        if (isDotName(subdir.name)) continue;
        var leaf_dir = dir.openDir(io, subdir.name, .{ .iterate = true }) catch continue;
        defer leaf_dir.close(io);

        var leaves = leaf_dir.iterate();
        while (leaves.next(io) catch return true) |leaf| {
            if (isDotName(leaf.name)) continue;
            switch (leaf.kind) {
                .file, .sym_link => {},
                else => continue,
            }
            const bytes = leaf_dir.readFileAlloc(
                io,
                leaf.name,
                allocator,
                .limited(db.MAX_ENTRY_SIZE),
            ) catch continue;
            defer allocator.free(bytes);
            const entry = read.parseEntry(bytes) catch continue;
            if (!std.mem.eql(u8, first_name(entry.names), leaf.name)) continue;

            const name = allocator.dupe(u8, leaf.name) catch return error.OutOfMemory;
            entries.append(allocator, .{ .name = name, .db_index = db_index }) catch {
                allocator.free(name);
                return error.OutOfMemory;
            };
        }
    }
    return true;
}

fn isDotName(name: []const u8) bool {
    return std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..");
}

/// The primary name: everything before the first '|' of the name field.
fn first_name(names: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, names, '|') orelse names.len;
    return names[0..end];
}

/// `toe -s` order: strcmp on the name, then the database index.
fn lessThan(_: void, a: Entry, b: Entry) bool {
    return switch (std.mem.order(u8, a.name, b.name)) {
        .lt => true,
        .gt => false,
        .eq => a.db_index < b.db_index,
    };
}

pub fn writeEntries(writer: *std.Io.Writer, entries: []const Entry) !void {
    for (entries) |entry| try writer.print("{s}\n", .{entry.name});
}

/// Thin CLI wrapper: `toe [-a] [-s] [-V]`.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var options: Options = .{};
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "-a")) {
            options.all = true;
        } else if (std.mem.eql(u8, arg, "-s")) {
            // The listing is always sorted.
        } else if (std.mem.eql(u8, arg, "-V")) {
            var version_buffer: [64]u8 = undefined;
            var version_out: std.Io.File.Writer = .init(.stdout(), io, &version_buffer);
            try version_out.interface.print("{s}\n", .{version});
            try version_out.interface.flush();
            std.process.exit(0);
        } else {
            usage(io);
        }
    }

    const env: db.Env = .{ .map = init.environ_map };
    const entries = listEntries(arena, io, env, options) catch |err| {
        fail(io, @errorName(err));
    };

    var buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    writeEntries(&stdout.interface, entries) catch |err| {
        fail(io, @errorName(err));
    };
    try stdout.interface.flush();
}

fn fail(io: std.Io, message: []const u8) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    stderr.interface.print("toe: {s}\n", .{message}) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(1);
}

fn usage(io: std.Io) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    stderr.interface.writeAll("usage: toe [-a] [-s] [-V]\n") catch {};
    stderr.interface.flush() catch {};
    std.process.exit(1);
}

const testing = std.testing;

fn putU16(buffer: []u8, at: *usize, value: u16) void {
    buffer[at.*] = @truncate(value);
    buffer[at.* + 1] = @truncate(value >> 8);
    at.* += 2;
}

/// Minimal MAGIC2 entry with a name list and no other content.
fn buildEntry(buffer: []u8, names: []const u8) []const u8 {
    var len: usize = 0;
    putU16(buffer, &len, tt.MAGIC2);
    putU16(buffer, &len, @intCast(names.len + 1));
    putU16(buffer, &len, 0); // booleans
    putU16(buffer, &len, 0); // numbers
    putU16(buffer, &len, 0); // strings
    putU16(buffer, &len, 0); // string table size
    @memcpy(buffer[len..][0..names.len], names);
    buffer[len + names.len] = 0;
    len += names.len + 1;
    if ((names.len + 1) % 2 != 0) {
        buffer[len] = 0xaa; // even_boundary
        len += 1;
    }
    return buffer[0..len];
}

fn tmpPath(allocator: std.mem.Allocator, tmp: *testing.TmpDir) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
}

test "listEntries walks a fixture tree and skips aliases and junk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const allocator = testing.allocator;
    var buffer: [128]u8 = undefined;
    try tmp.dir.createDirPath(testing.io, "61");
    try tmp.dir.createDirPath(testing.io, "7a");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "61/alpha",
        .data = buildEntry(&buffer, "alpha|alias|first entry"),
    });
    // An alias leaf whose primary name differs from the file name.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "61/gamma",
        .data = buildEntry(&buffer, "beta|gamma alias"),
    });
    // A hex directory's junk file and a stray file at the root.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "61/junk", .data = "not terminfo" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stray", .data = "not a directory" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "7a/zeta",
        .data = buildEntry(&buffer, "zeta|last entry"),
    });

    const root = try tmpPath(allocator, &tmp);
    defer allocator.free(root);
    const env: db.Env = .{ .pairs = &.{
        .{ .name = "TERMINFO", .value = root },
    } };
    const config: db.Config = .{ .terminfo = "", .dirs = &.{} };

    const entries = try listEntriesConfig(allocator, testing.io, env, config, .{});
    defer freeEntries(allocator, entries);

    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("alpha", entries[0].name);
    try testing.expectEqualStrings("zeta", entries[1].name);
    try testing.expectEqual(@as(usize, 0), entries[0].db_index);
}

test "listEntries name set equals system toe for the system database" {
    const allocator = testing.allocator;
    // Pin both sides to one existing root: the search list now includes
    // /lib/terminfo as well, and plain toe only lists its first database.
    const dir = for ([_][]const u8{ "/usr/share/terminfo", "/lib/terminfo" }) |candidate| {
        std.Io.Dir.cwd().access(testing.io, candidate, .{}) catch continue;
        break candidate;
    } else return error.SkipZigTest;

    const env: db.Env = .{ .pairs = &.{
        .{ .name = "TERMINFO", .value = dir },
    } };
    const entries = try listEntries(allocator, testing.io, env, .{});
    defer freeEntries(allocator, entries);

    const terminfo_env = try std.fmt.allocPrint(allocator, "TERMINFO={s}", .{dir});
    defer allocator.free(terminfo_env);
    const run = try std.process.run(allocator, testing.io, .{
        .argv = &.{ "/usr/bin/env", terminfo_env, "toe" },
        .stdout_limit = .limited(1 << 24),
        .stderr_limit = .limited(1 << 16),
    });
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);
    try testing.expect(run.term.success());

    var system = std.StringHashMap(void).init(allocator);
    defer system.deinit();
    var lines = std.mem.splitScalar(u8, run.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const name = line[0 .. std.mem.indexOfAny(u8, line, " \t") orelse line.len];
        try system.put(name, {});
    }

    try testing.expectEqual(system.count(), entries.len);
    for (entries) |entry| {
        try testing.expect(system.contains(entry.name));
    }
}

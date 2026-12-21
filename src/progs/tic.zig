//! terminfo compiler (`tic`).
//!
//! Ports the compile path of ncurses `progs/tic.c` at the behavior level the
//! rewrite plan requires: terminfo source text is split by the merged
//! scanner, parsed into capability lists, `use=`/`tc=` references are
//! resolved by the merged resolver, and each resolved entry is written with
//! the merged writer into a terminfo tree using the hexadecimal
//! first-letter leaf layout.
//!
//! `compile` is the testable core: it takes an allocator, an `Io`, the input
//! paths and an output directory (the `-o` equivalent). `main` is the thin
//! CLI wrapper that integration can later wire as an executable.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tt = @import("../tinfo/termtype.zig");
const scan = @import("../tinfo/scan.zig");
const parse = @import("../tinfo/parse.zig");
const write = @import("../tinfo/write.zig");
const db = @import("../tinfo/db.zig");

/// Largest source file accepted.
pub const MAX_SOURCE_SIZE = 64 << 20;

/// ncurses' default VT100 alternate character set mapping
/// (`VT_ACSC` in `ncurses/curses.priv.h`), used by the `fixup_acsc` pass in
/// `ncurses/tinfo/comp_parse.c`.
pub const VT_ACSC = "``aaffggiijjkkllmmnnooppqqrrssttuuvvwwxxyyzz{{||}}~~";

/// Capability indexes used by the post-resolution fixup.
const ACS_CHARS = 146;
const ENTER_ALT_CHARSET_MODE = 25;
const EXIT_ALT_CHARSET_MODE = 38;

pub const Options = struct {
    /// Verbosity, mirroring `tic -v`: 1 reports the final counts, 2 also
    /// reports each written entry.
    verbose: u8 = 0,
    /// Reject malformed source entries (wrong capability types, invalid
    /// names, missing or cyclic `use=` references) with typed errors.
    strict: bool = true,
    /// Destination for verbose text; null discards it.
    log: ?*std.Io.Writer = null,
};

pub const Counts = struct {
    /// Parsed source entries.
    entries: usize = 0,
    /// Primary entries written.
    written: usize = 0,
    /// Alias names written beside their primary entry.
    aliases: usize = 0,
    /// Extended capability tokens ignored, matching tic without `-x`.
    extended_ignored: usize = 0,
};

pub const CompileError = error{
    NoInputFiles,
    EmptyEntryName,
    InvalidEntryName,
    NameTooLong,
    WrongCapabilityType,
    InvalidUseClause,
    MissingUse,
    UseCycle,
    InvalidEscape,
    EntryTooLarge,
    InvalidExtended,
    InputReadFailed,
    OutputWriteFailed,
    OutOfMemory,
};

/// Compile every entry in `input_paths` into a terminfo tree under `out_dir`.
pub fn compile(
    allocator: Allocator,
    io: std.Io,
    input_paths: []const []const u8,
    out_dir: []const u8,
    options: Options,
) CompileError!Counts {
    if (input_paths.len == 0) return error.NoInputFiles;

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    for (input_paths) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            allocator,
            .limited(MAX_SOURCE_SIZE),
        ) catch return error.InputReadFailed;
        defer allocator.free(bytes);
        try source.appendSlice(allocator, bytes);
        if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') {
            try source.append(allocator, '\n');
        }
    }

    var counts: Counts = .{};
    if (options.strict) {
        counts.extended_ignored = try validateSource(allocator, source.items);
    }

    const entries = parse.parseSource(allocator, source.items) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEscape,
    };
    defer parse.freeEntries(allocator, entries);
    counts.entries = entries.len;

    var resolver = parse.Resolver.init(allocator, entries) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UseNotFound, error.UseCycle => unreachable,
    };
    defer resolver.deinit();

    std.Io.Dir.cwd().createDirPath(io, out_dir) catch
        return error.OutputWriteFailed;

    var rewrite_arena = std.heap.ArenaAllocator.init(allocator);
    defer rewrite_arena.deinit();

    for (0..entries.len) |index| {
        var term = resolver.resolveIndex(index) catch |err| return switch (err) {
            error.UseNotFound => error.MissingUse,
            error.UseCycle => error.UseCycle,
            error.OutOfMemory => error.OutOfMemory,
        };
        fixupAcs(&term);
        try rewriteTparmStrings(rewrite_arena.allocator(), &term);
        trimWriteLimits(&term);
        try writeTree(allocator, io, out_dir, &term, &counts, options);
    }

    reportCounts(options, counts, out_dir);
    return counts;
}

/// Walk the source text before parsing and reject malformed entries the
/// parser would otherwise absorb silently, mirroring `_nc_parse_entry`'s
/// type checks but turning its warnings into errors. Returns the number of
/// extended capability tokens seen.
fn validateSource(allocator: Allocator, source: []const u8) CompileError!usize {
    var extended: usize = 0;
    var scanner = scan.EntryScanner.init(source);
    while (true) {
        const raw = (scanner.next(allocator) catch return error.OutOfMemory) orelse break;
        defer allocator.free(raw.body);
        try validateNameField(raw.names);

        var tokenizer = scan.Tokenizer.init(raw.body, allocator);
        defer tokenizer.deinit();
        while (true) {
            const token = (tokenizer.next() catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.TruncatedEscape => error.InvalidEscape,
            }) orelse break;
            if (std.mem.eql(u8, token.name, "use") or std.mem.eql(u8, token.name, "tc")) {
                if (token.kind != .string or token.string.len == 0) {
                    return error.InvalidUseClause;
                }
                try validateEntryName(token.string);
                continue;
            }

            const cap = parse.lookupCap(token.name) orelse {
                extended += 1;
                continue;
            };
            if (token.kind == .cancelled) continue;
            // ncurses treats a string capability without `=` as empty.
            if (cap.kind == .string and token.kind == .boolean) continue;
            const matches = switch (cap.kind) {
                .boolean => token.kind == .boolean,
                .number => token.kind == .number,
                .string => token.kind == .string,
            };
            if (!matches) return error.WrongCapabilityType;
        }
    }
    return extended;
}

fn validateNameField(names: []const u8) CompileError!void {
    if (names.len == 0) return error.EmptyEntryName;
    const total = nameCount(names);
    var index: usize = 0;
    var parts = std.mem.splitScalar(u8, names, '|');
    while (parts.next()) |part| : (index += 1) {
        // The last name is the description; tic never uses it as an alias.
        if (total > 1 and index == total - 1) break;
        try validateEntryName(part);
    }
}

/// Port of `valid_entryname` from `ncurses/tinfo/parse_entry.c`.
fn validateEntryName(name: []const u8) CompileError!void {
    if (name.len == 0) return error.EmptyEntryName;
    if (name.len > tt.MAX_NAME_SIZE) return error.NameTooLong;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.InvalidEntryName;
    }
    var first = true;
    for (name) |ch| {
        if (ch <= ' ' or ch > '~') return error.InvalidEntryName;
        if (std.mem.indexOfScalar(u8, "/\\|=,:", ch) != null) return error.InvalidEntryName;
        if (!first and (ch == '#' or ch == '@')) return error.InvalidEntryName;
        first = false;
    }
}

fn validateOutputName(name: []const u8, strict: bool) CompileError!void {
    if (strict) return validateEntryName(name);
    db.validateName(name) catch |err| return switch (err) {
        error.InvalidName => error.InvalidEntryName,
        error.NameTooLong => error.NameTooLong,
    };
}

fn nameCount(names: []const u8) usize {
    var count: usize = 1;
    for (names) |ch| {
        if (ch == '|') count += 1;
    }
    return count;
}

/// `_nc_write_entry` writes only the standard capabilities before the
/// generated term.h write limits unless extended names are enabled (`-x`).
fn trimWriteLimits(term: *tt.Termtype) void {
    for (parse.BOOLWRITE..tt.BOOLCOUNT) |index| term.booleans[index] = tt.ABSENT_BOOLEAN;
    for (parse.NUMWRITE..tt.NUMCOUNT) |index| term.numbers[index] = tt.ABSENT_NUMERIC;
    for (parse.STRWRITE..tt.STRCOUNT) |index| term.strings[index] = tt.ABSENT_STRING;
}

const StrtoL = struct { value: i64, end: usize };

/// Minimal `strtol(..., 0)` for the `%{number}` rewrite: optional whitespace
/// and sign, then decimal, `0x` hexadecimal or leading-zero octal digits.
fn parseStrtoL(input: []const u8) ?StrtoL {
    var index: usize = 0;
    while (index < input.len and std.ascii.isWhitespace(input[index])) index += 1;
    var negative = false;
    if (index < input.len and (input[index] == '+' or input[index] == '-')) {
        negative = input[index] == '-';
        index += 1;
    }
    var base: u8 = 10;
    if (index + 1 < input.len and input[index] == '0' and
        (input[index + 1] == 'x' or input[index + 1] == 'X'))
    {
        base = 16;
        index += 2;
    } else if (index < input.len and input[index] == '0') {
        base = 8;
    }
    var value: i64 = 0;
    var digits: usize = 0;
    while (index < input.len) : (index += 1) {
        const digit: u8 = switch (input[index]) {
            '0'...'9' => input[index] - '0',
            'a'...'f' => input[index] - 'a' + 10,
            'A'...'F' => input[index] - 'A' + 10,
            else => break,
        };
        if (digit >= base) break;
        const wide_digit: i64 = digit;
        const wide_base: i64 = base;
        if (value > @divTrunc(std.math.maxInt(i64) - wide_digit, wide_base)) {
            value = std.math.maxInt(i64);
        } else {
            value = value * wide_base + wide_digit;
        }
        digits += 1;
    }
    if (digits == 0) return null;
    return .{ .value = if (negative) -value else value, .end = index };
}

/// Port of tic's `write_it` string shortening: turn `%{number}` into the
/// shorter `%'char'` when the number is a printable character and the result
/// is shorter than the original string. Rewritten strings live in `arena`.
fn rewriteTparmStrings(arena: Allocator, term: *tt.Termtype) !void {
    for (0..tt.STRCOUNT) |cap| {
        const value = term.strings[cap].bytes() orelse continue;
        if (std.mem.indexOfScalar(u8, value, '{') == null) continue;

        var out: std.ArrayList(u8) = .empty;
        var index: usize = 0;
        while (index < value.len) {
            const ch = value[index];
            index += 1;
            try out.append(arena, ch);
            if (ch == '\\') {
                if (index >= value.len) break;
                try out.append(arena, value[index]);
                index += 1;
            } else if (ch == '%' and index < value.len and value[index] == '{') {
                const parsed = parseStrtoL(value[index + 1 ..]) orelse continue;
                if (index + 1 + parsed.end >= value.len) continue;
                if (value[index + 1 + parsed.end] != '}') continue;
                const number = parsed.value;
                if (number <= 0 or number == '\\' or number >= 127) continue;
                if (number < 0x20 or number > 0x7e) continue;
                try out.append(arena, '\'');
                try out.append(arena, @intCast(number));
                try out.append(arena, '\'');
                index = index + 1 + parsed.end + 1;
            }
        }
        if (out.items.len < value.len) {
            term.strings[cap] = .{ .value = try out.toOwnedSlice(arena) };
        }
    }
}

/// Post-resolution fixup from ncurses `comp_parse.c`: synthesize the default
/// VT100 `acs_chars` map when the entry has smacs/rmacs but no acsc.
fn fixupAcs(term: *tt.Termtype) void {
    if (term.strings[ACS_CHARS] == .absent and
        term.strings[ENTER_ALT_CHARSET_MODE].isValid() and
        term.strings[EXIT_ALT_CHARSET_MODE].isValid())
    {
        term.strings[ACS_CHARS] = .{ .value = VT_ACSC };
    }
}

fn writeTree(
    allocator: Allocator,
    io: std.Io,
    out_dir: []const u8,
    term: *const tt.Termtype,
    counts: *Counts,
    options: Options,
) CompileError!void {
    var buffer: [tt.MAX_ENTRY_SIZE2]u8 = undefined;
    const bytes = write.writeEntry(term, &buffer) catch |err| return switch (err) {
        error.NoTerminalName => error.EmptyEntryName,
        error.NameTooLong => error.NameTooLong,
        error.BufferTooSmall, error.EntryTooLarge => error.EntryTooLarge,
        error.InvalidExtended => error.InvalidExtended,
    };

    const total = nameCount(term.names);
    var index: usize = 0;
    var parts = std.mem.splitScalar(u8, term.names, '|');
    while (parts.next()) |part| : (index += 1) {
        if (total > 1 and index == total - 1) break;
        try validateOutputName(part, options.strict);
        try writeLeaf(allocator, io, out_dir, part, bytes);
        if (index == 0) {
            counts.written += 1;
            if (options.verbose >= 2) {
                if (options.log) |log| log.print("wrote {s}\n", .{part}) catch {};
            }
        } else {
            counts.aliases += 1;
        }
    }
}

fn writeLeaf(
    allocator: Allocator,
    io: std.Io,
    out_dir: []const u8,
    name: []const u8,
    bytes: []const u8,
) CompileError!void {
    const path = db.entryPath(allocator, out_dir, name) catch return error.OutOfMemory;
    defer allocator.free(path);
    const leaf = std.fs.path.dirname(path) orelse out_dir;
    std.Io.Dir.cwd().createDirPath(io, leaf) catch return error.OutputWriteFailed;
    // Remove a previous name (tic unlinks aliases before rewriting them) so a
    // stale symlink can never redirect the write into another entry.
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return error.OutputWriteFailed,
    };
    std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = bytes,
    }) catch return error.OutputWriteFailed;
}

fn reportCounts(options: Options, counts: Counts, out_dir: []const u8) void {
    if (options.verbose == 0) return;
    const log = options.log orelse return;
    log.print("{d} entries written to {s}\n", .{ counts.written, out_dir }) catch {};
    if (counts.aliases != 0) {
        log.print("{d} aliases written\n", .{counts.aliases}) catch {};
    }
    if (counts.extended_ignored != 0) {
        log.print("{d} extended capabilities ignored\n", .{counts.extended_ignored}) catch {};
    }
}

/// Thin CLI wrapper: `tic [-v] -o <dir> <file>...`.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var out_dir: ?[]const u8 = null;
    var verbose: u8 = 0;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(arena);

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "-o")) {
            index += 1;
            if (index >= args.len) usage(io);
            out_dir = args[index];
        } else if (std.mem.eql(u8, arg, "-v")) {
            verbose = @max(verbose, 1);
        } else if (std.mem.startsWith(u8, arg, "-v")) {
            const level = std.fmt.parseInt(u8, arg[2..], 10) catch usage(io);
            verbose = @max(verbose, level);
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            usage(io);
        } else if (arg.len > 0 and arg[0] == '-') {
            usage(io);
        } else {
            try paths.append(arena, arg);
        }
    }

    const destination = out_dir orelse usage(io);
    if (paths.items.len == 0) usage(io);

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const log = &stderr_writer.interface;

    _ = compile(arena, io, paths.items, destination, .{
        .verbose = verbose,
        .log = log,
    }) catch |err| {
        log.print("tic: {s}\n", .{@errorName(err)}) catch {};
        log.flush() catch {};
        std.process.exit(1);
    };
    log.flush() catch {};
}

fn usage(io: std.Io) noreturn {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    writer.interface.writeAll("usage: tic [-v] -o <dir> <file>...\n") catch {};
    writer.interface.flush() catch {};
    std.process.exit(2);
}

const testing = std.testing;
const reader = @import("../tinfo/read.zig");

fn tmpPath(allocator: Allocator, tmp: *testing.TmpDir) ![]u8 {
    return std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
}

/// Collect a tree as case-folded relative paths to file bytes. The master
/// source contains alias pairs that differ only in case (2621a and 2621A),
/// so on a case-insensitive filesystem the surviving filename case for a
/// folded path depends on alias write order. Comparing folded paths keeps
/// the byte identity check while ignoring that unstable case.
fn collectTree(allocator: Allocator, io: std.Io, root: []const u8) !std.StringHashMap([]u8) {
    var map = std.StringHashMap([]u8).init(allocator);
    errdefer map.deinit();
    var stack = std.ArrayList([]u8).empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, try allocator.dupe(u8, root));
    while (stack.pop()) |dir_path| {
        defer allocator.free(dir_path);
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
            switch (entry.kind) {
                .directory => try stack.append(allocator, child),
                .file => {
                    const bytes = try dir.readFileAlloc(io, entry.name, allocator, .unlimited);
                    const rel = child[root.len + 1 ..];
                    const folded = try allocator.dupe(u8, rel);
                    for (folded) |*c| c.* = std.ascii.toLower(c.*);
                    allocator.free(child);
                    const existing = map.get(folded);
                    if (existing) |prev| {
                        if (!std.mem.eql(u8, prev, bytes)) return error.TreeMismatch;
                    } else {
                        try map.put(folded, bytes);
                    }
                },
                else => allocator.free(child),
            }
        }
    }
    return map;
}

test "strict checks reject malformed entries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(testing.allocator, &tmp);
    defer testing.allocator.free(root);
    const out = try std.fmt.allocPrint(testing.allocator, "{s}/out", .{root});
    defer testing.allocator.free(out);
    const input = try std.fmt.allocPrint(testing.allocator, "{s}/bad.src", .{root});
    defer testing.allocator.free(input);

    const cases = [_]struct { source: []const u8, expected: anyerror }{
        .{ .source = "bad|bad entry,\n\tcols=80,\n", .expected = error.WrongCapabilityType },
        .{ .source = "bad|bad entry,\n\tuse=missing,\n", .expected = error.MissingUse },
        .{ .source = "loop-a|a,\n\tuse=loop-b,\nloop-b|b,\n\tuse=loop-a,\n", .expected = error.UseCycle },
        .{ .source = "bad name|bad entry,\n\tam,\n", .expected = error.InvalidEntryName },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.src", .data = case.source });
        try testing.expectError(case.expected, compile(
            testing.allocator,
            testing.io,
            &.{input},
            out,
            .{},
        ));
    }
}

test "compiles entries into the hexadecimal leaf layout" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = testing.allocator;
    const root = try tmpPath(allocator, &tmp);
    defer allocator.free(root);
    const out = try std.fmt.allocPrint(allocator, "{s}/out", .{root});
    defer allocator.free(out);
    const input = try std.fmt.allocPrint(allocator, "{s}/mini.src", .{root});
    defer allocator.free(input);

    const source =
        "base|base entry,\n" ++
        "\tam, cols#80,\n" ++
        "top|alias1|top entry,\n" ++
        "\tuse=base, lines#24,\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mini.src", .data = source });

    const counts = try compile(allocator, testing.io, &.{input}, out, .{});
    try testing.expectEqual(@as(usize, 2), counts.entries);
    try testing.expectEqual(@as(usize, 2), counts.written);
    try testing.expectEqual(@as(usize, 1), counts.aliases);

    const top_path = try std.fmt.allocPrint(allocator, "{s}/74/top", .{out});
    defer allocator.free(top_path);
    const alias_path = try std.fmt.allocPrint(allocator, "{s}/61/alias1", .{out});
    defer allocator.free(alias_path);
    const base_path = try std.fmt.allocPrint(allocator, "{s}/62/base", .{out});
    defer allocator.free(base_path);

    const top_bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        top_path,
        allocator,
        .limited(tt.MAX_ENTRY_SIZE2),
    );
    defer allocator.free(top_bytes);
    const top = try reader.parseEntry(top_bytes);
    try testing.expectEqualStrings("top|alias1|top entry", top.names);
    try testing.expectEqual(tt.Boolean.on, top.booleans[1]); // am from base
    try testing.expectEqual(@as(i32, 80), top.numbers[0]); // cols from base
    try testing.expectEqual(@as(i32, 24), top.numbers[2]); // lines own

    const alias_bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        alias_path,
        allocator,
        .limited(tt.MAX_ENTRY_SIZE2),
    );
    defer allocator.free(alias_bytes);
    try testing.expectEqualSlices(u8, top_bytes, alias_bytes);

    const base_bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        base_path,
        allocator,
        .limited(tt.MAX_ENTRY_SIZE2),
    );
    defer allocator.free(base_bytes);
    const base = try reader.parseEntry(base_bytes);
    try testing.expectEqual(tt.Boolean.on, base.booleans[1]);
    try testing.expectEqual(@as(i32, 80), base.numbers[0]);
}

test "verbose output reports entry and alias counts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = testing.allocator;
    const root = try tmpPath(allocator, &tmp);
    defer allocator.free(root);
    const out = try std.fmt.allocPrint(allocator, "{s}/out", .{root});
    defer allocator.free(out);
    const input = try std.fmt.allocPrint(allocator, "{s}/verbose.src", .{root});
    defer allocator.free(input);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "verbose.src",
        .data = "one|first,\n\tam,\n" ++
            "two|alias|second,\n\tuse=one,\n",
    });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var log_buffer = std.Io.Writer.Allocating.init(arena.allocator());

    const counts = try compile(allocator, testing.io, &.{input}, out, .{
        .verbose = 1,
        .log = &log_buffer.writer,
    });
    try testing.expectEqual(@as(usize, 2), counts.written);
    try testing.expectEqual(@as(usize, 1), counts.aliases);

    const text = log_buffer.written();
    try testing.expect(std.mem.indexOf(u8, text, "2 entries written") != null);
    try testing.expect(std.mem.indexOf(u8, text, "1 aliases written") != null);
}

test "terminfo.src compiles to the reference tic tree" {
    const source_path = "/Users/priyanshu/git/ncurses/misc/terminfo.src";
    const reference_tic = "/Users/priyanshu/git/ncurses/build-wide/progs/tic";
    const cwd = std.Io.Dir.cwd();
    cwd.access(testing.io, source_path, .{}) catch return error.SkipZigTest;
    cwd.access(testing.io, reference_tic, .{ .execute = true }) catch return error.SkipZigTest;

    var our_tmp = testing.tmpDir(.{});
    defer our_tmp.cleanup();
    var ref_tmp = testing.tmpDir(.{});
    defer ref_tmp.cleanup();

    const allocator = testing.allocator;
    const our_root = try tmpPath(allocator, &our_tmp);
    defer allocator.free(our_root);
    const ref_root = try tmpPath(allocator, &ref_tmp);
    defer allocator.free(ref_root);
    const our_out = try std.fmt.allocPrint(allocator, "{s}/out", .{our_root});
    defer allocator.free(our_out);
    const ref_out = try std.fmt.allocPrint(allocator, "{s}/out", .{ref_root});
    defer allocator.free(ref_out);

    const counts = try compile(allocator, testing.io, &.{source_path}, our_out, .{});
    try testing.expectEqual(@as(usize, 1816), counts.entries);
    try testing.expectEqual(@as(usize, 1816), counts.written);

    const ref_run = try std.process.run(allocator, testing.io, .{
        .argv = &.{ reference_tic, "-o", ref_out, source_path },
        .stderr_limit = .limited(1 << 20),
    });
    defer allocator.free(ref_run.stdout);
    defer allocator.free(ref_run.stderr);
    try testing.expect(ref_run.term.success());

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var ref_tree = collectTree(arena.allocator(), testing.io, ref_out) catch |err| {
        return err;
    };
    defer ref_tree.deinit();
    var our_tree = collectTree(arena.allocator(), testing.io, our_out) catch |err| {
        return err;
    };
    defer our_tree.deinit();
    try testing.expectEqual(ref_tree.count(), our_tree.count());
    var entries = ref_tree.iterator();
    while (entries.next()) |entry| {
        const ours = our_tree.get(entry.key_ptr.*) orelse return error.TestUnexpectedResult;
        if (!std.mem.eql(u8, entry.value_ptr.*, ours)) {
            std.debug.print("tree mismatch at {s}\n", .{entry.key_ptr.*});
            return error.TestUnexpectedResult;
        }
    }
}

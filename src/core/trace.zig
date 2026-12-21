//! Comptime gated tracing in the spirit of ncurses' `TRACE` macros
//! (curses.priv.h): `T(...)` and `TR(mask, ...)` compile away when tracing is
//! disabled, and cost one integer mask test when enabled at runtime.
//!
//! Ported concepts: the `TRACE` compile gate, the `T`/`TR` macro pair, the
//! `TRACE_*` category vocabulary from include/curses.tail, and the
//! `NCURSES_TRACE` environment string parsed by `curses_trace` in
//! ncurses/trace/lib_trace.c. The environment string is injected by the
//! caller instead of read with `getenv`, and the runtime state lives in a
//! caller-owned `Trace` value instead of the global `_nc_tracing` and trace
//! `FILE *`.
//!
//! The numeric mask layout is this module's own: `calls` is bit 0 so that
//! `NCURSES_TRACE=1` traces calls, which the rewrite plan's live lanes
//! require. ncurses instead assigns `TRACE_TIMES` to bit 0 and
//! `TRACE_CALLS` to 0x20. Named tokens use the ncurses category names, so
//! `NCURSES_TRACE=calls` means the same thing in both.
//!
//! Zig evaluates call arguments even when the callee body is compiled away,
//! so a disabled `emit` still evaluates its argument expressions; it does no
//! formatting and writes nothing.

const std = @import("std");

/// Trace categories, named after the ncurses `TRACE_*` masks.
pub const Category = enum {
    /// All curses calls (`TRACE_CALLS`), enabled by `NCURSES_TRACE=1`.
    calls,
    /// User and system times of updates (`TRACE_TIMES`).
    times,
    /// `tputs` calls (`TRACE_TPUTS`).
    tputs,
    /// Update actions, old and new screens (`TRACE_UPDATE`).
    update,
    /// Cursor moves and scrolls (`TRACE_MOVE`).
    move,
    /// All character outputs (`TRACE_CHARPUT`).
    charput,
    /// Virtual character puts (`TRACE_VIRTPUT`).
    virtput,
    /// Low-level input processing (`TRACE_IEVENT`).
    ievent,
    /// TTY control bits (`TRACE_BITS`).
    bits,
    /// Internal and nested calls (`TRACE_ICALLS`).
    icalls,
    /// Per-character calls (`TRACE_CCALLS`).
    ccalls,
    /// Terminfo and termcap reads and writes (`TRACE_DATABASE`).
    database,
    /// Attribute updates (`TRACE_ATTRS`).
    attrs,

    /// The single-bit mask for this category.
    pub fn mask(self: Category) u32 {
        return @as(u32, 1) << @intCast(@backingInt(self));
    }
};

/// Every named category, the equivalent of `TRACE_MAXIMUM` for this layout.
pub const all: u32 = blk: {
    var mask: u32 = 0;
    for (@typeInfo(Category).@"enum".field_values) |value| {
        mask |= @as(u32, 1) << value;
    }
    break :blk mask;
};

/// Mask parse failures. Callers that read an environment string treat them
/// as "tracing off", matching `_nc_getenv_num` returning -1.
pub const ParseError = error{Invalid};

/// Parse an `NCURSES_TRACE` style specification into a mask.
///
/// Accepted forms, comma separated and case insensitive for names:
/// - empty or whitespace: 0 (off)
/// - a number in Zig's `parseInt` base-0 syntax: `0`, `1`, `0x20`, ...
/// - a category name: `calls`, `attrs`, ...
/// - `all`: every named category
///
/// A bare `1` enables `calls` because `calls` is bit 0. Any unknown token or
/// empty list element fails with `error.Invalid`.
pub fn parseMask(spec: []const u8) ParseError!u32 {
    const trimmed = std.mem.trim(u8, spec, " \t\r\n");
    if (trimmed.len == 0) return 0;

    var mask: u32 = 0;
    var tokens = std.mem.splitScalar(u8, trimmed, ',');
    while (tokens.next()) |raw| {
        const token = std.mem.trim(u8, raw, " \t\r\n");
        if (token.len == 0) return error.Invalid;

        if (std.ascii.eqlIgnoreCase(token, "all")) {
            mask |= all;
        } else if (std.fmt.parseInt(u32, token, 0)) |value| {
            mask |= value;
        } else |_| {
            mask |= categoryByName(token) orelse return error.Invalid;
        }
    }
    return mask;
}

/// Look up a category by its ncurses name, case insensitive.
fn categoryByName(name: []const u8) ?u32 {
    const info = @typeInfo(Category).@"enum";
    inline for (info.field_names, info.field_values) |field_name, value| {
        if (std.ascii.eqlIgnoreCase(name, field_name)) {
            return (@as(u32, 1) << value);
        }
    }
    return null;
}

/// Parse an optional environment value, treating anything invalid as off.
pub fn maskFromEnv(spec: ?[]const u8) u32 {
    const text = spec orelse return 0;
    return parseMask(text) catch 0;
}

/// Build a trace handle with `enabled` fixed at comptime.
///
/// `Trace(false)` compiles every emit body away; `Trace(true)` keeps one
/// `mask & category` test on the runtime path.
pub fn Trace(comptime enabled: bool) type {
    return struct {
        const Self = @This();

        /// Runtime category mask, normally from `NCURSES_TRACE`.
        mask: u32 = 0,
        /// Destination for trace lines, or null to discard them.
        writer: ?*std.Io.Writer = null,

        pub fn init(mask: u32, writer: ?*std.Io.Writer) Self {
            return .{ .mask = mask, .writer = writer };
        }

        /// Build from an injected `NCURSES_TRACE` style string.
        pub fn fromEnv(spec: ?[]const u8, writer: ?*std.Io.Writer) Self {
            return .{ .mask = maskFromEnv(spec), .writer = writer };
        }

        /// True when any category is enabled. Always false when disabled at
        /// comptime.
        pub fn isEnabled(self: Self) bool {
            if (comptime !enabled) return false;
            return self.mask != 0;
        }

        /// True when `category` is enabled. Always false when disabled at
        /// comptime.
        pub fn enabledFor(self: Self, category: Category) bool {
            if (comptime !enabled) return false;
            return (self.mask & category.mask()) != 0;
        }

        /// Write one trace line, `fmt` plus a newline, when `category` is
        /// enabled. Mirrors `_tracef` in lib_trace.c.
        pub fn emit(
            self: *Self,
            comptime category: Category,
            comptime fmt: []const u8,
            args: anytype,
        ) void {
            if (comptime !enabled) return;
            if (!self.enabledFor(category)) return;
            const writer = self.writer orelse return;
            writer.print(fmt ++ "\n", args) catch {};
        }

        /// `T_CALLED`: a call entry line, `called {` followed by `fmt`.
        /// The literal brace is escaped for the format string.
        pub fn called(self: *Self, comptime fmt: []const u8, args: anytype) void {
            self.emit(.calls, "called {{" ++ fmt, args);
        }

        /// `T_RETURN`: a call exit line, `return }` followed by `fmt`.
        pub fn returned(self: *Self, comptime fmt: []const u8, args: anytype) void {
            self.emit(.calls, "return }}" ++ fmt, args);
        }
    };
}

test "disabled trace emits nothing" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);

    // Comptime disabled: mask parsing still runs, the emit bodies do not.
    var off = Trace(false).fromEnv("all", &writer);
    try std.testing.expect(!off.isEnabled());
    try std.testing.expect(!off.enabledFor(.calls));
    off.called("newwin({d}, {d})", .{ 1, 2 });
    off.returned("delwin({d})", .{3});
    off.emit(.attrs, "attrs {d}", .{4});
    try std.testing.expectEqualStrings("", writer.buffered());

    // Runtime disabled: compiled in, but the mask is zero.
    var masked = Trace(true).fromEnv("0", &writer);
    try std.testing.expect(!masked.isEnabled());
    masked.called("newwin({d}, {d})", .{ 1, 2 });
    try std.testing.expectEqualStrings("", writer.buffered());

    var empty = Trace(true).fromEnv("", &writer);
    empty.called("delwin({d})", .{3});
    try std.testing.expectEqualStrings("", writer.buffered());

    // A category outside the mask is filtered at runtime.
    var attrs_only = Trace(true).fromEnv("attrs", &writer);
    attrs_only.called("newwin({d})", .{1});
    try std.testing.expectEqualStrings("", writer.buffered());
}

test "mask parsing for off calls and all" {
    try std.testing.expectEqual(@as(u32, 0), try parseMask(""));
    try std.testing.expectEqual(@as(u32, 0), try parseMask(" \t"));
    try std.testing.expectEqual(@as(u32, 0), try parseMask("0"));

    try std.testing.expectEqual(Category.calls.mask(), try parseMask("1"));
    try std.testing.expectEqual(Category.calls.mask(), try parseMask("calls"));

    const parsed_all = try parseMask("all");
    try std.testing.expectEqual(all, parsed_all);
    inline for (@typeInfo(Category).@"enum".field_values) |value| {
        const category: Category = @fromBackingInt(@intCast(value));
        try std.testing.expect((parsed_all & category.mask()) != 0);
    }

    try std.testing.expectEqual(
        Category.calls.mask() | Category.attrs.mask(),
        try parseMask("calls, attrs"),
    );
    try std.testing.expectEqual(Category.calls.mask() | 0x8, try parseMask("1,0x8"));
    try std.testing.expectEqual(@as(u32, 8), try parseMask("0x8"));

    try std.testing.expectError(error.Invalid, parseMask("bogus"));
    try std.testing.expectError(error.Invalid, parseMask("1,"));
    try std.testing.expectError(error.Invalid, parseMask("calls,"));
    try std.testing.expectEqual(@as(u32, 0), maskFromEnv(null));
    try std.testing.expectEqual(@as(u32, 0), maskFromEnv("bogus"));
}

test "enabled trace contains newwin" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var trace = Trace(true).fromEnv("1", &writer);

    try std.testing.expect(trace.isEnabled());
    try std.testing.expect(trace.enabledFor(.calls));
    try std.testing.expect(!trace.enabledFor(.attrs));

    trace.called("newwin({d}, {d})", .{ 2, 3 });
    trace.called("delwin({d})", .{4});

    const text = writer.buffered();
    try std.testing.expectEqualStrings(
        "called {newwin(2, 3)\ncalled {delwin(4)\n",
        text,
    );
    try std.testing.expect(std.mem.indexOf(u8, text, "newwin") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "delwin") != null);
}

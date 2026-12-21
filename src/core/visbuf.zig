//! Visible-string formatting for trace output: the visbuf subset of
//! ncurses/trace/visbuf.c over caller-owned rotating buffers.
//!
//! Ported: `_nc_vischar` (escaping one byte), the wide-character buffer
//! formatter `_nc_viswbuf2n` (as a slice), and the `chtype` formatter built
//! from `_tracechtype2` plus `_traceattr2` in lib_traceatr.c. Buffer rotation
//! follows `_nc_trace_buf` in trace_buf.c, but the buffers are owned by the
//! caller instead of globals.
//!
//! Not ported, absent rather than stubbed: `_nc_visbuf2n` for char strings,
//! `_nc_viswibuf` for `wint_t` buffers, `_nc_viscbuf2` for cell arrays with
//! per-attribute grouping, and the alternate character set names.
//!
//! Output shapes:
//! - `visChtype`: `{"<escaped char>"}` plus ` | {<attrs>}` when attributes or
//!   a color pair are set, for example `{"A" | {A_BOLD|A_COLOR{3}}}`. The
//!   nested braces match `_tracechtype2` wrapping `_traceattr2`.
//! - `visWideBuffer`: `"<escaped UTF-8>"`, stopping at the first NUL, with a
//!   `\uXXXXXXXX` escape for wide characters that do not encode.

const std = @import("std");
const attr = @import("attr.zig");
const mb = @import("mb.zig");

pub const chtype = attr.chtype;
pub const wchar_t = mb.wchar_t;

/// Number of rotating buffers, matching `NUM_VISBUFS` in visbuf.c.
pub const num_buffers: usize = 4;

/// Formatting failures: a buffer could not grow.
pub const Error = std.mem.Allocator.Error;

/// A rotating set of buffers owned by the caller.
///
/// Formatting into one slot never touches another slot, so nested formatting
/// (for example attributes formatted while a cell is being formatted) keeps
/// the earlier result intact. A returned slice is valid until the same slot
/// is formatted into again.
pub const Buffers = struct {
    allocator: std.mem.Allocator,
    slots: [num_buffers]std.ArrayList(u8),
    cursor: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Buffers {
        return .{
            .allocator = allocator,
            .slots = @splat(std.ArrayList(u8).empty),
        };
    }

    pub fn deinit(self: *Buffers) void {
        for (&self.slots) |*slot| slot.deinit(self.allocator);
        self.* = undefined;
    }

    /// Next slot in the rotation, advancing the cursor.
    pub fn rotate(self: *Buffers) usize {
        const index = self.cursor;
        self.cursor = (self.cursor + 1) % num_buffers;
        return index;
    }

    fn begin(self: *Buffers, index: usize) std.Io.Writer.Allocating {
        std.debug.assert(index < num_buffers);
        var allocating = std.Io.Writer.Allocating.fromArrayList(self.allocator, &self.slots[index]);
        // fromArrayList preserves the previous length; each format starts over.
        allocating.clearRetainingCapacity();
        return allocating;
    }

    fn end(self: *Buffers, index: usize, allocating: *std.Io.Writer.Allocating) void {
        self.slots[index] = allocating.toArrayList();
    }

    /// Format a `chtype` cell: escaped character, then attributes and pair.
    pub fn visChtype(self: *Buffers, index: usize, ch: chtype) Error![]const u8 {
        var allocating = self.begin(index);
        defer self.end(index, &allocating);

        chtypeTo(&allocating.writer, ch) catch return error.OutOfMemory;
        return allocating.written();
    }

    /// Format a wide character buffer, NUL terminated like the C loop.
    pub fn visWideBuffer(self: *Buffers, index: usize, buf: []const wchar_t) Error![]const u8 {
        var allocating = self.begin(index);
        defer self.end(index, &allocating);

        wideTo(&allocating.writer, buf) catch return error.OutOfMemory;
        return allocating.written();
    }
};

/// `_nc_vischar`: escape one byte for trace output.
fn visChar(w: *std.Io.Writer, c: u8) std.Io.Writer.Error!void {
    if (c == '"' or c == '\\') {
        try w.writeByte('\\');
        try w.writeByte(c);
    } else if (std.ascii.isPrint(c)) {
        try w.writeByte(c);
    } else if (c == '\n') {
        try w.writeAll("\\n");
    } else if (c == '\r') {
        try w.writeAll("\\r");
    } else if (c == 0x08) {
        try w.writeAll("\\b");
    } else if (c == '\t') {
        try w.writeAll("\\t");
    } else if (c == 0x1b) {
        try w.writeAll("\\e");
    } else if (c == 0x7f) {
        try w.writeAll("\\^?");
    } else if (c < 0x20) {
        try w.writeAll("\\^");
        try w.writeByte('@' + c);
    } else {
        // Non-ASCII byte: C's \%03lo of the byte value.
        try w.print("\\{o:0>3}", .{c});
    }
}

fn chtypeTo(w: *std.Io.Writer, ch: chtype) std.Io.Writer.Error!void {
    try w.writeAll("{\"");
    try visChar(w, attr.CharOf(ch));
    try w.writeByte('"');

    const attrs = attr.AttrOf(ch);
    if (attrs != attr.A_NORMAL) {
        try w.writeAll(" | ");
        try attrTo(w, attrs);
    }
    try w.writeByte('}');
}

const AttrName = struct {
    mask: attr.attr_t,
    name: []const u8,
};

/// Attribute flag names in the declaration order of attr.zig.
const attr_names = [_]AttrName{
    .{ .mask = attr.A_STANDOUT, .name = "A_STANDOUT" },
    .{ .mask = attr.A_UNDERLINE, .name = "A_UNDERLINE" },
    .{ .mask = attr.A_REVERSE, .name = "A_REVERSE" },
    .{ .mask = attr.A_BLINK, .name = "A_BLINK" },
    .{ .mask = attr.A_DIM, .name = "A_DIM" },
    .{ .mask = attr.A_BOLD, .name = "A_BOLD" },
    .{ .mask = attr.A_ALTCHARSET, .name = "A_ALTCHARSET" },
    .{ .mask = attr.A_INVIS, .name = "A_INVIS" },
    .{ .mask = attr.A_PROTECT, .name = "A_PROTECT" },
    .{ .mask = attr.A_HORIZONTAL, .name = "A_HORIZONTAL" },
    .{ .mask = attr.A_LEFT, .name = "A_LEFT" },
    .{ .mask = attr.A_LOW, .name = "A_LOW" },
    .{ .mask = attr.A_RIGHT, .name = "A_RIGHT" },
    .{ .mask = attr.A_TOP, .name = "A_TOP" },
    .{ .mask = attr.A_VERTICAL, .name = "A_VERTICAL" },
    .{ .mask = attr.A_ITALIC, .name = "A_ITALIC" },
};

/// `_traceattr2` subset: `{A_FLAG|A_FLAG|A_COLOR{pair}}` or `{A_NORMAL}`.
fn attrTo(w: *std.Io.Writer, attrs: attr.attr_t) std.Io.Writer.Error!void {
    try w.writeByte('{');
    var first = true;

    for (attr_names) |entry| {
        if (attrs & entry.mask != 0) {
            if (!first) try w.writeByte('|');
            first = false;
            try w.writeAll(entry.name);
        }
    }

    const pair = attr.PairNumber(attrs);
    if (pair != 0) {
        if (!first) try w.writeByte('|');
        first = false;
        try w.print("A_COLOR{{{d}}}", .{pair});
    }

    if (first) try w.writeAll("A_NORMAL");
    try w.writeByte('}');
}

fn wideTo(w: *std.Io.Writer, buf: []const wchar_t) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (buf) |wc| {
        if (wc == 0) break;

        var bytes: [mb.max_bytes]u8 = undefined;
        const len = mb.wctomb(&bytes, wc) catch {
            try w.print("\\u{X:0>8}", .{@as(u32, @bitCast(wc))});
            continue;
        };
        for (bytes[0..len]) |byte| try visChar(w, byte);
    }
    try w.writeByte('"');
}

test "visbuf plain char cell" {
    var buffers = Buffers.init(std.testing.allocator);
    defer buffers.deinit();

    try std.testing.expectEqualStrings(
        "{\"A\"}",
        try buffers.visChtype(buffers.rotate(), 'A'),
    );
    try std.testing.expectEqualStrings(
        "{\" \"}",
        try buffers.visChtype(buffers.rotate(), ' '),
    );
    try std.testing.expectEqualStrings(
        "{\"\\\"\"}",
        try buffers.visChtype(buffers.rotate(), '"'),
    );
}

test "visbuf control char cell" {
    var buffers = Buffers.init(std.testing.allocator);
    defer buffers.deinit();

    try std.testing.expectEqualStrings(
        "{\"\\n\"}",
        try buffers.visChtype(buffers.rotate(), '\n'),
    );
    try std.testing.expectEqualStrings(
        "{\"\\t\"}",
        try buffers.visChtype(buffers.rotate(), '\t'),
    );
    try std.testing.expectEqualStrings(
        "{\"\\^?\"}",
        try buffers.visChtype(buffers.rotate(), 0x7f),
    );
    try std.testing.expectEqualStrings(
        "{\"\\^A\"}",
        try buffers.visChtype(buffers.rotate(), 0x01),
    );
    // Byte 0xC3 is not printable ASCII, so it renders as octal.
    try std.testing.expectEqualStrings(
        "{\"\\303\"}",
        try buffers.visChtype(buffers.rotate(), 0xC3),
    );
}

test "visbuf attributed cell with pair number" {
    var buffers = Buffers.init(std.testing.allocator);
    defer buffers.deinit();

    const bold_underline = attr.Pack('A', attr.A_UNDERLINE | attr.A_BOLD, 3);
    try std.testing.expectEqualStrings(
        "{\"A\" | {A_UNDERLINE|A_BOLD|A_COLOR{3}}}",
        try buffers.visChtype(buffers.rotate(), bold_underline),
    );

    const color_only = attr.Pack('B', 0, 42);
    try std.testing.expectEqualStrings(
        "{\"B\" | {A_COLOR{42}}}",
        try buffers.visChtype(buffers.rotate(), color_only),
    );

    const reverse = attr.Pack('C', attr.A_REVERSE, 0);
    try std.testing.expectEqualStrings(
        "{\"C\" | {A_REVERSE}}",
        try buffers.visChtype(buffers.rotate(), reverse),
    );
}

test "visbuf wide char buffer" {
    var buffers = Buffers.init(std.testing.allocator);
    defer buffers.deinit();

    const ascii = [_]wchar_t{ 'A', 'B', 0 };
    try std.testing.expectEqualStrings(
        "\"AB\"",
        try buffers.visWideBuffer(buffers.rotate(), &ascii),
    );

    // UTF-8 bytes are escaped one by one, like the C wctomb loop.
    const accented = [_]wchar_t{ 'A', 0xE9 };
    try std.testing.expectEqualStrings(
        "\"A\\303\\251\"",
        try buffers.visWideBuffer(buffers.rotate(), &accented),
    );

    const han = [_]wchar_t{0x6F22};
    try std.testing.expectEqualStrings(
        "\"\\346\\274\\242\"",
        try buffers.visWideBuffer(buffers.rotate(), &han),
    );

    // A wide character that does not encode prints as \uXXXXXXXX.
    const unpaired = [_]wchar_t{0xD800};
    try std.testing.expectEqualStrings(
        "\"\\u0000D800\"",
        try buffers.visWideBuffer(buffers.rotate(), &unpaired),
    );

    // A NUL stops the loop even with more elements in the slice.
    const terminated = [_]wchar_t{ 'A', 0, 'B' };
    try std.testing.expectEqualStrings(
        "\"A\"",
        try buffers.visWideBuffer(buffers.rotate(), &terminated),
    );
}

test "visbuf rotation preserves earlier buffers" {
    var buffers = Buffers.init(std.testing.allocator);
    defer buffers.deinit();

    const first = try buffers.visChtype(buffers.rotate(), 'A');
    const second = try buffers.visWideBuffer(buffers.rotate(), &[_]wchar_t{'B'});
    try std.testing.expectEqualStrings("{\"A\"}", first);
    try std.testing.expectEqualStrings("\"B\"", second);

    // Nested formatting uses another slot, leaving both results intact.
    const nested = try buffers.visChtype(2, attr.Pack('C', attr.A_BOLD, 1));
    try std.testing.expectEqualStrings("{\"C\" | {A_BOLD|A_COLOR{1}}}", nested);
    try std.testing.expectEqualStrings("{\"A\"}", first);
    try std.testing.expectEqualStrings("\"B\"", second);
}

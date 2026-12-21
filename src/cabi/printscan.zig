//! C ABI shims for the printw and scanw families.
//!
//! Every export carries the full C signature from include/curses.h. Printing
//! formats through the printf subset below into an allocated buffer, then
//! delegates to the merged addstr path (src/base/addch.zig `waddnstr`) over
//! the current SCREEN's stdscr or the caller's WINDOW (src/core/lifecycle.zig,
//! src/core/window.zig). Scanning reads one line through `wgetnstr`,
//! the merged getch line editor exported by cabi/input.zig, declared here as
//! an extern C symbol so both shims share one input context, then parses it
//! with the sscanf subset below.
//!
//! printf subset: literal text, `%%`, and `%s`, `%d`, `%i`, `%u`, `%x`, `%X`,
//! `%c` with the `-`, `+`, space, `#` and `0` flags, a field width, an optional
//! precision and the `l`/`h` length modifiers (integer values are read as
//! `long`/`int`). Width and precision clamp at 4096. An incomplete or
//! unsupported directive emits the rest of the format literally and stops
//! reading arguments, so a later directive can never consume the wrong one.
//!
//! sscanf subset: whitespace runs, literal characters, `%%` and the `s`, `d`,
//! `i`, `u`, `x`, `c` conversions with an optional `*` suppression and a field
//! width. `l` stores through `long *`, no modifier through `int *`. The `h`
//! modifier, `%n`, floating point and every other conversion stop scanning and
//! return the assignments made so far. Integer overflow saturates instead of
//! wrapping.

const std = @import("std");
const cabi = @import("../cabi.zig");
const addch = @import("../base/addch.zig");
const ops = @import("../base/ops.zig");
const lifecycle = @import("../core/lifecycle.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");

const WINDOW = cabi.WINDOW;
const Window = window.Window;
const ERR = cabi.ERR;

const allocator = std.heap.c_allocator;

/// Largest field width or precision honored; larger values are clamped.
const max_field = 4096;

/// C wgetnstr from cabi/input.zig, reached through its exported symbol so the
/// scan family reads from the same input context as getch.
extern fn wgetnstr(win: ?*WINDOW, str: ?[*]u8, n: c_int) callconv(.c) c_int;

/// Line buffer for one scanw call, like C's `char buf[BUFSIZ]`.
const scan_buffer_size = 1024;

fn windowFrom(handle: ?*WINDOW) ?*Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn windowHandle(win: *Window) *WINDOW {
    return @ptrCast(win);
}

fn stdscrWindow() ?*Window {
    const sp = lifecycle.currentScreen() orelse return null;
    return sp.stdscr;
}

fn span(str: ?[*:0]const u8) ?[]const u8 {
    const text = str orelse return null;
    return std.mem.span(text);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn digitValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn appendRepeat(out: *std.ArrayList(u8), byte: u8, count: usize) !void {
    var chunk: [64]u8 = @splat(byte);
    var remaining = count;
    while (remaining > 0) {
        const size = @min(remaining, chunk.len);
        try out.appendSlice(allocator, chunk[0..size]);
        remaining -= size;
    }
}

// ---------------------------------------------------------------------------
// printf subset
// ---------------------------------------------------------------------------

const PrintSpec = struct {
    minus: bool = false,
    plus: bool = false,
    space: bool = false,
    hash: bool = false,
    zero: bool = false,
    width: usize = 0,
    precision: ?usize = null,
    long: bool = false,
    conversion: u8 = 0,
    /// Bytes consumed from the '%' through the conversion character.
    consumed: usize = 0,
};

/// Parse one directive starting at `input[0] == '%'`, or null when it is
/// incomplete or outside the subset.
fn parsePrintSpec(input: []const u8) ?PrintSpec {
    var spec: PrintSpec = .{};
    var i: usize = 1;
    while (i < input.len) : (i += 1) {
        switch (input[i]) {
            '-' => spec.minus = true,
            '+' => spec.plus = true,
            ' ' => spec.space = true,
            '#' => spec.hash = true,
            '0' => {
                if (spec.width == 0 and spec.precision == null) spec.zero = true;
            },
            '1'...'9' => {
                var value: usize = 0;
                while (i < input.len and isDigit(input[i])) : (i += 1) {
                    value = @min(value * 10 + (input[i] - '0'), max_field);
                }
                spec.width = value;
                i -= 1;
            },
            '.' => {
                i += 1;
                var value: usize = 0;
                while (i < input.len and isDigit(input[i])) : (i += 1) {
                    value = @min(value * 10 + (input[i] - '0'), max_field);
                }
                spec.precision = value;
                i -= 1;
            },
            'l' => spec.long = true,
            'h' => spec.long = false,
            's', 'd', 'i', 'u', 'x', 'X', 'c', '%' => {
                spec.conversion = input[i];
                spec.consumed = i + 1;
                return spec;
            },
            else => return null,
        }
    }
    return null;
}

fn appendNumber(
    out: *std.ArrayList(u8),
    spec: PrintSpec,
    magnitude: u64,
    negative: bool,
    base: u8,
    upper: bool,
) !void {
    var digits: [64]u8 = undefined;
    var len: usize = 0;
    var value = magnitude;
    while (value != 0) {
        const digit: u8 = @intCast(value % base);
        const letter: u8 = if (upper) 'A' else 'a';
        digits[len] = if (digit < 10) '0' + digit else letter + digit - 10;
        len += 1;
        value /= base;
    }
    if (len == 0) {
        digits[0] = '0';
        len = 1;
    }
    if (spec.precision) |precision| {
        if (precision == 0 and magnitude == 0) len = 0;
    }
    const precision_zeros: usize = if (spec.precision) |precision|
        (if (precision > len) precision - len else 0)
    else
        0;

    var prefix: []const u8 = "";
    if (spec.hash) {
        switch (base) {
            8 => if (len == 0 or digits[len - 1] != '0') {
                prefix = "0";
            },
            16 => if (magnitude != 0) {
                prefix = if (upper) "0X" else "0x";
            },
            else => {},
        }
    }
    const sign: []const u8 = if (negative)
        "-"
    else if (spec.plus)
        "+"
    else if (spec.space)
        " "
    else
        "";

    const body = sign.len + prefix.len + precision_zeros + len;
    const pad: usize = if (spec.width > body) spec.width - body else 0;
    const zero_pad = spec.zero and !spec.minus and spec.precision == null;

    if (!zero_pad and !spec.minus) try appendRepeat(out, ' ', pad);
    try out.appendSlice(allocator, sign);
    try out.appendSlice(allocator, prefix);
    if (zero_pad) try appendRepeat(out, '0', pad);
    try appendRepeat(out, '0', precision_zeros);
    var k = len;
    while (k > 0) {
        k -= 1;
        try out.append(allocator, digits[k]);
    }
    if (spec.minus) try appendRepeat(out, ' ', pad);
}

fn appendString(out: *std.ArrayList(u8), spec: PrintSpec, text: []const u8) !void {
    var value = text;
    if (spec.precision) |precision| value = value[0..@min(precision, value.len)];
    const pad: usize = if (spec.width > value.len) spec.width - value.len else 0;
    // The zero flag applies to numbers only; C pads strings with spaces.
    if (!spec.minus) try appendRepeat(out, ' ', pad);
    try out.appendSlice(allocator, value);
    if (spec.minus) try appendRepeat(out, ' ', pad);
}

fn appendChar(out: *std.ArrayList(u8), spec: PrintSpec, byte: u8) !void {
    const pad: usize = if (spec.width > 1) spec.width - 1 else 0;
    if (!spec.minus) try appendRepeat(out, ' ', pad);
    try out.append(allocator, byte);
    if (spec.minus) try appendRepeat(out, ' ', pad);
}

/// Format `format` with the arguments in `ap` into `out`.
fn formatInto(
    out: *std.ArrayList(u8),
    format: []const u8,
    ap: *std.builtin.VaList,
) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < format.len) {
        if (format[i] != '%') {
            try out.append(allocator, format[i]);
            i += 1;
            continue;
        }
        const spec = parsePrintSpec(format[i..]) orelse {
            // Incomplete or unsupported: emit the rest literally, read nothing.
            try out.appendSlice(allocator, format[i..]);
            return;
        };
        i += spec.consumed;
        switch (spec.conversion) {
            '%' => try out.append(allocator, '%'),
            's' => {
                const arg = @cVaArg(ap, ?[*:0]const u8);
                try appendString(out, spec, if (arg) |text| std.mem.span(text) else "(null)");
            },
            'c' => {
                const value = @cVaArg(ap, c_int);
                try appendChar(out, spec, @truncate(@as(u32, @bitCast(value))));
            },
            'd', 'i' => {
                const value: i64 = if (spec.long)
                    @cVaArg(ap, c_long)
                else
                    @cVaArg(ap, c_int);
                const magnitude: u64 = if (value < 0)
                    0 -% @as(u64, @bitCast(value))
                else
                    @intCast(value);
                try appendNumber(out, spec, magnitude, value < 0, 10, false);
            },
            'u', 'x', 'X' => {
                const value: u64 = if (spec.long)
                    @cVaArg(ap, c_ulong)
                else
                    @cVaArg(ap, c_uint);
                try appendNumber(out, spec, value, false, if (spec.conversion == 'u') 10 else 16, spec.conversion == 'X');
            },
            else => unreachable,
        }
    }
}

/// Format into the window at the cursor through the merged addstr path.
fn printToWindow(win: *Window, format: []const u8, ap: *std.builtin.VaList) c_int {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    formatInto(&out, format, ap) catch return ERR;
    addch.waddnstr(win, out.items, -1) catch return ERR;
    return cabi.OK;
}

// ---------------------------------------------------------------------------
// sscanf subset
// ---------------------------------------------------------------------------

fn skipSpace(input: []const u8, at: *usize) void {
    while (at.* < input.len and isSpace(input[at.*])) at.* += 1;
}

/// Parse `input` with `format`, storing through the pointers in `ap`.
fn sscanfInto(input: []const u8, format: []const u8, ap: *std.builtin.VaList) c_int {
    var assigned: c_int = 0;
    var at: usize = 0;
    var i: usize = 0;
    while (i < format.len) {
        const f = format[i];
        if (isSpace(f)) {
            skipSpace(input, &at);
            i += 1;
            continue;
        }
        if (f != '%') {
            if (at >= input.len or input[at] != f) return assigned;
            at += 1;
            i += 1;
            continue;
        }

        i += 1;
        if (i >= format.len) return assigned;
        var suppress = false;
        if (format[i] == '*') {
            suppress = true;
            i += 1;
        }
        var width: usize = 0;
        var has_width = false;
        while (i < format.len and isDigit(format[i])) : (i += 1) {
            has_width = true;
            width = @min(width * 10 + (format[i] - '0'), max_field);
        }
        var long = false;
        while (i < format.len and (format[i] == 'l' or format[i] == 'h')) : (i += 1) {
            // The h modifier would store through a short pointer, outside the
            // subset: stop before writing the wrong width.
            if (format[i] == 'h') return assigned;
            long = true;
        }
        if (i >= format.len) return assigned;
        const conversion = format[i];
        i += 1;

        switch (conversion) {
            '%' => {
                if (at >= input.len or input[at] != '%') return assigned;
                at += 1;
            },
            's' => {
                skipSpace(input, &at);
                if (at >= input.len) return assigned;
                const start = at;
                const limit = if (has_width) width else input.len - start;
                while (at < input.len and at - start < limit and !isSpace(input[at])) at += 1;
                if (!suppress) {
                    const target = @cVaArg(ap, [*]u8);
                    const text = input[start..at];
                    @memcpy(target[0..text.len], text);
                    target[text.len] = 0;
                    assigned += 1;
                }
            },
            'c' => {
                const count = if (has_width) width else 1;
                if (at + count > input.len) return assigned;
                if (!suppress) {
                    const target = @cVaArg(ap, [*]u8);
                    @memcpy(target[0..count], input[at..][0..count]);
                    assigned += 1;
                }
                at += count;
            },
            'd', 'i', 'u', 'x', 'X' => {
                skipSpace(input, &at);
                const start = at;
                var negative = false;
                if (at < input.len and (input[at] == '-' or input[at] == '+')) {
                    negative = input[at] == '-';
                    at += 1;
                }
                var base: u8 = switch (conversion) {
                    'd', 'u' => 10,
                    'x', 'X' => 16,
                    'i' => 10,
                    else => unreachable,
                };
                if (conversion == 'i') {
                    const hex_follows = at + 2 < input.len and input[at] == '0' and
                        (input[at + 1] == 'x' or input[at + 1] == 'X') and
                        digitValue(input[at + 2]) != null;
                    if (hex_follows) {
                        base = 16;
                        at += 2;
                    } else if (at < input.len and input[at] == '0') {
                        base = 8;
                    }
                }

                const limit = if (has_width) start + width else input.len;
                var value: u64 = 0;
                var digits: usize = 0;
                while (at < input.len and at < limit) : (at += 1) {
                    const digit = digitValue(input[at]) orelse break;
                    if (digit >= base) break;
                    value = value *% base +% digit;
                    digits += 1;
                }
                if (digits == 0) {
                    at = start;
                    return assigned;
                }

                if (!suppress) {
                    // Saturate instead of wrapping; C leaves overflow undefined.
                    if (negative) {
                        const signed: i64 = if (value > @as(u64, std.math.maxInt(i64)) + 1)
                            std.math.minInt(i64)
                        else
                            -@as(i64, @intCast(value));
                        if (long) {
                            const target = @cVaArg(ap, *c_long);
                            target.* = @intCast(signed);
                        } else {
                            const target = @cVaArg(ap, *c_int);
                            target.* = @intCast(std.math.clamp(signed, std.math.minInt(c_int), std.math.maxInt(c_int)));
                        }
                    } else {
                        const signed: i64 = if (value > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(value);
                        if (conversion == 'd' or conversion == 'i') {
                            if (long) {
                                const target = @cVaArg(ap, *c_long);
                                target.* = @intCast(signed);
                            } else {
                                const target = @cVaArg(ap, *c_int);
                                target.* = @intCast(std.math.clamp(signed, std.math.minInt(c_int), std.math.maxInt(c_int)));
                            }
                        } else {
                            if (long) {
                                const target = @cVaArg(ap, *c_ulong);
                                target.* = @intCast(value);
                            } else {
                                const target = @cVaArg(ap, *c_uint);
                                target.* = @truncate(value);
                            }
                        }
                    }
                    assigned += 1;
                }
            },
            else => return assigned,
        }
    }
    return assigned;
}

/// Read one line through the merged getch editor and parse it.
fn scanFromWindow(win: *Window, format: []const u8, ap: *std.builtin.VaList) c_int {
    var line_buffer: [scan_buffer_size]u8 = undefined;
    if (wgetnstr(windowHandle(win), &line_buffer, scan_buffer_size - 1) == ERR) return ERR;
    return sscanfInto(std.mem.sliceTo(&line_buffer, 0), format, ap);
}

// ---------------------------------------------------------------------------
// Print exports
// ---------------------------------------------------------------------------

export fn wprintw(win_handle: ?*WINDOW, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = windowFrom(win_handle) orelse return ERR;
    const fmt = span(format) orelse return ERR;
    return printToWindow(win, fmt, &ap);
}

export fn printw(format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = stdscrWindow() orelse return ERR;
    const fmt = span(format) orelse return ERR;
    return printToWindow(win, fmt, &ap);
}

export fn mvwprintw(
    win_handle: ?*WINDOW,
    y: c_int,
    x: c_int,
    format: ?[*:0]const u8,
    ...
) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = windowFrom(win_handle) orelse return ERR;
    const fmt = span(format) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return printToWindow(win, fmt, &ap);
}

export fn mvprintw(y: c_int, x: c_int, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = stdscrWindow() orelse return ERR;
    const fmt = span(format) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return printToWindow(win, fmt, &ap);
}

export fn vw_printw(
    win_handle: ?*WINDOW,
    format: ?[*:0]const u8,
    ap_in: std.builtin.VaList,
) callconv(.c) c_int {
    var ap = ap_in;
    const win = windowFrom(win_handle) orelse return ERR;
    const fmt = span(format) orelse return ERR;
    return printToWindow(win, fmt, &ap);
}

export fn vwprintw(
    win_handle: ?*WINDOW,
    format: ?[*:0]const u8,
    ap_in: std.builtin.VaList,
) callconv(.c) c_int {
    return vw_printw(win_handle, format, ap_in);
}

// ---------------------------------------------------------------------------
// Scan exports
// ---------------------------------------------------------------------------

export fn wscanw(win_handle: ?*WINDOW, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = windowFrom(win_handle) orelse return ERR;
    const fmt = span(format) orelse return ERR;
    return scanFromWindow(win, fmt, &ap);
}

export fn scanw(format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = stdscrWindow() orelse return ERR;
    const fmt = span(format) orelse return ERR;
    return scanFromWindow(win, fmt, &ap);
}

export fn mvwscanw(
    win_handle: ?*WINDOW,
    y: c_int,
    x: c_int,
    format: ?[*:0]const u8,
    ...
) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = windowFrom(win_handle) orelse return ERR;
    const fmt = span(format) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return scanFromWindow(win, fmt, &ap);
}

export fn mvscanw(y: c_int, x: c_int, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = stdscrWindow() orelse return ERR;
    const fmt = span(format) orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return scanFromWindow(win, fmt, &ap);
}

export fn vw_scanw(
    win_handle: ?*WINDOW,
    format: ?[*:0]const u8,
    ap_in: std.builtin.VaList,
) callconv(.c) c_int {
    var ap = ap_in;
    const win = windowFrom(win_handle) orelse return ERR;
    const fmt = span(format) orelse return ERR;
    return scanFromWindow(win, fmt, &ap);
}

export fn vwscanw(
    win_handle: ?*WINDOW,
    format: ?[*:0]const u8,
    ap_in: std.builtin.VaList,
) callconv(.c) c_int {
    return vw_scanw(win_handle, format, ap_in);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A variadic entry so tests can hand a real va_list to formatInto.
fn testFormat(out: *std.ArrayList(u8), format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    formatInto(out, std.mem.span(format), &ap) catch return -1;
    return 0;
}

/// A variadic entry so tests can hand a real va_list to sscanfInto.
fn testSscanf(input: [*:0]const u8, format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return sscanfInto(std.mem.span(input), std.mem.span(format), &ap);
}

fn expectFormat(expected: []const u8, format: [:0]const u8, args: anytype) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const result = @call(.auto, testFormat, .{ &out, format.ptr } ++ args);
    try testing.expectEqual(@as(c_int, 0), result);
    try testing.expectEqualStrings(expected, out.items);
}

test "printf subset formats integers and strings" {
    try expectFormat("42", "%d", .{@as(c_int, 42)});
    try expectFormat("-42", "%d", .{@as(c_int, -42)});
    try expectFormat("  42", "%4d", .{@as(c_int, 42)});
    try expectFormat("0042", "%04d", .{@as(c_int, 42)});
    try expectFormat("42  ", "%-4d", .{@as(c_int, 42)});
    try expectFormat("+42", "%+d", .{@as(c_int, 42)});
    try expectFormat(" 42", "% d", .{@as(c_int, 42)});
    try expectFormat("2a", "%x", .{@as(c_uint, 42)});
    try expectFormat("2A", "%X", .{@as(c_uint, 42)});
    try expectFormat("0x2a", "%#x", .{@as(c_uint, 42)});
    try expectFormat("42", "%u", .{@as(c_uint, 42)});
    try expectFormat("007", "%.3d", .{@as(c_int, 7)});
    try expectFormat("hello", "%s", .{@as([*:0]const u8, "hello")});
    try expectFormat("   hi", "%5s", .{@as([*:0]const u8, "hi")});
    try expectFormat("hi   ", "%-5s", .{@as([*:0]const u8, "hi")});
    try expectFormat("he", "%.2s", .{@as([*:0]const u8, "hello")});
    try expectFormat("Z", "%c", .{@as(c_int, 'Z')});
    try expectFormat("  Z", "%3c", .{@as(c_int, 'Z')});
    try expectFormat("100%", "100%%", .{});
    try expectFormat("v=7 s=x", "v=%d s=%s", .{ @as(c_int, 7), @as([*:0]const u8, "x") });
    // The l modifier reads a long argument.
    try expectFormat("1234567890123", "%ld", .{@as(c_long, 1234567890123)});
}

test "unsupported printf directives stop argument reads" {
    // %f is outside the subset: the rest is literal and no argument is read.
    try expectFormat("1.%f", "1.%f", .{});
    // A trailing '%' is literal.
    try expectFormat("abc%", "abc%", .{});
}

test "sscanf subset converts and counts assignments" {
    var number: c_int = 0;
    var word: [16]u8 = undefined;
    try testing.expectEqual(
        @as(c_int, 2),
        testSscanf("  42 word", "%d %s", &number, @as([*]u8, &word)),
    );
    try testing.expectEqual(@as(c_int, 42), number);
    try testing.expectEqualStrings("word", std.mem.sliceTo(&word, 0));

    var hex: c_int = 0;
    try testing.expectEqual(@as(c_int, 1), testSscanf("0x2a", "%i", &hex));
    try testing.expectEqual(@as(c_int, 42), hex);
    try testing.expectEqual(@as(c_int, 1), testSscanf("052", "%i", &hex));
    try testing.expectEqual(@as(c_int, 42), hex);
    try testing.expectEqual(@as(c_int, 1), testSscanf("2a", "%x", &hex));
    try testing.expectEqual(@as(c_int, 42), hex);

    var negative: c_int = 0;
    try testing.expectEqual(@as(c_int, 1), testSscanf("-17", "%d", &negative));
    try testing.expectEqual(@as(c_int, -17), negative);

    var chars: [4]u8 = @splat(0);
    try testing.expectEqual(@as(c_int, 1), testSscanf("abcd", "%3c", @as([*]u8, &chars)));
    try testing.expectEqualStrings("abc", chars[0..3]);

    // A leading literal must match exactly.
    try testing.expectEqual(@as(c_int, 0), testSscanf("x", "y%d", &number));

    // Suppression consumes without assigning.
    try testing.expectEqual(@as(c_int, 1), testSscanf("a 5", "%*c %d", &number));
    try testing.expectEqual(@as(c_int, 5), number);

    // Exhausted input stops the count.
    try testing.expectEqual(@as(c_int, 1), testSscanf("7", "%d %d", &number, &number));
}

test "unsupported sscanf conversions stop scanning" {
    var number: c_int = 0;
    try testing.expectEqual(@as(c_int, 1), testSscanf("12 3.5", "%d %f", &number));
    try testing.expectEqual(@as(c_int, 12), number);
    // The h modifier would write a short: refused before any store.
    var second: c_int = 0;
    try testing.expectEqual(@as(c_int, 1), testSscanf("5 6", "%d %hd", &number, &second));
    try testing.expectEqual(@as(c_int, 5), number);
    try testing.expectEqual(@as(c_int, 0), second);
}

test "printw writes through the merged addstr path" {
    const sp = try screen.newterm(testing.allocator, 4, 20);
    defer screen.delscreen(sp);
    lifecycle.setCurrentScreen(sp);
    defer lifecycle.setCurrentScreen(null);

    try testing.expectEqual(
        @as(c_int, cabi.OK),
        printw("n=%d s=%s", @as(c_int, 42), @as([*:0]const u8, "ok")),
    );
    const expected = "n=42 s=ok";
    for (expected, 0..) |ch, x| {
        const cell = try sp.stdscr.?.getCell(0, x);
        try testing.expectEqual(@as(c_int, ch), cell.chars[0]);
    }
}

test "mvwprintw moves first and prints at the position" {
    const sp = try screen.newterm(testing.allocator, 4, 20);
    defer screen.delscreen(sp);
    lifecycle.setCurrentScreen(sp);
    defer lifecycle.setCurrentScreen(null);

    try testing.expectEqual(
        @as(c_int, cabi.OK),
        mvwprintw(@ptrCast(sp.stdscr.?), 2, 3, "%03d", @as(c_int, 7)),
    );
    const cell = try sp.stdscr.?.getCell(2, 3);
    try testing.expectEqual(@as(c_int, '0'), cell.chars[0]);
    const third = try sp.stdscr.?.getCell(2, 5);
    try testing.expectEqual(@as(c_int, '7'), third.chars[0]);
}

test "printw without a screen is ERR" {
    lifecycle.setCurrentScreen(null);
    try testing.expectEqual(@as(c_int, ERR), printw("x"));
}

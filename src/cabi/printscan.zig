//! C ABI shims for the printw and scanw families.
//!
//! Every export carries the full C signature from include/curses.h. Printing
//! formats the whole directive through the C library's `vsnprintf` into an
//! allocated buffer, then delegates to the merged addstr path
//! (src/base/addch.zig `waddnstr`) over the current SCREEN's stdscr or the
//! caller's WINDOW (src/core/lifecycle.zig, src/core/window.zig). This is the
//! same strategy ncurses uses, so every C conversion, flag, star width or
//! precision, and length modifier behaves exactly as in C printf: a `*` width
//! or precision consumes an `int` argument before the value, a negative star
//! width left-justifies, and a negative star precision is treated as omitted.
//! Scanning reads one line through `wgetnstr`, the merged getch line editor
//! exported by cabi/input.zig, declared here as an extern C symbol so both
//! shims share one input context, then parses it with the sscanf subset below.
//!
//! sscanf subset: whitespace runs, literal characters, `%%` and the `s`, `d`,
//! `i`, `u`, `x`, `c` conversions with an optional `*` suppression and a field
//! width. `l` stores through `long *`, no modifier through `int *`. The `h`
//! modifier, `%n`, floating point and every other conversion stop scanning and
//! return the assignments made so far. Integer overflow saturates instead of
//! wrapping.

const std = @import("std");
const builtin = @import("builtin");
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

// ---------------------------------------------------------------------------
// printf
// ---------------------------------------------------------------------------

const VaList = std.builtin.VaList;

/// C's va_list parameter type. On x86_64 SysV va_list is an array of one
/// struct, so a C function parameter receives a pointer to it; everywhere else
/// Zig's VaList already matches the C parameter type and is passed by value.
const va_list_arg_is_pointer = builtin.cpu.arch == .x86_64 and
    builtin.os.tag != .windows and builtin.os.tag != .uefi;
const VaListArg = if (va_list_arg_is_pointer) *VaList else VaList;

extern "c" fn vsnprintf(str: [*]u8, size: usize, format: [*:0]const u8, ap: VaListArg) c_int;

/// Format `format` with the arguments in `ap` into `out` through the C
/// library's vsnprintf, so the full C printf language (star width and
/// precision, flags, length modifiers, floating point, %p) is available.
fn formatInto(
    out: *std.ArrayList(u8),
    format: [*:0]const u8,
    ap: *VaList,
) error{OutOfMemory}!void {
    // vsnprintf consumes the va_list it receives, so each call works on its
    // own copy of the pristine list (the va_copy the C standard requires).
    const pristine = ap.*;
    var stack: [256]u8 = undefined;
    var probe = pristine;
    const needed = vsnprintf(&stack, stack.len, format, if (va_list_arg_is_pointer) &probe else probe);
    if (needed < 0) return; // C printf reports an encoding error the same way
    const len: usize = @intCast(needed);
    if (len < stack.len) {
        try out.appendSlice(allocator, stack[0..len]);
        return;
    }
    const buffer = try allocator.alloc(u8, len + 1);
    defer allocator.free(buffer);
    var real = pristine;
    _ = vsnprintf(buffer.ptr, buffer.len, format, if (va_list_arg_is_pointer) &real else real);
    try out.appendSlice(allocator, buffer[0..len]);
}

/// Format into the window at the cursor through the merged addstr path.
fn printToWindow(win: *Window, format: [*:0]const u8, ap: *std.builtin.VaList) c_int {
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
    const fmt = format orelse return ERR;
    return printToWindow(win, fmt, &ap);
}

export fn printw(format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = stdscrWindow() orelse return ERR;
    const fmt = format orelse return ERR;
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
    const fmt = format orelse return ERR;
    ops.wmove(win, y, x) catch return ERR;
    return printToWindow(win, fmt, &ap);
}

export fn mvprintw(y: c_int, x: c_int, format: ?[*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const win = stdscrWindow() orelse return ERR;
    const fmt = format orelse return ERR;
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
    const fmt = format orelse return ERR;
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
    formatInto(out, format, &ap) catch return -1;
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

test "printf formats integers and strings" {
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
}

// Expected strings below were produced by running the same format and
// arguments through C snprintf ("[n] |...|" lines) on this platform.
test "printf star width and precision match C snprintf" {
    // %*s / %-*s / negative star width left-justifies.
    try expectFormat("   hi", "%*s", .{ @as(c_int, 5), @as([*:0]const u8, "hi") });
    try expectFormat("hi   ", "%-*s", .{ @as(c_int, 5), @as([*:0]const u8, "hi") });
    try expectFormat("hi   ", "%*s", .{ @as(c_int, -5), @as([*:0]const u8, "hi") });
    // %.*s / negative star precision is treated as omitted.
    try expectFormat("he", "%.*s", .{ @as(c_int, 2), @as([*:0]const u8, "hello") });
    try expectFormat("hello", "%.*s", .{ @as(c_int, -1), @as([*:0]const u8, "hello") });
    // Star width and precision together, with and without the minus flag.
    try expectFormat("     hel", "%*.*s", .{ @as(c_int, 8), @as(c_int, 3), @as([*:0]const u8, "hello") });
    try expectFormat("hel     ", "%-*.*s", .{ @as(c_int, 8), @as(c_int, 3), @as([*:0]const u8, "hello") });
    try expectFormat("hel     ", "%*.*s", .{ @as(c_int, -8), @as(c_int, 3), @as([*:0]const u8, "hello") });
    // Zero padding from star width; a negative width drops the zero flag.
    try expectFormat("00042", "%0*d", .{ @as(c_int, 5), @as(c_int, 42) });
    try expectFormat("42   ", "%0*d", .{ @as(c_int, -5), @as(c_int, 42) });
    try expectFormat("    42", "%*d", .{ @as(c_int, 6), @as(c_int, 42) });
    try expectFormat("   042", "%*.*d", .{ @as(c_int, 6), @as(c_int, 3), @as(c_int, 42) });
    try expectFormat("      ", "%*.*d", .{ @as(c_int, 6), @as(c_int, 0), @as(c_int, 0) });
    try expectFormat("    2a", "%*x", .{ @as(c_int, 6), @as(c_uint, 42) });
    try expectFormat("  Z", "%*c", .{ @as(c_int, 3), @as(c_int, 'Z') });
    try expectFormat("Z  ", "%-*c", .{ @as(c_int, 3), @as(c_int, 'Z') });
    // Mixed directives consume their star arguments in order.
    try expectFormat("  ab|0007|wx    |", "%*s|%0*d|%-*.*s|", .{
        @as(c_int, 4),              @as([*:0]const u8, "ab"),
        @as(c_int, 4),              @as(c_int, 7),
        @as(c_int, 6),              @as(c_int, 2),
        @as([*:0]const u8, "wxyz"),
    });
}

test "printf length modifiers select the argument width" {
    try expectFormat("44", "%hhd", .{@as(c_int, 300)});
    try expectFormat("4464", "%hd", .{@as(c_int, 70000)});
    try expectFormat("1234567890123", "%ld", .{@as(c_long, 1234567890123)});
    try expectFormat("-1234567890123", "%lld", .{@as(c_longlong, -1234567890123)});
    try expectFormat("42", "%zu", .{@as(usize, 42)});
    try expectFormat("-42", "%zd", .{@as(isize, -42)});
    try expectFormat("-7", "%td", .{@as(isize, -7)});
    try expectFormat("9000000000", "%jd", .{@as(i64, 9000000000)});
}

test "printf floating point and octal conversions" {
    try expectFormat(" 1.500", "%6.03f", .{@as(f64, 1.5)});
    try expectFormat("0.0001", "%g", .{@as(f64, 0.0001)});
    try expectFormat("3.14", "%.2f", .{@as(f64, 3.14159)});
    try expectFormat("1.234500e+03", "%e", .{@as(f64, 1234.5)});
    try expectFormat("52", "%o", .{@as(c_uint, 42)});
    try expectFormat("052", "%#o", .{@as(c_uint, 42)});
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
    try testing.expectEqual(@as(c_int, 1), testSscanf("11 22", "%*d %d", &number));
    try testing.expectEqual(@as(c_int, 22), number);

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

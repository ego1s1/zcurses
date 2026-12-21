//! Capability output with padding interpretation (`tputs`) and the termcap
//! cursor-addressing helper (`tgoto`).
//!
//! Ports `tputs` from ncurses 6.4 `ncurses/tinfo/lib_tputs.c` and
//! `is_termcap`/`tgoto_internal`/`tgoto` from `ncurses/tinfo/lib_tgoto.c`.
//! Output goes to a caller-supplied `std.Io.Writer`; padding is written as pad
//! characters through the same writer, or reported to a delay sink when the
//! caller has no pad character (ncurses naps in that case).
//!
//! tgoto lives here rather than in tparm.zig because it is an output helper:
//! its termcap branch emits formatted coordinates directly and its terminfo
//! branch delegates to tparm.

const std = @import("std");
const tparm = @import("tparm.zig");

pub const Error = std.Io.Writer.Error;
pub const TgotoError = tparm.FormatError || std.Io.Writer.Error;

/// Receives a delay in milliseconds that was not emitted as padding.
pub const DelayFn = *const fn (context: ?*anyopaque, ms: u32) void;

pub const Options = struct {
    /// Lines affected by the capability (tputs `affcnt`).
    affcnt: i32 = 1,
    /// Character written as padding; null means no padding is emitted.
    pad_char: ?u8 = null,
    /// Output speed in bits per second, used to size padding.
    baud_rate: u32 = 9600,
    /// Whether normal-delay padding is used. This is tputs' `normal_delay`,
    /// which the C caller derives from `pb`, `xon_xoff` and the baud rate.
    padding: bool = true,
    /// Padding is emitted regardless of `padding` (bell and flash).
    always_delay: bool = false,
    /// Honor BSD-style leading delay prefixes such as "50.5*".
    bsd_padding: bool = false,
    /// Receives delays when `pad_char` is null.
    delay_sink: ?DelayFn = null,
    delay_context: ?*anyopaque = null,
};

pub const TgotoOptions = struct {
    /// The BC capability, appended after a `%.` conversion that produced NUL.
    backspace: ?u8 = null,
};

/// curses.priv.h BAUDBYTE: 7 bits plus parity plus stop bit.
const baud_byte: u64 = 9;

/// Emit `string`, interpreting and consuming `$<...>` padding delays.
pub fn tputs(writer: *std.Io.Writer, string: []const u8, options: Options) Error!void {
    var s = string;

    // BSD-style leading delay, e.g. "50.5*".
    var trailpad: u32 = 0;
    if (options.bsd_padding and s.len > 0 and isDigit(s[0])) {
        while (s.len > 0 and isDigit(s[0])) {
            trailpad = trailpad *| 10 +| (s[0] - '0');
            s = s[1..];
        }
        trailpad *|= 10;
        if (s.len > 0 and s[0] == '.') {
            s = s[1..];
            if (s.len > 0 and isDigit(s[0])) {
                trailpad +|= s[0] - '0';
                s = s[1..];
            }
            while (s.len > 0 and isDigit(s[0])) s = s[1..];
        }
        if (s.len > 0 and s[0] == '*') {
            trailpad = multiplyAffcnt(trailpad, options.affcnt);
            s = s[1..];
        }
    }

    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '$') {
            try writer.writeByte(s[i]);
        } else {
            i += 1;
            if (i >= s.len or s[i] != '<') {
                try writer.writeByte('$');
                if (i < s.len) try writer.writeByte(s[i]);
            } else {
                i += 1;
                if (i >= s.len or (!isDigit(s[i]) and s[i] != '.') or
                    std.mem.indexOfScalar(u8, s[i..], '>') == null)
                {
                    try writer.writeByte('$');
                    try writer.writeByte('<');
                    // Resume at the character after '<', as C does.
                    continue;
                }
                var number: u32 = 0;
                while (i < s.len and isDigit(s[i])) {
                    number = number *| 10 +| (s[i] - '0');
                    i += 1;
                }
                number *|= 10;
                if (i < s.len and s[i] == '.') {
                    i += 1;
                    if (i < s.len and isDigit(s[i])) {
                        number +|= s[i] - '0';
                        i += 1;
                    }
                    while (i < s.len and isDigit(s[i])) i += 1;
                }
                var mandatory = false;
                while (i < s.len and (s[i] == '*' or s[i] == '/')) {
                    if (s[i] == '*') {
                        number = multiplyAffcnt(number, options.affcnt);
                    } else {
                        mandatory = true;
                    }
                    i += 1;
                }
                if (number > 0 and (options.always_delay or options.padding or mandatory)) {
                    try emitDelay(writer, options, number / 10);
                }
            }
        }
        if (i >= s.len) break;
        i += 1;
    }

    if (trailpad > 0 and (options.always_delay or options.padding)) {
        try emitDelay(writer, options, trailpad / 10);
    }
}

fn emitDelay(writer: *std.Io.Writer, options: Options, ms: u32) Error!void {
    if (options.pad_char) |pad| {
        const count = (@as(u64, ms) * options.baud_rate) / (baud_byte * 1000);
        try writer.splatByteAll(pad, @intCast(count));
    } else if (options.delay_sink) |sink| {
        sink(options.delay_context, ms);
    }
}

fn multiplyAffcnt(number: u32, affcnt: i32) u32 {
    // A non-positive count disables padding in C because the product is not
    // positive; clamping to zero gives the same observable result.
    if (affcnt <= 0) return 0;
    return number *| @as(u32, @intCast(affcnt));
}

/// Cursor addressing for a capability string: termcap strings are expanded by
/// the local helper, terminfo strings by tparm with (y, x) as parameters.
pub fn tgoto(
    writer: *std.Io.Writer,
    string: []const u8,
    x: i32,
    y: i32,
    options: TgotoOptions,
) TgotoError!void {
    if (isTermcap(string)) return tgotoTermcap(writer, string, x, y, options);
    return tparm.expand(writer, string, &.{ .{ .number = y }, .{ .number = x } });
}

/// A termcap string has no `%p` parameter references and no `$<` padding.
fn isTermcap(string: []const u8) bool {
    if (string.len == 0) return false;
    var i: usize = 0;
    while (i < string.len) {
        if (string[i] == '%') {
            i += 1;
            if (i < string.len and string[i] == 'p') return false;
        } else if (string[i] == '$' and i + 1 < string.len and string[i + 1] == '<') {
            return false;
        }
        i += 1;
    }
    return true;
}

/// Ports `tgoto_internal`: the termcap `%` directives, including two-digit
/// (`%2`, `%3`) and single-character (`%.`) addressing.
///
/// Bytes after `%>` are compared as unsigned values; the C code uses plain
/// char, which is signed on the reference platform.
pub fn tgotoTermcap(
    writer: *std.Io.Writer,
    string: []const u8,
    x: i32,
    y: i32,
    options: TgotoOptions,
) TgotoError!void {
    var param = [3]i32{ y, x, 0 };
    var value_index: usize = 0;
    var need_bc = false;
    var i: usize = 0;
    while (i < string.len) {
        if (string[i] != '%') {
            try writer.writeByte(string[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= string.len) break; // trailing '%' is dropped
        var have_format = false;
        var width: usize = 0;
        var zero = false;
        switch (string[i]) {
            'd' => have_format = true,
            '2' => {
                have_format = true;
                width = 2;
                zero = true;
                param[value_index] = @rem(param[value_index], 100);
            },
            '3' => {
                have_format = true;
                width = 3;
                zero = true;
                param[value_index] = @rem(param[value_index], 1000);
            },
            '+' => {
                i += 1;
                if (i >= string.len) return error.InvalidFormat;
                param[value_index] +%= @as(i32, string[i]);
                try writeCharValue(writer, &param, value_index, options.backspace, &need_bc);
            },
            '.' => try writeCharValue(writer, &param, value_index, options.backspace, &need_bc),
            '%' => try writer.writeByte('%'),
            'r' => std.mem.swap(i32, &param[0], &param[1]),
            'i' => {
                param[0] +%= 1;
                param[1] +%= 1;
            },
            '>' => {
                if (i + 2 >= string.len) return error.InvalidFormat;
                if (param[value_index] > @as(i32, string[i + 1]))
                    param[value_index] +%= @as(i32, string[i + 2]);
                i += 2;
            },
            'n' => {
                param[0] ^= 0o140;
                param[1] ^= 0o140;
            },
            'B' => param[value_index] = 16 *% @divTrunc(param[value_index], 10) +%
                @rem(param[value_index], 10),
            'D' => param[value_index] -%= 2 *% @rem(param[value_index], 16),
            else => return error.InvalidFormat,
        }
        if (have_format) {
            try writeDecimal(writer, param[value_index], width, zero);
            value_index += 1;
        }
        if (value_index > 2) {
            value_index = 2;
            param[2] = 0;
        }
        i += 1;
    }
    if (need_bc) {
        if (options.backspace) |bc| try writer.writeByte(bc);
    }
}

fn writeCharValue(
    writer: *std.Io.Writer,
    param: *[3]i32,
    value_index: usize,
    backspace: ?u8,
    need_bc: *bool,
) Error!void {
    var value = param[value_index];
    if (value == 0) {
        if (backspace != null) {
            value += 1;
            need_bc.* = true;
        } else {
            value = 0o200;
        }
    }
    try writer.writeByte(@truncate(@as(u32, @bitCast(value))));
    param[value_index] = value +% 1;
}

/// Minimal printf for the tgoto formats: `%d` (width 0) and `%02d`/`%03d`.
fn writeDecimal(writer: *std.Io.Writer, value: i32, width: usize, zero: bool) Error!void {
    var digits: [16]u8 = undefined;
    var digits_len: usize = 0;
    const negative = value < 0;
    var magnitude: u32 = if (negative)
        0 -% @as(u32, @bitCast(value))
    else
        @as(u32, @bitCast(value));
    while (magnitude != 0) {
        digits[digits_len] = '0' + @as(u8, @intCast(magnitude % 10));
        digits_len += 1;
        magnitude /= 10;
    }
    if (digits_len == 0) {
        digits[0] = '0';
        digits_len = 1;
    }
    const body_len = digits_len + @intFromBool(negative);
    const pad: usize = if (width > body_len) width - body_len else 0;
    if (!zero) try writer.splatByteAll(' ', pad);
    if (negative) try writer.writeByte('-');
    if (zero) try writer.splatByteAll('0', pad);
    var k = digits_len;
    while (k > 0) {
        k -= 1;
        try writer.writeByte(digits[k]);
    }
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

const testing = std.testing;

fn expectOutput(expected: []const u8, string: []const u8, options: Options) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tputs(&out.writer, string, options);
    try testing.expectEqualStrings(expected, out.written());
}

fn zeros(comptime count: usize) []const u8 {
    return &@as([count]u8, @splat(0));
}

fn expectTgoto(expected: []const u8, string: []const u8, x: i32, y: i32) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tgoto(&out.writer, string, x, y, .{});
    try testing.expectEqualStrings(expected, out.written());
}

fn expectTgotoTermcap(expected: []const u8, string: []const u8, x: i32, y: i32) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tgotoTermcap(&out.writer, string, x, y, .{});
    try testing.expectEqualStrings(expected, out.written());
}

test "tputs writes the string unchanged without padding" {
    try expectOutput("AB", "AB", .{});
    try expectOutput("", "", .{});
}

test "tputs interprets $<...> padding" {
    // Golden counts match ncurses 6.4 tputs at 9600 baud with pad char NUL:
    // nullcount = ms * baud / (9 * 1000).
    try expectOutput(zeros(5), "$<5>", .{ .pad_char = 0, .baud_rate = 9600 });
    try expectOutput(zeros(16), "$<5*>", .{ .pad_char = 0, .baud_rate = 9600, .affcnt = 3 });
    try expectOutput(zeros(5), "$<5/>", .{ .pad_char = 0, .baud_rate = 9600 });
    try expectOutput(zeros(1), "$<1.5>", .{ .pad_char = 0, .baud_rate = 9600 });
    try expectOutput(&.{ 0, 0, 'A', 0, 0, 0, 'B' }, "$<2>A$<3>B", .{
        .pad_char = 0,
        .baud_rate = 9600,
    });
}

test "tputs honors the padding switches" {
    // Normal padding off and no mandatory marker: delay is dropped.
    try expectOutput("", "$<5>", .{ .pad_char = 0, .padding = false });
    // '/' forces the delay anyway.
    try expectOutput(zeros(5), "$<5/>", .{
        .pad_char = 0,
        .baud_rate = 9600,
        .padding = false,
    });
    // always_delay (bell/flash) also forces it.
    try expectOutput(zeros(5), "$<5>", .{
        .pad_char = 0,
        .baud_rate = 9600,
        .padding = false,
        .always_delay = true,
    });
}

test "tputs reports delays when there is no pad character" {
    const Recorder = struct {
        total: u32 = 0,
        calls: u32 = 0,
        fn sink(context: ?*anyopaque, ms: u32) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.total += ms;
            self.calls += 1;
        }
    };
    var recorder: Recorder = .{};
    try expectOutput("A", "$<5>A$<2>", .{
        .delay_sink = Recorder.sink,
        .delay_context = &recorder,
    });
    try testing.expectEqual(@as(u32, 7), recorder.total);
    try testing.expectEqual(@as(u32, 2), recorder.calls);
}

test "tputs leaves malformed padding visible" {
    try expectOutput("$<x>", "$<x>", .{ .pad_char = 0 });
    try expectOutput("$x", "$x", .{ .pad_char = 0 });
    try expectOutput("$", "$", .{ .pad_char = 0 });
    try expectOutput("$<12", "$<12", .{ .pad_char = 0 });
    try expectOutput("$<>", "$<>", .{ .pad_char = 0 });
    try expectOutput("$<", "$<", .{ .pad_char = 0 });
}

test "tputs BSD prefix padding is opt-in" {
    // Trailpad 50.5 * affcnt 2 = 1010 tenths -> 101 ms -> 107 NULs.
    const expected = blk: {
        var bytes: [108]u8 = @splat(0);
        bytes[0] = 'X';
        break :blk bytes;
    };
    try expectOutput(&expected, "50.5*X", .{
        .pad_char = 0,
        .baud_rate = 9600,
        .affcnt = 2,
        .bsd_padding = true,
    });
    // Off by default, matching the reference build (BSD_TPUTS=0).
    try expectOutput("50.5*X", "50.5*X", .{ .pad_char = 0, .affcnt = 2 });
}

test "tgoto expands terminfo cup strings" {
    // C 6.4: tgoto("\E[%i%p1%d;%p2%dH", 10, 5) = "\E[6;11H".
    try expectTgoto("\x1b[6;11H", "\x1b[%i%p1%d;%p2%dH", 10, 5);
    try expectTgoto("\x1b[2;3H", "\x1b[%i%p1%d;%p2%dH", 2, 1);
    try expectTgoto("", "", 10, 5);
}

test "tgoto termcap helper formats coordinates" {
    try expectTgotoTermcap("<5>", "<%d>", 10, 5);
    try expectTgotoTermcap("<05>", "<%2>", 10, 5);
    try expectTgotoTermcap("<23>", "<%2>", 10, 123);
    try expectTgotoTermcap("<005>", "<%3>", 10, 5);
    try expectTgotoTermcap("<F>", "<%+A>", 10, 5);
    try expectTgotoTermcap("<\x80>", "<%.>", 10, 0);
    try expectTgotoTermcap("100%", "100%%", 10, 5);
    try expectTgotoTermcap("<10;5>", "<%r%d;%d>", 10, 5);
    try expectTgotoTermcap("<6;11>", "<%i%d;%d>", 10, 5);
    try expectTgotoTermcap("<5>", "<%>1X%d>", 10, 5);
    try expectTgotoTermcap("<149>", "<%>Z1%d>", 10, 100);
    try expectTgotoTermcap("<101>", "<%n%d>", 10, 5);
    try expectTgotoTermcap("<25>", "<%B%d>", 10, 19);
    try expectTgotoTermcap("<13>", "<%D%d>", 10, 19);
    try expectTgotoTermcap("<5;10;0;0>", "<%d;%d;%d;%d>", 10, 5);
    try expectTgotoTermcap("A", "A%", 10, 5);
}

test "tgoto termcap helper handles backspace" {
    try expectTgotoTermcap("<\x80>", "<%.>", 10, 0);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tgotoTermcap(&out.writer, "<%.>", 10, 0, .{ .backspace = '\x08' });
    try testing.expectEqualStrings("<\x01>\x08", out.written());
}

test "tgoto rejects truncated directives" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.InvalidFormat, tgotoTermcap(&out.writer, "%q", 10, 5, .{}));
    try testing.expectError(error.InvalidFormat, tgotoTermcap(&out.writer, "%>", 10, 5, .{}));
    try testing.expectError(error.InvalidFormat, tgotoTermcap(&out.writer, "%+", 10, 5, .{}));
}

//! Parameterized capability-string expansion (`tparm`/`tiparm`).
//!
//! Ports the expansion loop, the `%`-format parser and the parameter
//! analysis of ncurses 6.4 `ncurses/tinfo/lib_tparm.c`. Expansion writes to a
//! caller-supplied `std.Io.Writer` instead of ncurses' global output buffer,
//! and malformed directives return typed errors where the C code would
//! silently skip them or read past the format string.

const std = @import("std");

/// ncurses' NUM_PARM: parameters are named `%p1` through `%p9`.
pub const max_params = 9;
/// ncurses' STACKSIZE.
pub const max_stack = 20;

/// Errors from a malformed format string.
pub const FormatError = error{
    /// A `%` directive is incomplete or is not one ncurses defines.
    InvalidFormat,
    /// `%pN` names a parameter outside 1..9.
    InvalidParameter,
    /// `%P` or `%g` names no variable in a-z or A-Z.
    InvalidVariable,
    /// `%{...}` is unterminated or its value does not fit an i32.
    InvalidConstant,
    /// `%'c'` is unterminated.
    InvalidCharConstant,
    /// An operator popped more values than the stack holds.
    StackUnderflow,
    /// More than `max_stack` values were pushed.
    StackOverflow,
    /// `%t`, `%e` or `%;` appears outside `%? ... %;`.
    UnexpectedConditional,
    /// `%?` was not closed by `%;`.
    UnterminatedConditional,
};

pub const Error = FormatError || std.Io.Writer.Error;

/// One entry on the tparm stack. ncurses keeps a union of int and char*; the
/// tag makes the same distinction explicit.
pub const Value = union(enum) {
    number: i32,
    string: []const u8,
};

/// State that outlives one expansion: the `%P[A-Z]`/`%g[A-Z]` static
/// variables, which SVr4 curses stores in the terminal structure.
pub const State = struct {
    static_vars: [26]i32 = @splat(0),
};

/// Expand `format` with `params`, using fresh static variables.
pub fn expand(writer: *std.Io.Writer, format: []const u8, params: []const Value) Error!void {
    var state: State = .{};
    return expandWithState(&state, writer, format, params);
}

/// Expand `format` with `params`, keeping `%P[A-Z]`/`%g[A-Z]` variables in
/// `state` across calls.
///
/// Missing parameters read as the number zero, matching ncurses' zeroed
/// `TPARM_DATA` (the C varargs code instead reads whatever the caller left on
/// the stack, which is undefined).
pub fn expandWithState(
    state: *State,
    writer: *std.Io.Writer,
    format: []const u8,
    params: []const Value,
) Error!void {
    var params_copy: [max_params]Value = @splat(.{ .number = 0 });
    for (params[0..@min(params.len, max_params)], 0..) |param, i| params_copy[i] = param;

    var machine: Machine = .{ .writer = writer, .state = state, .params = params_copy };
    const counts = analyze(format);
    if (counts.popped == 0) {
        // Termcap compatibility: with no explicit %p pops, push the
        // parameters in reverse so successive %d's read them in order.
        machine.termcap_hack = true;
        var n = counts.parsed;
        while (n > 0) {
            n -= 1;
            try machine.push(params_copy[n]);
        }
    }
    try machine.run(format);
}

const Machine = struct {
    writer: *std.Io.Writer,
    state: *State,
    params: [max_params]Value,
    stack: [max_stack]Value = undefined,
    stack_ptr: usize = 0,
    dynamic_vars: [26]i32 = @splat(0),
    incremented_two: bool = false,
    termcap_hack: bool = false,
    /// Open `%?` conditionals.
    depth: usize = 0,

    fn push(self: *Machine, value: Value) Error!void {
        if (self.stack_ptr >= max_stack) return error.StackOverflow;
        self.stack[self.stack_ptr] = value;
        self.stack_ptr += 1;
    }

    fn pop(self: *Machine) Error!Value {
        if (self.stack_ptr == 0) return error.StackUnderflow;
        self.stack_ptr -= 1;
        return self.stack[self.stack_ptr];
    }

    fn popNumber(self: *Machine) Error!i32 {
        return switch (try self.pop()) {
            .number => |n| n,
            .string => 0,
        };
    }

    fn popString(self: *Machine) Error![]const u8 {
        return switch (try self.pop()) {
            .string => |s| s,
            .number => "",
        };
    }

    fn run(self: *Machine, format: []const u8) Error!void {
        var i: usize = 0;
        while (i < format.len) {
            if (format[i] != '%') {
                try self.writer.writeByte(format[i]);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= format.len) return error.InvalidFormat;
            const f = try parseFormat(format[i..]);
            i += f.consumed;
            if (i >= format.len) return error.InvalidFormat;
            const directive = format[i];
            i += 1;

            if (f.conversion != 0) {
                switch (directive) {
                    'd', 'o', 'x', 'X' => try self.writeNumber(f, try self.popNumber()),
                    // ncurses ignores the parsed width/precision for %c.
                    'c' => try self.writeChar(try self.popNumber()),
                    's' => try self.writeString(f, try self.popString()),
                    else => return error.InvalidFormat,
                }
                continue;
            }
            if (f.any and directive != '%') return error.InvalidFormat;

            switch (directive) {
                '%' => try self.writer.writeByte('%'),
                'l' => {
                    const text = try self.popString();
                    try self.push(.{ .number = @intCast(text.len) });
                },
                'p' => {
                    if (i >= format.len) return error.InvalidParameter;
                    const digit = format[i];
                    i += 1;
                    if (digit < '1' or digit > '9') return error.InvalidParameter;
                    try self.push(self.params[digit - '1']);
                },
                'P', 'g' => {
                    if (i >= format.len) return error.InvalidVariable;
                    const name = format[i];
                    i += 1;
                    if (name >= 'A' and name <= 'Z') {
                        const index = name - 'A';
                        if (directive == 'P') {
                            self.state.static_vars[index] = try self.popNumber();
                        } else {
                            try self.push(.{ .number = self.state.static_vars[index] });
                        }
                    } else if (name >= 'a' and name <= 'z') {
                        const index = name - 'a';
                        if (directive == 'P') {
                            self.dynamic_vars[index] = try self.popNumber();
                        } else {
                            try self.push(.{ .number = self.dynamic_vars[index] });
                        }
                    } else {
                        return error.InvalidVariable;
                    }
                },
                '\'' => {
                    if (i + 1 >= format.len or format[i + 1] != '\'')
                        return error.InvalidCharConstant;
                    try self.push(.{ .number = format[i] });
                    i += 2;
                },
                '{' => {
                    var number: i32 = 0;
                    while (i < format.len and isDigit(format[i])) : (i += 1) {
                        const digit: i32 = format[i] - '0';
                        const scaled = @mulWithOverflow(number, 10);
                        if (scaled[1] != 0) return error.InvalidConstant;
                        const added = @addWithOverflow(scaled[0], digit);
                        if (added[1] != 0) return error.InvalidConstant;
                        number = added[0];
                    }
                    if (i >= format.len or format[i] != '}') return error.InvalidConstant;
                    i += 1;
                    try self.push(.{ .number = number });
                },
                '+', '-', '*', '/', 'm', 'A', 'O', '&', '|', '^', '=', '<', '>' => {
                    const y = try self.popNumber();
                    const x = try self.popNumber();
                    try self.push(.{ .number = switch (directive) {
                        '+' => x +% y,
                        '-' => x -% y,
                        '*' => x *% y,
                        '/' => divide(x, y),
                        'm' => modulo(x, y),
                        'A' => @intFromBool(x != 0 and y != 0),
                        'O' => @intFromBool(x != 0 or y != 0),
                        '&' => x & y,
                        '|' => x | y,
                        '^' => x ^ y,
                        '=' => @intFromBool(x == y),
                        '<' => @intFromBool(x < y),
                        '>' => @intFromBool(x > y),
                        else => unreachable,
                    } });
                },
                '!', '~' => {
                    const x = try self.popNumber();
                    try self.push(.{ .number = if (directive == '!') @intFromBool(x == 0) else ~x });
                },
                'i' => {
                    // Increment the first two parameters once. With the
                    // termcap hack the stack holds them reversed, and 6.4
                    // stores the increments in forward order there; this
                    // port keeps that byte-for-byte behavior.
                    if (!self.incremented_two) {
                        self.incremented_two = true;
                        if (self.params[0] == .number) {
                            self.params[0].number +%= 1;
                            if (self.termcap_hack) self.stack[0] = self.params[0];
                        }
                        if (self.params[1] == .number) {
                            self.params[1].number +%= 1;
                            if (self.termcap_hack) self.stack[1] = self.params[1];
                        }
                    }
                },
                '?' => self.depth += 1,
                't' => {
                    if (self.depth == 0) return error.UnexpectedConditional;
                    if (try self.popNumber() == 0) try self.skipConditional(format, &i, true);
                },
                'e' => {
                    if (self.depth == 0) return error.UnexpectedConditional;
                    try self.skipConditional(format, &i, false);
                },
                ';' => {
                    if (self.depth == 0) return error.UnexpectedConditional;
                    self.depth -= 1;
                },
                else => return error.InvalidFormat,
            }
        }
        if (self.depth != 0) return error.UnterminatedConditional;
    }

    /// Scan to the `%e` (when `stop_at_else`) or `%;` that closes the current
    /// conditional, honoring nested `%? ... %;` groups. Consumes the
    /// terminator.
    fn skipConditional(
        self: *Machine,
        format: []const u8,
        i: *usize,
        stop_at_else: bool,
    ) Error!void {
        var level: usize = 0;
        while (i.* < format.len) {
            if (format[i.*] == '%') {
                i.* += 1;
                if (i.* >= format.len) return error.InvalidFormat;
                switch (format[i.*]) {
                    '?' => level += 1,
                    ';' => {
                        if (level > 0) {
                            level -= 1;
                        } else {
                            i.* += 1;
                            self.depth -= 1;
                            return;
                        }
                    },
                    'e' => {
                        if (level == 0 and stop_at_else) {
                            i.* += 1;
                            return;
                        }
                    },
                    else => {},
                }
            }
            i.* += 1;
        }
        return error.UnterminatedConditional;
    }

    fn writeChar(self: *Machine, c: i32) Error!void {
        // save_char() maps NUL to 0200 and otherwise truncates to a byte.
        const byte: u8 = if (c == 0) 0o200 else @truncate(@as(u32, @bitCast(c)));
        try self.writer.writeByte(byte);
    }

    fn writeNumber(self: *Machine, f: Format, n: i32) Error!void {
        var digits: [16]u8 = undefined;
        var digits_len: usize = 0;
        const negative = f.conversion == 'd' and n < 0;
        const magnitude: u32 = if (f.conversion == 'd')
            (if (n < 0) 0 -% @as(u32, @bitCast(n)) else @as(u32, @bitCast(n)))
        else
            @as(u32, @bitCast(n));
        const base: u32 = switch (f.conversion) {
            'o' => 8,
            'x', 'X' => 16,
            else => 10,
        };
        const upper = f.conversion == 'X';

        var value = magnitude;
        while (value != 0) {
            digits[digits_len] = digitChar(value % base, upper);
            digits_len += 1;
            value /= base;
        }
        if (digits_len == 0) {
            digits[0] = '0';
            digits_len = 1;
        }
        if (f.precision) |precision| {
            if (precision == 0 and magnitude == 0) digits_len = 0;
        }
        const precision_zeros: usize = if (f.precision) |precision|
            (if (precision > digits_len) precision - digits_len else 0)
        else
            0;

        var prefix: []const u8 = "";
        if (f.hash) {
            switch (f.conversion) {
                'o' => if (digits_len == 0 or digits[digits_len - 1] != '0') {
                    prefix = "0";
                },
                'x' => if (magnitude != 0) {
                    prefix = "0x";
                },
                'X' => if (magnitude != 0) {
                    prefix = "0X";
                },
                else => {},
            }
        }
        var sign: []const u8 = "";
        if (f.conversion == 'd') {
            if (negative) sign = "-" else if (f.space) sign = " ";
        }

        const body_len = sign.len + prefix.len + precision_zeros + digits_len;
        const pad: usize = if (f.width > body_len) f.width - body_len else 0;
        const zero_pad = f.zero and !f.minus and f.precision == null;

        if (!zero_pad and !f.minus) try self.writer.splatByteAll(' ', pad);
        try self.writer.writeAll(sign);
        try self.writer.writeAll(prefix);
        if (zero_pad) try self.writer.splatByteAll('0', pad);
        try self.writer.splatByteAll('0', precision_zeros);
        var k = digits_len;
        while (k > 0) {
            k -= 1;
            try self.writer.writeByte(digits[k]);
        }
        if (f.minus) try self.writer.splatByteAll(' ', pad);
    }

    fn writeString(self: *Machine, f: Format, text_in: []const u8) Error!void {
        var text = text_in;
        if (f.precision) |precision| text = text[0..@min(precision, text.len)];
        const pad: usize = if (f.width > text.len) f.width - text.len else 0;
        if (!f.minus) try self.writer.splatByteAll(if (f.zero) '0' else ' ', pad);
        try self.writer.writeAll(text);
        if (f.minus) try self.writer.splatByteAll(' ', pad);
    }
};

/// The printf subset ncurses builds after a `%`: flags `-` (only after `:`),
/// `#`, space, a width, an optional precision and a conversion.
const Format = struct {
    minus: bool = false,
    hash: bool = false,
    space: bool = false,
    zero: bool = false,
    width: u32 = 0,
    precision: ?u32 = null,
    conversion: u8 = 0,
    /// Characters consumed from the input after the `%`.
    consumed: usize = 0,
    /// Whether anything was added to the printf format.
    any: bool = false,
};

fn parseFormat(input: []const u8) FormatError!Format {
    var f: Format = .{};
    var allow_minus = false;
    var dot = false;
    var value: u32 = 0;
    var width_digits: usize = 0;
    var i: usize = 0;
    loop: while (i < input.len) {
        switch (input[i]) {
            'c', 'd', 'o', 'x', 'X', 's' => {
                f.conversion = input[i];
                break :loop;
            },
            '.' => {
                // A second dot is an error in ncurses (it drops the flags).
                if (dot) return error.InvalidFormat;
                dot = true;
                f.width = value;
                value = 0;
                f.any = true;
                i += 1;
            },
            '#' => {
                f.hash = true;
                f.any = true;
                i += 1;
            },
            ' ' => {
                f.space = true;
                f.any = true;
                i += 1;
            },
            ':' => {
                // Only enables the '-' flag; not part of the printf format.
                allow_minus = true;
                i += 1;
            },
            '-' => {
                if (!allow_minus) break :loop;
                f.minus = true;
                f.any = true;
                i += 1;
            },
            '0'...'9' => {
                if (!dot) {
                    if (width_digits == 0 and input[i] == '0') f.zero = true;
                    width_digits += 1;
                }
                value = value * 10 + (input[i] - '0');
                if (value > 10000) return error.InvalidFormat;
                f.any = true;
                i += 1;
            },
            else => break :loop,
        }
    }
    if (dot) f.precision = value else f.width = value;
    f.consumed = i;
    return f;
}

const Counts = struct {
    /// Highest `%pN` referenced.
    popped: usize,
    /// ncurses' coarse pop count, capped at 2, used for the termcap hack.
    parsed: usize,
};

/// Ports `_nc_tparm_analyze`: walk the format tracking a stack-effect level and
/// remember the highest parameter number seen.
fn analyze(format: []const u8) Counts {
    var lastpop: i32 = -1;
    var level: i32 = -1;
    var number: i32 = 0;
    var popped: i32 = 0;
    var i: usize = 0;
    while (i < format.len) {
        if (format[i] == '%') {
            i += 1;
            const f = parseFormat(format[i..]) catch Format{};
            i += f.consumed;
            if (i >= format.len) break;
            switch (format[i]) {
                'd', 'o', 'x', 'X', 'c' => {
                    if (lastpop <= 0) bump(&number, level);
                    level -= 1;
                    lastpop = -1;
                },
                'l', 's' => {
                    if (lastpop > 0) level -= 1;
                    bump(&number, level);
                },
                'p' => {
                    i += 1;
                    if (i < format.len) {
                        const n: i32 = @as(i32, format[i]) - '0';
                        if (n >= 0 and n <= max_params) {
                            level += 1;
                            lastpop = n;
                            if (n > popped) popped = n;
                        }
                    }
                },
                'P' => i += 1,
                'g' => {
                    level += 1;
                    i += 1;
                },
                '\'' => {
                    level += 1;
                    i += 2;
                    lastpop = -1;
                },
                '{' => {
                    level += 1;
                    i += 1;
                    while (i < format.len and isDigit(format[i])) i += 1;
                },
                '+', '-', '*', '/', 'm', 'A', 'O', '&', '|', '^', '=', '<', '>' => {
                    bump(&number, level);
                    level -= 1;
                    lastpop = -1;
                },
                '!', '~' => {
                    bump(&number, level);
                    lastpop = -1;
                },
                else => {},
            }
        }
        i += 1;
    }
    return .{ .popped = @intCast(popped), .parsed = @intCast(number) };
}

fn bump(number: *i32, level: i32) void {
    if (level < 0 and number.* < 2) number.* += 1;
}

fn divide(x: i32, y: i32) i32 {
    if (y == 0) return 0;
    if (x == std.math.minInt(i32) and y == -1) return std.math.minInt(i32);
    return @divTrunc(x, y);
}

fn modulo(x: i32, y: i32) i32 {
    if (y == 0) return 0;
    if (y == -1) return 0;
    return @rem(x, y);
}

fn digitChar(value: u32, upper: bool) u8 {
    return if (value < 10)
        '0' + @as(u8, @intCast(value))
    else if (upper)
        'A' + @as(u8, @intCast(value - 10))
    else
        'a' + @as(u8, @intCast(value - 10));
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

const testing = std.testing;

fn num(value: i32) Value {
    return .{ .number = value };
}

fn str(value: []const u8) Value {
    return .{ .string = value };
}

fn expectExpand(expected: []const u8, format: []const u8, params: []const Value) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try expand(&out.writer, format, params);
    try testing.expectEqualStrings(expected, out.written());
}

fn expectFormatError(expected: FormatError, format: []const u8, params: []const Value) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(expected, expand(&out.writer, format, params));
}

test "cup expands with %i and %p" {
    // xterm-256color: cup=\E[%i%p1%d;%p2%dH
    try expectExpand("\x1b[2;3H", "\x1b[%i%p1%d;%p2%dH", &.{ num(1), num(2) });
    try expectExpand("2;3", "%i%p1%d;%p2%d", &.{ num(1), num(2) });
    // %i applies once even when repeated.
    try expectExpand("23", "%i%i%p1%d%p2%d", &.{ num(1), num(2) });
}

test "%c writes one byte like save_char" {
    try expectExpand("A", "%c", &.{num(65)});
    // NUL is mapped to 0200 so tputs never sees a terminator.
    try expectExpand("\x80", "%c", &.{num(0)});
    // Other values are truncated to a byte.
    try expectExpand("\x03", "%c", &.{num(259)});
}

test "printf-style numeric conversions" {
    try expectExpand(" 5", "%2d", &.{num(5)});
    try expectExpand("005", "%03d", &.{num(5)});
    try expectExpand("   -5", "%5d", &.{num(-5)});
    try expectExpand("-05", "%03d", &.{num(-5)});
    try expectExpand(" 5", "% d", &.{num(5)});
    try expectExpand("0xff", "%#x", &.{num(255)});
    try expectExpand("0XFF", "%#X", &.{num(255)});
    try expectExpand("0", "%#x", &.{num(0)});
    try expectExpand("010", "%#o", &.{num(8)});
    try expectExpand("5  ", "%:-3d", &.{num(5)});
    try expectExpand("005", "%.3d", &.{num(5)});
    try expectExpand(" 05", "%3.2d", &.{num(5)});
    try expectExpand("   07", "%5.2d", &.{num(7)});
    try expectExpand("", "%.0d", &.{num(0)});
}

test "printf-style string conversions" {
    try expectExpand("abcdef", "%s", &.{str("abcdef")});
    try expectExpand("abc", "%.3s", &.{str("abcdef")});
    try expectExpand("   ab", "%5s", &.{str("ab")});
    try expectExpand("ab   ", "%:-5s", &.{str("ab")});
    // sprintf on the reference platform zero-pads %05s.
    try expectExpand("000ab", "%05s", &.{str("ab")});
    // A number popped as a string is the empty string.
    try expectExpand("", "%s", &.{num(7)});
}

test "%l pushes the string length" {
    try expectExpand("5", "%p1%l%d", &.{str("hello")});
    try expectExpand("0", "%p1%l%d", &.{num(5)});
}

test "arithmetic and logic" {
    try expectExpand("2", "%{5}%{3}%-%d", &.{});
    try expectExpand("1", "%{5}%{3}%/%d", &.{});
    try expectExpand("1", "%{10}%{3}%m%d", &.{});
    try expectExpand("0", "%{5}%{0}%/%d", &.{});
    try expectExpand("0", "%{5}%{0}%m%d", &.{});
    try expectExpand("0", "%{1}%{2}%&%d", &.{});
    try expectExpand("3", "%{1}%{2}%|%d", &.{});
    try expectExpand("6", "%{5}%{3}%^%d", &.{});
    try expectExpand("1", "%{2}%{2}%=%d", &.{});
    try expectExpand("1", "%{2}%{3}%<%d", &.{});
    try expectExpand("1", "%{3}%{2}%>%d", &.{});
    try expectExpand("1", "%{0}%!%d", &.{});
    try expectExpand("-1", "%{0}%~%d", &.{});
    try expectExpand("1", "%{1}%{1}%A%d", &.{});
    try expectExpand("0", "%{1}%{0}%A%d", &.{});
    try expectExpand("1", "%{1}%{0}%O%d", &.{});
}

test "conditional groups select one branch" {
    const cond = "%?%p1%{1}%=%tone%eother%;";
    try expectExpand("one", cond, &.{num(1)});
    try expectExpand("other", cond, &.{num(2)});
    // Nested conditionals.
    const nested = "%?%p1%t%?%p2%txy%eab%;%eZZ%;";
    try expectExpand("xy", nested, &.{ num(1), num(1) });
    try expectExpand("ab", nested, &.{ num(1), num(0) });
    try expectExpand("ZZ", nested, &.{ num(0), num(1) });
    // else-if chain.
    const chain = "%?%p1%{1}%=%tone%e%p1%{2}%=%ttwo%ethree%;";
    try expectExpand("one", chain, &.{num(1)});
    try expectExpand("two", chain, &.{num(2)});
    try expectExpand("three", chain, &.{num(3)});
}

test "variables" {
    try expectExpand("7", "%p1%Pa%ga%d", &.{num(7)});
    try expectExpand("A", "%'A'%c", &.{});
    try expectExpand("A", "%{65}%c", &.{});
    try expectExpand("100%", "100%%", &.{});

    // Uppercase variables persist in State across expansions.
    var state: State = .{};
    var first: std.Io.Writer.Allocating = .init(testing.allocator);
    defer first.deinit();
    try expandWithState(&state, &first.writer, "%p1%PA", &.{num(7)});
    var second: std.Io.Writer.Allocating = .init(testing.allocator);
    defer second.deinit();
    try expandWithState(&state, &second.writer, "%gA%d", &.{});
    try testing.expectEqualStrings("7", second.written());
}

test "termcap hack feeds parameters to bare %d" {
    try expectExpand("5;10", "%d;%d", &.{ num(5), num(10) });
    // Matches ncurses 6.4, which stores the increments in forward order
    // while the hacked stack holds the parameters reversed.
    try expectExpand("11;6", "%i%d;%d", &.{ num(5), num(10) });
    try expectExpand("0", "%p9%d", &.{});
}

test "padding sequences pass through untouched" {
    try expectExpand("3$<5>", "%p1%d$<5>", &.{num(3)});
    try expectExpand("4%$<2>", "%p1%d%%$<2>", &.{num(4)});
}

test "malformed formats are rejected" {
    try expectFormatError(error.InvalidFormat, "%p1%d%", &.{});
    try expectFormatError(error.InvalidFormat, "%q", &.{});
    try expectFormatError(error.InvalidFormat, "%2p1%d", &.{});
    try expectFormatError(error.InvalidFormat, "%5.3.2d", &.{});
    try expectFormatError(error.InvalidParameter, "%p0%d", &.{});
    try expectFormatError(error.InvalidVariable, "%P%d", &.{.{ .number = 1 }});
    try expectFormatError(error.InvalidConstant, "%{12%d", &.{});
    try expectFormatError(error.InvalidConstant, "%{2147483648}%d", &.{});
    try expectFormatError(error.InvalidCharConstant, "%'a%d", &.{});
    try expectFormatError(error.StackUnderflow, "%p1%d%d", &.{num(1)});
    try expectFormatError(error.UnexpectedConditional, "%t", &.{});
    try expectFormatError(error.UnexpectedConditional, "%e", &.{});
    try expectFormatError(error.UnexpectedConditional, "X%eY%;Z", &.{});
    try expectFormatError(error.UnexpectedConditional, "%;", &.{});
    try expectFormatError(error.UnterminatedConditional, "%?%p1%tA", &.{num(1)});
}

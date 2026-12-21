//! Scalar field types: the validation half of ncurses form's built-in
//! TYPE_ALPHA, TYPE_ALNUM, TYPE_INTEGER, TYPE_NUMERIC, TYPE_IPV4, TYPE_ENUM
//! and TYPE_REGEXP plus the generic user type. Mirrors fty_alpha.c,
//! fty_alnum.c, fty_int.c, fty_num.c, fty_ipv4.c, fty_enum.c, fty_generic.c
//! and fty_regex.c; the enum, user and regexp descriptors live in
//! types_enum.zig and types_regex.zig.
//!
//! Each descriptor carries the C type arguments and validates one field
//! buffer, returning `.accept` or `.reject` like the C `fcheck` callback.
//! Buffers are byte strings read as C strings: validation stops at the first
//! NUL, and the blank padding ncurses keeps behind the content is part of the
//! input.
//!
//! The C ctype helper has narrow and wide variants; this port follows the wide
//! (default ncursesw) variant and treats each byte as one character, so
//! non-ASCII input is out of scope. The decimal point is '.' (the C default
//! locale) until locale support lands. On success the C callbacks rewrite
//! buffer 0 with the formatted value through set_field_buffer; that side
//! effect belongs to the form driver and is not part of these pure validators.

const std = @import("std");
const types_enum = @import("types_enum.zig");
const types_regex = @import("types_regex.zig");

/// The C `fcheck` outcome for one buffer.
pub const Verdict = enum { accept, reject };

fn verdict(ok: bool) Verdict {
    return if (ok) .accept else .reject;
}

/// View a field buffer the way the C callbacks do: a C string ending at the
/// first NUL.
fn cString(buffer: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buffer, 0) orelse buffer.len;
    return buffer[0..end];
}

fn isCSpace(c: u8) bool {
    return std.ascii.isWhitespace(c);
}

// ---------------------------------------------------------------------------
// Shared ctype helper (form.priv.h Check_CTYPE_Field, wide variant)
// ---------------------------------------------------------------------------

/// Port of the wide Check_CTYPE_Field macro used by the alpha and alnum types.
/// Leading blanks are skipped, then `check` accepts characters until a blank
/// starts the trailing run. The first blank is only legal once the content has
/// filled `width` columns; a `width` below zero disables that rule. Anything
/// but blanks after the first blank is rejected.
fn checkCtype(width: i32, buffer: []const u8, comptime check: fn (u8) bool) Verdict {
    const s = cString(buffer);
    var start: usize = 0;
    while (start < s.len and s[start] == ' ') start += 1;

    // Empty or all-blank input keeps the C initial result, `width < 0`.
    if (start == s.len) return verdict(width < 0);

    var result = true;
    var blank = false;
    for (s[start..], 0..) |c, n| {
        if (blank) {
            if (c != ' ') return .reject;
        } else if (c == ' ') {
            blank = true;
            result = width <= 0 or n + 1 >= @as(usize, @intCast(width));
        } else if (!check(c)) {
            return .reject;
        }
    }
    return verdict(result);
}

// ---------------------------------------------------------------------------
// TYPE_ALPHA and TYPE_ALNUM
// ---------------------------------------------------------------------------

pub const Alpha = struct {
    /// C `width` argument. Negative disables the width rule.
    width: i32 = -1,

    pub fn validate(self: Alpha, buffer: []const u8) Verdict {
        return checkCtype(self.width, buffer, std.ascii.isAlphabetic);
    }
};

pub const Alnum = struct {
    /// C `width` argument. Negative disables the width rule.
    width: i32 = -1,

    pub fn validate(self: Alnum, buffer: []const u8) Verdict {
        return checkCtype(self.width, buffer, std.ascii.isAlphanumeric);
    }
};

// ---------------------------------------------------------------------------
// TYPE_INTEGER
// ---------------------------------------------------------------------------

/// C atol over the validated shape: leading whitespace, an optional sign and
/// decimal digits, stopping at the first other byte. Values outside i64 are
/// clamped (C leaves overflow undefined).
fn parseLong(s: []const u8) i64 {
    var i: usize = 0;
    while (i < s.len and isCSpace(s[i])) i += 1;

    var negative = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) {
        negative = s[i] == '-';
        i += 1;
    }

    const limit: i128 = @as(i128, std.math.maxInt(i64)) + 1;
    var magnitude: i128 = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        magnitude = @min(magnitude * 10 + (s[i] - '0'), limit);
    }

    if (negative) {
        if (magnitude >= limit) return std.math.minInt(i64);
        return -@as(i64, @intCast(magnitude));
    }
    return @intCast(@min(magnitude, std.math.maxInt(i64)));
}

pub const Integer = struct {
    /// C `precision` argument, applied by the driver's buffer rewrite.
    precision: i32 = 0,
    low: i64 = 0,
    high: i64 = 0,

    pub fn validate(self: Integer, buffer: []const u8) Verdict {
        const s = cString(buffer);
        var start: usize = 0;
        while (start < s.len and s[start] == ' ') start += 1;
        if (start == s.len) return .reject;

        // At most one leading minus, then the C `if (*bp)` guard.
        if (s[start] == '-') start += 1;
        if (start == s.len) return .reject;

        var blank = false;
        for (s[start..]) |c| {
            if (blank) {
                if (c != ' ') return .reject;
            } else if (c == ' ') {
                blank = true;
            } else if (!std.ascii.isDigit(c)) {
                return .reject;
            }
        }

        const value = parseLong(s);
        if (self.low < self.high and (value < self.low or value > self.high)) {
            return .reject;
        }
        return .accept;
    }
};

// ---------------------------------------------------------------------------
// TYPE_NUMERIC
// ---------------------------------------------------------------------------

/// C atof over the validated shape: leading whitespace, an optional sign,
/// digits and at most one decimal point. A string with no digits reads as 0,
/// exactly like atof(".").
fn parseDouble(s: []const u8) f64 {
    var i: usize = 0;
    while (i < s.len and isCSpace(s[i])) i += 1;

    var negative = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) {
        negative = s[i] == '-';
        i += 1;
    }

    var value: f64 = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        value = value * 10 + @as(f64, @floatFromInt(s[i] - '0'));
    }
    if (i < s.len and s[i] == '.') {
        i += 1;
        var scale: f64 = 0.1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            value += @as(f64, @floatFromInt(s[i] - '0')) * scale;
            scale *= 0.1;
        }
    }
    return if (negative) -value else value;
}

pub const Numeric = struct {
    /// C `precision` argument, applied by the driver's buffer rewrite.
    precision: i32 = 0,
    low: f64 = 0,
    high: f64 = 0,

    pub fn validate(self: Numeric, buffer: []const u8) Verdict {
        const s = cString(buffer);
        var start: usize = 0;
        while (start < s.len and s[start] == ' ') start += 1;
        if (start == s.len) return .reject;

        // At most one leading sign, then the C `if (*bp)` guard.
        if (s[start] == '-' or s[start] == '+') start += 1;
        if (start == s.len) return .reject;

        var points: usize = 0;
        var blank = false;
        for (s[start..]) |c| {
            if (blank) {
                if (c != ' ') return .reject;
            } else if (c == ' ') {
                blank = true;
            } else if (c == '.') {
                points += 1;
                if (points > 1) return .reject;
            } else if (!std.ascii.isDigit(c)) {
                return .reject;
            }
        }

        const value = parseDouble(s);
        if (self.low < self.high and (value < self.low or value > self.high)) {
            return .reject;
        }
        return .accept;
    }
};

// ---------------------------------------------------------------------------
// TYPE_IPV4
// ---------------------------------------------------------------------------

/// Port of Check_IPV4_Field: a dotted quad of four `%u` conversions, each of
/// which may carry scanf's whitespace run, sign and decimal digits, followed
/// only by whitespace. The first byte must be a digit.
pub const Ipv4 = struct {
    pub fn validate(_: Ipv4, buffer: []const u8) Verdict {
        const s = cString(buffer);
        if (s.len == 0 or !std.ascii.isDigit(s[0])) return .reject;

        // scanf converts through unsigned long and stores the low 32 bits, so
        // the C check sees a truncated unsigned int.
        var parts = [_]u32{ 0, 0, 0, 0 };
        var parsed: usize = 0;
        var i: usize = 0;
        while (parsed < 4) : (parsed += 1) {
            while (i < s.len and isCSpace(s[i])) i += 1;

            var negative = false;
            if (i < s.len and (s[i] == '+' or s[i] == '-')) {
                negative = s[i] == '-';
                i += 1;
            }

            const first = i;
            var digits: u64 = 0;
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                digits = std.math.mul(u64, digits, 10) catch std.math.maxInt(u64);
                digits = std.math.add(u64, digits, s[i] - '0') catch std.math.maxInt(u64);
            }
            if (i == first) break;

            const converted: u64 = if (negative) 0 -% digits else digits;
            parts[parsed] = @truncate(converted);

            // The literal dots must match exactly; the last conversion has no
            // following literal.
            if (parsed < 3) {
                if (i == s.len or s[i] != '.') break;
                i += 1;
            }
        }
        if (parsed != 4) return .reject;

        while (i < s.len and isCSpace(s[i])) i += 1;
        if (i != s.len) return .reject;
        for (parts) |part| {
            if (part > 255) return .reject;
        }
        return .accept;
    }
};

// ---------------------------------------------------------------------------
// Descriptor dispatch
// ---------------------------------------------------------------------------

/// One scalar field type with its arguments, dispatched by validate().
pub const Scalar = union(enum) {
    alpha: Alpha,
    alnum: Alnum,
    integer: Integer,
    numeric: Numeric,
    ipv4: Ipv4,
    @"enum": types_enum.Enum,
    user: types_enum.User,
    regexp: types_regex.Regexp,

    /// Like validate() but keeps a regexp engine error instead of rejecting;
    /// the other descriptors cannot fail.
    pub fn check(self: Scalar, buffer: []const u8) types_regex.Error!Verdict {
        return switch (self) {
            .alpha => |t| t.validate(buffer),
            .alnum => |t| t.validate(buffer),
            .integer => |t| t.validate(buffer),
            .numeric => |t| t.validate(buffer),
            .ipv4 => |t| t.validate(buffer),
            .@"enum" => |t| verdict(t.validate(buffer)),
            .user => |t| verdict(t.validate(buffer)),
            .regexp => |t| verdict((try t.check(buffer)) == .match),
        };
    }

    pub fn validate(self: Scalar, buffer: []const u8) Verdict {
        return self.check(buffer) catch .reject;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const Case = struct {
    input: []const u8,
    want: Verdict,
};

fn expectTable(descriptor: Scalar, cases: []const Case) !void {
    for (cases) |case| {
        try std.testing.expectEqual(case.want, descriptor.validate(case.input));
    }
}

test "alpha accepts letters and width-checked trailing blanks" {
    try expectTable(.{ .alpha = .{ .width = 3 } }, &.{
        .{ .input = "abc", .want = .accept },
        // The wide helper only checks the width when a blank starts.
        .{ .input = "ab", .want = .accept },
        .{ .input = "abcdef", .want = .accept },
        .{ .input = "abc ", .want = .accept },
        .{ .input = "ab  ", .want = .accept },
        .{ .input = "a   ", .want = .reject },
        .{ .input = "ab c", .want = .reject },
        .{ .input = "ab1", .want = .reject },
        .{ .input = "", .want = .reject },
        .{ .input = "   ", .want = .reject },
        .{ .input = "abc\x00def", .want = .accept },
    });
}

test "alpha with negative width accepts blank input" {
    try expectTable(.{ .alpha = .{} }, &.{
        .{ .input = "", .want = .accept },
        .{ .input = "   ", .want = .accept },
        .{ .input = "abc", .want = .accept },
        .{ .input = "a b", .want = .reject },
        .{ .input = "a1", .want = .reject },
    });
}

test "alnum accepts letters and digits with the same blank rules" {
    try expectTable(.{ .alnum = .{ .width = 3 } }, &.{
        .{ .input = "a1b", .want = .accept },
        .{ .input = "123", .want = .accept },
        .{ .input = "a1", .want = .accept },
        .{ .input = "a1  ", .want = .accept },
        .{ .input = "a1 b", .want = .reject },
        .{ .input = "a_1", .want = .reject },
        .{ .input = "", .want = .reject },
        .{ .input = "   ", .want = .reject },
    });
}

test "integer accepts an optional minus, digits and trailing blanks" {
    try expectTable(.{ .integer = .{ .low = -10, .high = 100 } }, &.{
        .{ .input = "42", .want = .accept },
        .{ .input = "  42  ", .want = .accept },
        .{ .input = "100", .want = .accept },
        .{ .input = "101", .want = .reject },
        .{ .input = "-10", .want = .accept },
        .{ .input = "-11", .want = .reject },
        .{ .input = "+5", .want = .reject },
        .{ .input = "4 2", .want = .reject },
        .{ .input = "42x", .want = .reject },
        .{ .input = "", .want = .reject },
        .{ .input = "   ", .want = .reject },
        // The C guard rejects a lone sign but accepts a sign with blanks.
        .{ .input = "-", .want = .reject },
        .{ .input = "-   ", .want = .accept },
        .{ .input = "007", .want = .accept },
        .{ .input = "42\x00junk", .want = .accept },
    });
}

test "integer range check only applies when low is below high" {
    try expectTable(.{ .integer = .{ .low = 5, .high = 5 } }, &.{
        .{ .input = "9999", .want = .accept },
        .{ .input = "-9999", .want = .accept },
    });
    try expectTable(.{ .integer = .{ .low = 0, .high = 9 } }, &.{
        .{ .input = "10", .want = .reject },
    });
}

test "numeric accepts one decimal point and applies the range" {
    try expectTable(.{ .numeric = .{ .low = 0, .high = 10 } }, &.{
        .{ .input = "3.14", .want = .accept },
        .{ .input = " 3.5 ", .want = .accept },
        .{ .input = "+2.5", .want = .accept },
        .{ .input = "10.0", .want = .accept },
        .{ .input = "10.1", .want = .reject },
        .{ .input = "-1", .want = .reject },
        .{ .input = "1.2.3", .want = .reject },
        .{ .input = "1 2", .want = .reject },
        // atof("1.") and atof(".") both read 1 and 0.
        .{ .input = "1.", .want = .accept },
        .{ .input = ".", .want = .accept },
        .{ .input = "abc", .want = .reject },
        .{ .input = "", .want = .reject },
        .{ .input = "5\x00.5", .want = .accept },
    });
}

test "ipv4 parses four dotted unsigned parts in the 0 to 255 range" {
    try expectTable(.{ .ipv4 = .{} }, &.{
        .{ .input = "127.0.0.1", .want = .accept },
        .{ .input = "255.255.255.255", .want = .accept },
        .{ .input = "256.0.0.1", .want = .reject },
        .{ .input = "1.2.3", .want = .reject },
        .{ .input = "1.2.3.4x", .want = .reject },
        .{ .input = "1.2.3.4 ", .want = .accept },
        .{ .input = "1.2.3.4\t", .want = .accept },
        .{ .input = " 1.2.3.4", .want = .reject },
        // scanf's %u skips whitespace before each conversion.
        .{ .input = "1. 2.3.4", .want = .accept },
        .{ .input = "1.2.3.4.5", .want = .reject },
        .{ .input = "01.02.03.04", .want = .accept },
        .{ .input = "1.2.3.-4", .want = .reject },
        .{ .input = "a.b.c.d", .want = .reject },
        .{ .input = "", .want = .reject },
    });
}

test "scalar dispatch reaches every descriptor" {
    const scalar = Scalar{ .ipv4 = .{} };
    try std.testing.expectEqual(Verdict.accept, scalar.validate("10.0.0.1"));
    try std.testing.expectEqual(Verdict.reject, scalar.validate("10.0.0"));
}

const UserProbe = struct {
    prefix: []const u8,
    calls: usize = 0,
};

fn userProbe(ctx: *UserProbe, buffer: []const u8) bool {
    ctx.calls += 1;
    return std.mem.startsWith(u8, buffer, ctx.prefix);
}

test "scalar dispatch reaches enum user and regexp descriptors" {
    const choices = [_][]const u8{ "one", "two" };
    const enum_type = Scalar{ .@"enum" = .{ .choices = &choices } };
    try std.testing.expectEqual(Verdict.accept, enum_type.validate("two"));
    try std.testing.expectEqual(Verdict.reject, enum_type.validate("three"));

    var probe = UserProbe{ .prefix = "ab" };
    const user_type = Scalar{ .user = try types_enum.user(
        UserProbe,
        &probe,
        .{ .validate = userProbe },
    ) };
    try std.testing.expectEqual(Verdict.accept, user_type.validate("abc"));
    try std.testing.expectEqual(Verdict.reject, user_type.validate("xyz"));
    try std.testing.expectEqual(@as(usize, 2), probe.calls);

    const regexp_type = Scalar{ .regexp = try types_regex.Regexp.init("^a+$") };
    try std.testing.expectEqual(Verdict.accept, regexp_type.validate("aaa"));
    try std.testing.expectEqual(Verdict.reject, regexp_type.validate("b"));
    try std.testing.expectError(
        error.Unsupported,
        (Scalar{ .regexp = .{ .pattern = "(a)" } }).check("a"),
    );
}

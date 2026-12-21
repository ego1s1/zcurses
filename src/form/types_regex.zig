//! TYPE_REGEXP validation: a small backtracking matcher for the POSIX
//! extended syntax ncurses hands to regcomp(REG_EXTENDED | REG_NOSUB |
//! REG_NEWLINE) in fty_regex.c.
//!
//! Supported: literal bytes, '.', bracket expressions (ranges, negation, a
//! leading ']'), the quantifiers '*', '+', '?', '{n}', '{n,}' and '{n,m}',
//! the anchors '^' and '$', and backslash escapes. A backslash makes the
//! next byte literal; inside brackets it has no special meaning, as in
//! POSIX. Matching follows regexec: the pattern may match anywhere in the
//! buffer unless anchored, and REG_NEWLINE semantics apply, so '.' and
//! negated lists never match a newline while '^' and '$' also match around
//! one. The buffer is a C string, ending at the first NUL.
//!
//! Everything else is refused with error.Unsupported instead of being
//! approximated: grouping and alternation, backreferences, named character
//! classes, collating elements, equivalence classes, and locale collation.
//! Malformed patterns return error.InvalidPattern (an unterminated class, a
//! reversed range, a trailing backslash, a bad brace count, or a quantifier
//! with no operand), matching a regcomp failure. Matching is byte-wise and
//! has no multibyte support.
//!
//! The matcher is exponential in the worst case, so a step budget bounds it;
//! exceeding the budget returns error.MatchLimit instead of hanging.

const std = @import("std");

/// Failures of the regexp field type.
pub const Error = error{
    /// The pattern uses syntax outside the supported subset.
    Unsupported,
    /// The pattern is malformed, as regcomp would refuse it.
    InvalidPattern,
    /// The backtracking step budget ran out.
    MatchLimit,
};

/// The C regexec outcome.
pub const Match = enum { match, no_match };

/// Largest repetition count accepted in a brace interval (glibc RE_DUP_MAX).
const max_repeat: usize = 32767;

/// Backtracking steps one check may take before giving up.
const max_steps = 1_000_000;

/// One regexp field type (C RegExp_Arg). The pattern is borrowed.
pub const Regexp = struct {
    pattern: []const u8,

    /// C regcomp argument check: scan the whole pattern now and report
    /// syntax errors, so a descriptor from init can only fail at match time
    /// on the step budget.
    pub fn init(pattern: []const u8) Error!Regexp {
        var pos: usize = 0;
        while (pos < pattern.len) {
            switch (pattern[pos]) {
                '^', '$' => {
                    pos += 1;
                    continue;
                },
                else => {},
            }
            const atom_end = try scanAtom(pattern, pos);
            const quant = try parseQuantifier(pattern, atom_end);
            if (quant.end != atom_end and quantifierFollows(pattern, quant.end)) {
                return error.InvalidPattern;
            }
            pos = quant.end;
        }
        return .{ .pattern = pattern };
    }

    /// C Check_RegularExpression_Field: regexec over buffer 0. The buffer is
    /// read as a C string and may match anywhere unless the pattern is
    /// anchored.
    pub fn check(self: Regexp, buffer: []const u8) Error!Match {
        const text = buffer[0..(std.mem.indexOfScalar(u8, buffer, 0) orelse buffer.len)];
        var state = State{ .pattern = self.pattern, .text = text };
        var start: usize = 0;
        while (true) : (start += 1) {
            if (try state.matchSeq(0, start) != null) return .match;
            if (start == text.len) break;
        }
        return .no_match;
    }
};

const State = struct {
    pattern: []const u8,
    text: []const u8,
    steps: usize = 0,

    fn tick(self: *State) Error!void {
        self.steps += 1;
        if (self.steps > max_steps) return error.MatchLimit;
    }

    /// Match the pattern sequence starting at `pat` against the text from
    /// `input`, returning the end position on success.
    fn matchSeq(self: *State, pat: usize, input: usize) Error!?usize {
        try self.tick();
        if (pat == self.pattern.len) return input;

        switch (self.pattern[pat]) {
            '^' => {
                // REG_NEWLINE: also after any newline.
                if (!(input == 0 or self.text[input - 1] == '\n')) return null;
                return self.matchSeq(pat + 1, input);
            },
            '$' => {
                // REG_NEWLINE: also before any newline.
                if (!(input == self.text.len or self.text[input] == '\n')) return null;
                return self.matchSeq(pat + 1, input);
            },
            else => {},
        }

        const atom_end = try scanAtom(self.pattern, pat);
        const quant = try parseQuantifier(self.pattern, atom_end);
        if (quant.end != atom_end and quantifierFollows(self.pattern, quant.end)) {
            return error.InvalidPattern;
        }

        // Greedily consume the atom, then give back one repeat at a time.
        var count: usize = 0;
        while (input + count < self.text.len) : (count += 1) {
            if (quant.max != null and count == quant.max.?) break;
            if (!try matchAtom(self.pattern, pat, self.text[input + count])) break;
        }
        if (count < quant.min) return null;
        var k = count;
        while (true) {
            if (try self.matchSeq(quant.end, input + k)) |end| return end;
            if (k == quant.min) break;
            k -= 1;
        }
        return null;
    }
};

/// End of the atom starting at `pos`, validating its syntax.
fn scanAtom(pattern: []const u8, pos: usize) Error!usize {
    return switch (pattern[pos]) {
        '\\' => if (pos + 1 < pattern.len) pos + 2 else error.InvalidPattern,
        '[' => (try matchClass(pattern, pos, 0)).end,
        '*', '+', '?' => error.InvalidPattern,
        '(', ')', '|' => error.Unsupported,
        else => pos + 1,
    };
}

/// Whether one byte of text matches the atom starting at `pos`.
fn matchAtom(pattern: []const u8, pos: usize, ch: u8) Error!bool {
    return switch (pattern[pos]) {
        '\\' => if (pos + 1 < pattern.len) ch == pattern[pos + 1] else error.InvalidPattern,
        '.' => ch != '\n', // REG_NEWLINE
        '[' => (try matchClass(pattern, pos, ch)).matched,
        '*', '+', '?' => error.InvalidPattern,
        '(', ')', '|' => error.Unsupported,
        else => ch == pattern[pos],
    };
}

const Quantifier = struct {
    min: usize = 1,
    max: ?usize = 1,
    end: usize,
};

/// Parse the quantifier after an atom, if any. `end` equals `pos` when the
/// next item is not a quantifier.
fn parseQuantifier(pattern: []const u8, pos: usize) Error!Quantifier {
    if (pos >= pattern.len) return .{ .end = pos };
    return switch (pattern[pos]) {
        '*' => .{ .min = 0, .max = null, .end = pos + 1 },
        '+' => .{ .min = 1, .max = null, .end = pos + 1 },
        '?' => .{ .min = 0, .max = 1, .end = pos + 1 },
        '{' => parseBrace(pattern, pos),
        else => .{ .end = pos },
    };
}

fn parseBrace(pattern: []const u8, start: usize) Error!Quantifier {
    // A brace that does not begin with a digit is an ordinary character.
    if (start + 1 >= pattern.len or !std.ascii.isDigit(pattern[start + 1])) {
        return .{ .end = start };
    }

    var i = start + 1;
    const min = try parseCount(pattern, &i);
    var max: ?usize = min;
    if (i < pattern.len and pattern[i] == ',') {
        i += 1;
        if (i < pattern.len and std.ascii.isDigit(pattern[i])) {
            max = try parseCount(pattern, &i);
        } else {
            max = null;
        }
    }
    if (i >= pattern.len or pattern[i] != '}') return error.InvalidPattern;
    i += 1;
    if (max) |m| {
        if (m < min) return error.InvalidPattern;
    }
    return .{ .min = min, .max = max, .end = i };
}

fn parseCount(pattern: []const u8, index: *usize) Error!usize {
    var value: usize = 0;
    while (index.* < pattern.len and std.ascii.isDigit(pattern[index.*])) : (index.* += 1) {
        const digit = pattern[index.*] - '0';
        if (value > (max_repeat - digit) / 10) return error.InvalidPattern;
        value = value * 10 + digit;
    }
    return value;
}

/// A quantifier right after a quantifier is invalid, as in regcomp.
fn quantifierFollows(pattern: []const u8, pos: usize) bool {
    if (pos >= pattern.len) return false;
    return switch (pattern[pos]) {
        '*', '+', '?' => true,
        '{' => pos + 1 < pattern.len and std.ascii.isDigit(pattern[pos + 1]),
        else => false,
    };
}

const ClassMatch = struct {
    end: usize,
    matched: bool,
};

/// Match one bracket expression starting at `start` and return where it
/// ends. Byte-wise only: no named classes, collating elements or equivalence
/// classes.
fn matchClass(pattern: []const u8, start: usize, ch: u8) Error!ClassMatch {
    var i = start + 1;
    var negated = false;
    if (i < pattern.len and pattern[i] == '^') {
        negated = true;
        i += 1;
    }

    var matched = false;
    var items: usize = 0;
    while (true) {
        if (i >= pattern.len) return error.InvalidPattern;
        // A ']' closes the list unless it is the first item.
        if (pattern[i] == ']' and items > 0) {
            i += 1;
            break;
        }
        items += 1;

        if (pattern[i] == '[' and i + 1 < pattern.len and
            (pattern[i + 1] == ':' or pattern[i + 1] == '.' or pattern[i + 1] == '='))
        {
            return error.Unsupported;
        }

        const first = pattern[i];
        i += 1;
        if (i + 1 < pattern.len and pattern[i] == '-' and pattern[i + 1] != ']') {
            const last = pattern[i + 1];
            if (last == '[' and i + 2 < pattern.len and
                (pattern[i + 2] == ':' or pattern[i + 2] == '.' or pattern[i + 2] == '='))
            {
                return error.Unsupported;
            }
            if (first > last) return error.InvalidPattern;
            if (ch >= first and ch <= last) matched = true;
            i += 2;
        } else if (first == ch) {
            matched = true;
        }
    }

    if (negated) {
        // REG_NEWLINE: a non-matching list never matches a newline.
        matched = !matched and ch != '\n';
    }
    return .{ .end = i, .matched = matched };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectMatch(pattern: []const u8, buffer: []const u8, want: Match) !void {
    const typ = try Regexp.init(pattern);
    try std.testing.expectEqual(want, try typ.check(buffer));
}

test "dot matches one byte except newline and searches the buffer" {
    try expectMatch("b.d", "abcde", .match);
    try expectMatch("b.d", "bxd", .match);
    try expectMatch("b.d", "b\nd", .no_match);
    try expectMatch("^b.d", "abcde", .no_match);
    try expectMatch(".", "", .no_match);
}

test "bracket expressions match ranges, negation and edge literals" {
    try expectMatch("[0-9]{3}-[0-9]{4}", "555-1234", .match);
    try expectMatch("[0-9]{3}-[0-9]{4}", "x555-1234y", .match);
    try expectMatch("[0-9]{3}-[0-9]{4}", "555-123", .no_match);
    try expectMatch("[^a-z]", "A", .match);
    try expectMatch("[^a-z]", "a", .no_match);
    try expectMatch("[^a-z]", "\n", .no_match);
    try expectMatch("[]a]", "]", .match);
    try expectMatch("[]a]", "a", .match);
    try expectMatch("[]a]", "b", .no_match);
    try expectMatch("[a-]", "-", .match);
    try expectMatch("[a-]", "b", .no_match);
    try expectMatch("[\n]", "\n", .match);
}

test "quantifiers match greedily and backtrack" {
    try expectMatch("^ab*c$", "ac", .match);
    try expectMatch("^ab*c$", "abc", .match);
    try expectMatch("^ab*c$", "abbbc", .match);
    try expectMatch("^ab*c$", "ab", .no_match);
    try expectMatch("^ab*c$", "ac ", .no_match);
    try expectMatch("^a+b$", "ab", .match);
    try expectMatch("^a+b$", "aab", .match);
    try expectMatch("^a+b$", "b", .no_match);
    try expectMatch("^colou?r$", "color", .match);
    try expectMatch("^colou?r$", "colour", .match);
    try expectMatch("^colou?r$", "colouur", .no_match);
    try expectMatch("^a{2}$", "aa", .match);
    try expectMatch("^a{2}$", "a", .no_match);
    try expectMatch("^a{2,}$", "aaaa", .match);
    try expectMatch("^a{2,}$", "a", .no_match);
    try expectMatch("^a{2,3}$", "aa", .match);
    try expectMatch("^a{2,3}$", "aaa", .match);
    try expectMatch("^a{2,3}$", "a", .no_match);
    try expectMatch("^a{2,3}$", "aaaa", .no_match);
    // A brace that is not an interval is a literal.
    try expectMatch("a{", "a{", .match);
}

test "anchors follow REG_NEWLINE" {
    try expectMatch("^abc", "abc", .match);
    try expectMatch("^abc", "xabc", .no_match);
    try expectMatch("abc$", "abc", .match);
    try expectMatch("abc$", "abcx", .no_match);
    try expectMatch("^b", "a\nb", .match);
    try expectMatch("^b", "ab", .no_match);
    try expectMatch("b$", "ab\nc", .match);
    try expectMatch("b$", "abc", .no_match);
    try expectMatch("^$", "", .match);
    try expectMatch("^$", "\n", .match);
    try expectMatch("^$", "a", .no_match);
}

test "escapes quote the next byte and the empty pattern matches" {
    try expectMatch("a\\.", "a.b", .match);
    try expectMatch("a\\.", "axb", .no_match);
    try expectMatch("\\\\", "\\", .match);
    try expectMatch("", "abc", .match);
    try expectMatch("abc", "xabcx", .match);
}

test "the buffer is a C string" {
    try expectMatch("abc", "abc\x00def", .match);
    try expectMatch("def", "abc\x00def", .no_match);
    try expectMatch("$", "abc\x00def", .match);
}

test "unsupported syntax is refused instead of approximated" {
    const patterns = [_][]const u8{ "(a)", "a|b", "[[:alpha:]]", "[[.a.]]", "[[=a=]]" };
    for (patterns) |pattern| {
        try std.testing.expectError(error.Unsupported, Regexp.init(pattern));
        try std.testing.expectError(error.Unsupported, (Regexp{ .pattern = pattern }).check("a"));
    }
}

test "malformed patterns are invalid like regcomp failures" {
    const patterns = [_][]const u8{
        "[abc", "a\\", "[z-a]", "a{2,1}", "*a", "a**", "a{1", "a{99999}",
    };
    for (patterns) |pattern| {
        try std.testing.expectError(error.InvalidPattern, Regexp.init(pattern));
    }
}

test "the step budget stops exponential backtracking" {
    const text = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expectError(
        error.MatchLimit,
        (Regexp{ .pattern = "a*a*a*a*a*a*a*a*a*b" }).check(text),
    );
}

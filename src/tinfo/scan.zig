//! Lexical scanner for terminfo source text.
//!
//! Ports the subset of ncurses `ncurses/tinfo/comp_scan.c` needed for
//! terminfo-syntax sources: entry splitting, capability tokenization,
//! dot-commented tokens, and string escape decoding. The scanner works on
//! caller-owned buffers and allocates decoded string values and normalized
//! entry bodies with the provided allocator.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// One terminfo source entry split from a source stream.
pub const RawEntry = struct {
    /// Name field with trailing comma and whitespace removed. Borrows from
    /// the original source buffer.
    names: []const u8,
    /// Capability lines joined by newlines with continuation indentation
    /// removed. Owned by the caller's allocator.
    body: []u8,
    /// One-based source line number of the name line.
    line: usize,
};

/// Iterator that splits terminfo source text into entries.
///
/// Blank lines and lines whose first non-whitespace character is `#` are
/// comments. An entry starts with a name line in column one and continues
/// with indented capability lines until the next name line or EOF.
pub const EntryScanner = struct {
    source: []const u8,
    pos: usize = 0,
    line: usize = 1,

    pub fn init(source: []const u8) EntryScanner {
        return .{ .source = source };
    }

    pub fn next(self: *EntryScanner, allocator: Allocator) !?RawEntry {
        while (self.pos < self.source.len) {
            const line_start = self.pos;
            const line_end = std.mem.indexOfScalarPos(u8, self.source, self.pos, '\n') orelse self.source.len;
            self.pos = if (line_end < self.source.len) line_end + 1 else self.source.len;
            const raw_line = stripCr(self.source[line_start..line_end]);
            const line_number = self.line;
            self.line += 1;

            const trimmed_left = std.mem.trimStart(u8, raw_line, " \t");
            if (trimmed_left.len == 0 or trimmed_left[0] == '#') continue;
            if (raw_line[0] == ' ' or raw_line[0] == '\t') continue;

            const names = std.mem.trimEnd(u8, raw_line, " \t,");
            var body: std.ArrayList(u8) = .empty;
            errdefer body.deinit(allocator);
            var first = true;

            while (self.pos < self.source.len) {
                const next_start = self.pos;
                const next_end = std.mem.indexOfScalarPos(u8, self.source, self.pos, '\n') orelse self.source.len;
                const next_line = stripCr(self.source[next_start..next_end]);
                const next_left = std.mem.trimStart(u8, next_line, " \t");

                if (next_left.len == 0 or next_left[0] == '#') {
                    self.pos = if (next_end < self.source.len) next_end + 1 else self.source.len;
                    self.line += 1;
                    continue;
                }
                if (next_line[0] != ' ' and next_line[0] != '\t') break;

                if (!first) try body.append(allocator, '\n');
                try body.appendSlice(allocator, next_left);
                first = false;
                self.pos = if (next_end < self.source.len) next_end + 1 else self.source.len;
                self.line += 1;
            }

            return .{
                .names = names,
                .body = try body.toOwnedSlice(allocator),
                .line = line_number,
            };
        }
        return null;
    }
};

fn stripCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

/// Capability token kind before table lookup.
pub const TokenKind = enum {
    boolean,
    number,
    string,
    cancelled,
};

/// A capability token from an entry body.
///
/// `string` slices are owned by the tokenizer scratch buffer and remain
/// valid only until the next call to `Tokenizer.next`.
pub const Token = struct {
    kind: TokenKind,
    name: []const u8,
    number: i32 = 0,
    string: []const u8 = &.{},
    /// The token carried an explicit `*` marker (or was classified obsolete
    /// by the parser's capability table).
    obsolete: bool = false,
};

/// Capability tokenizer for one entry body.
///
/// Mirrors `_nc_get_token` and `_nc_trans_string` in terminfo mode. A leading
/// `.` comments out the following token; repeated commas and whitespace are
/// ignored. Both `^X` caret notation and backslash escapes are decoded into
/// raw bytes.
pub const Tokenizer = struct {
    input: []const u8,
    pos: usize = 0,
    scratch: std.ArrayList(u8) = .empty,
    allocator: Allocator,

    pub fn init(input: []const u8, allocator: Allocator) Tokenizer {
        return .{ .input = input, .allocator = allocator };
    }

    pub fn deinit(self: *Tokenizer) void {
        self.scratch.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn next(self: *Tokenizer) !?Token {
        while (true) {
            self.skipSpace();
            if (self.pos >= self.input.len) return null;
            if (self.input[self.pos] == ',') {
                self.pos += 1;
                continue;
            }

            var commented = false;
            if (self.input[self.pos] == '.') {
                commented = true;
                while (self.pos < self.input.len and self.input[self.pos] == '.') self.pos += 1;
                self.skipSpace();
                if (self.pos >= self.input.len) return null;
            }

            const name_start = self.pos;
            while (self.pos < self.input.len and isNameChar(self.input[self.pos])) self.pos += 1;
            if (self.pos == name_start) {
                // Illegal punctuation: skip it and recover at the next token.
                self.pos += 1;
                continue;
            }
            const name = self.input[name_start..self.pos];

            var obsolete = false;
            if (self.pos < self.input.len and self.input[self.pos] == '*') {
                obsolete = true;
                self.pos += 1;
            }
            if (self.pos >= self.input.len) {
                if (obsolete and !commented) {
                    return .{ .kind = .boolean, .name = name, .obsolete = true };
                }
                continue;
            }

            const indicator = self.input[self.pos];
            var token: Token = .{ .kind = .boolean, .name = name, .obsolete = obsolete };
            switch (indicator) {
                ',' => {
                    self.pos += 1;
                    token.kind = .boolean;
                },
                '@' => {
                    self.pos += 1;
                    if (self.pos < self.input.len and self.input[self.pos] == ',') self.pos += 1;
                    token.kind = .cancelled;
                },
                '#' => {
                    self.pos += 1;
                    const digits_start = self.pos;
                    while (self.pos < self.input.len and std.ascii.isAlphanumeric(self.input[self.pos])) self.pos += 1;
                    token.kind = .number;
                    token.number = try parseNumber(self.input[digits_start..self.pos]);
                    if (self.pos < self.input.len and self.input[self.pos] == ',') self.pos += 1;
                },
                '=' => {
                    self.pos += 1;
                    self.scratch.clearRetainingCapacity();
                    try decodeInto(self.allocator, self.input, &self.pos, true, &self.scratch);
                    token.kind = .string;
                    token.string = self.scratch.items;
                },
                else => {
                    // C reports an illegal character and dips into panic
                    // mode until the next separator.
                    self.pos += 1;
                    while (self.pos < self.input.len and self.input[self.pos] != ',' and self.input[self.pos] != '\n') self.pos += 1;
                    continue;
                },
            }

            if (commented) continue;
            return token;
        }
    }

    fn skipSpace(self: *Tokenizer) void {
        while (self.pos < self.input.len and isWhite(self.input[self.pos])) self.pos += 1;
    }
};

fn isWhite(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r';
}

fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn parseNumber(digits: []const u8) !i32 {
    if (digits.len == 0) return 0;
    var base: u32 = 10;
    var start: usize = 0;
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
        base = 16;
        start = 2;
    } else if (digits.len > 1 and digits[0] == '0') {
        base = 8;
        start = 1;
    }

    var value: i64 = 0;
    for (digits[start..]) |ch| {
        const digit: u32 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => break,
        };
        if (digit >= base) break;
        value = value * base + digit;
        if (value > std.math.maxInt(i32)) {
            value = std.math.maxInt(i32);
        }
    }
    return @intCast(value);
}

/// Decode terminfo string escapes in `raw` into newly allocated bytes.
///
/// `raw` is the complete value without its terminating comma. The returned
/// slice is owned by the caller's allocator.
pub fn decodeString(allocator: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    try decodeInto(allocator, raw, &pos, false, &out);
    return try out.toOwnedSlice(allocator);
}

/// Decode escapes from `input` starting at `pos`, appending bytes to `out`.
/// When `stop_at_comma` is true an unescaped comma terminates the value and
/// is consumed.
pub fn decodeInto(
    allocator: Allocator,
    input: []const u8,
    pos: *usize,
    stop_at_comma: bool,
    out: *std.ArrayList(u8),
) !void {
    var last_ch: u8 = 0;

    while (pos.* < input.len) {
        const c = input[pos.*];
        if (stop_at_comma and c == ',') {
            pos.* += 1;
            break;
        }

        if (c == '^' and last_ch != '%') {
            pos.* += 1;
            if (pos.* >= input.len) return error.TruncatedEscape;
            const next = input[pos.*];
            pos.* += 1;
            const byte: u8 = if (next == '?') 0x7f else blk: {
                const masked = next & 0x1f;
                break :blk if (masked == 0) 0x80 else masked;
            };
            try out.append(allocator, byte);
            last_ch = byte;
        } else if (c == '\\') {
            pos.* += 1;
            if (pos.* >= input.len) return error.TruncatedEscape;
            const escape = input[pos.*];
            pos.* += 1;

            if (escape >= '0' and escape <= '7') {
                var number: u32 = escape - '0';
                var count: usize = 0;
                while (count < 2 and pos.* < input.len) : (count += 1) {
                    const digit = input[pos.*];
                    if (digit >= '0' and digit <= '7') {
                        number = number * 8 + (digit - '0');
                        pos.* += 1;
                    } else if (digit >= '8' and digit <= '9') {
                        // terminfo mode allows a non-octal digit in the
                        // sequence, matching comp_scan.c.
                        number = number * 8 + (digit - '0');
                        pos.* += 1;
                    } else {
                        break;
                    }
                }
                var byte: u8 = @truncate(number);
                if (byte == 0) byte = 0o200;
                try out.append(allocator, byte);
                last_ch = byte;
            } else {
                const decoded: ?u8 = switch (escape) {
                    'E' => '\x1b',
                    'n' => '\n',
                    'r' => '\r',
                    'b' => 0x08,
                    'f' => 0x0c,
                    't' => '\t',
                    '\\' => '\\',
                    '^' => '^',
                    ',' => ',',
                    '\n' => null,
                    else => switch (escape) {
                        'a' => 0x07,
                        'e' => '\x1b',
                        'l' => '\n',
                        's' => ' ',
                        ':' => ':',
                        else => escape,
                    },
                };
                if (decoded) |byte| {
                    try out.append(allocator, byte);
                    last_ch = byte;
                }
            }
        } else if (c == '\n') {
            // Newlines embedded in terminfo strings are ignored.
            pos.* += 1;
        } else {
            try out.append(allocator, c);
            last_ch = c;
            pos.* += 1;
        }
    }
}

const testing = std.testing;

test "scanner splits entries and skips comments and blank lines" {
    const source =
        "# header comment\n" ++
        "\n" ++
        "first|first terminal,\n" ++
        "\tam, cols#80,\n" ++
        "\tcup=\\E[%i%p1%d;%p2%dH,\n" ++
        "\n" ++
        "# between entries\n" ++
        "second|second terminal,\n" ++
        "\tbel=^G, use=first,\n";

    var scanner = EntryScanner.init(source);
    const first = (try scanner.next(testing.allocator)) orelse return error.MissingEntry;
    defer testing.allocator.free(first.body);
    try testing.expectEqualStrings("first|first terminal", first.names);
    try testing.expectEqual(@as(usize, 3), first.line);
    try testing.expectEqualStrings(
        "am, cols#80,\ncup=\\E[%i%p1%d;%p2%dH,",
        first.body,
    );

    const second = (try scanner.next(testing.allocator)) orelse return error.MissingEntry;
    defer testing.allocator.free(second.body);
    try testing.expectEqualStrings("second|second terminal", second.names);
    try testing.expectEqualStrings("bel=^G, use=first,", second.body);

    try testing.expect((try scanner.next(testing.allocator)) == null);
}

test "tokenizer classifies capabilities and decodes escapes" {
    const body =
        "am, cols#80, colors#0x100, cup=\\E[%i%p1%d;%p2%dH, it@, " ++
        ".kbs=^H, bel=^G, ncv#3, obsolete*, weird=\\0\\177\\,\\s\\^\\e\\n,";
    var tok = Tokenizer.init(body, testing.allocator);
    defer tok.deinit();

    const t1 = (try tok.next()).?;
    try testing.expectEqual(TokenKind.boolean, t1.kind);
    try testing.expectEqualStrings("am", t1.name);

    const t2 = (try tok.next()).?;
    try testing.expectEqual(TokenKind.number, t2.kind);
    try testing.expectEqualStrings("cols", t2.name);
    try testing.expectEqual(@as(i32, 80), t2.number);

    const t3 = (try tok.next()).?;
    try testing.expectEqual(TokenKind.number, t3.kind);
    try testing.expectEqual(@as(i32, 256), t3.number);

    const t4 = (try tok.next()).?;
    try testing.expectEqual(TokenKind.string, t4.kind);
    try testing.expectEqualStrings("cup", t4.name);
    try testing.expectEqualStrings("\x1b[%i%p1%d;%p2%dH", t4.string);

    const t5 = (try tok.next()).?;
    try testing.expectEqual(TokenKind.cancelled, t5.kind);
    try testing.expectEqualStrings("it", t5.name);

    // .kbs=^H is commented out.
    const t6 = (try tok.next()).?;
    try testing.expectEqualStrings("bel", t6.name);
    try testing.expectEqualStrings("\x07", t6.string);

    const t7 = (try tok.next()).?;
    try testing.expectEqual(@as(i32, 3), t7.number);

    const t8 = (try tok.next()).?;
    try testing.expectEqual(TokenKind.boolean, t8.kind);
    try testing.expect(t8.obsolete);
    try testing.expectEqualStrings("obsolete", t8.name);

    const t9 = (try tok.next()).?;
    try testing.expectEqualStrings("weird", t9.name);
    try testing.expectEqualStrings("\x80\x7f, ^\x1b\n", t9.string);

    try testing.expect((try tok.next()) == null);
}

test "decodeString handles caret, octal and multi-line values" {
    const decoded = try decodeString(testing.allocator, "a^^b^?c^@d\\101\\0\\q%^x\nignored");
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings("a\x1eb\x7fc\x80dA\x80q%^xignored", decoded);
}

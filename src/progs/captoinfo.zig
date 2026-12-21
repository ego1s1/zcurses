//! Termcap to terminfo source converter (`captoinfo`).
//!
//! Ports the conversion path of ncurses 6.4 `ncurses/tinfo/captoinfo.c`
//! (`_nc_captoinfo`), the termcap tokenizer from `comp_scan.c`
//! (`_nc_get_token`/`_nc_trans_string`), and the terminfo source output of
//! `progs/dump_entry.c` with `_nc_tic_expand` from `comp_expand.c`, at the
//! behavior level the rewrite plan requires:
//!
//! - colon separated termcap entries with two-letter capability names
//! - names mapped to terminfo capabilities through the merged `Caps` table
//! - `cm` cursor addressing converted to parameterized `cup`
//! - boolean, numeric and string values plus `@` cancelled markers
//! - terminfo source output in capability-index order
//!
//! `convert` is the testable core over `std.Io.Reader` and `std.Io.Writer`;
//! `main` is the thin CLI wrapper that integration can later wire as an
//! executable. The hashed Berkeley DB backend and the termcap source database
//! parser are dropped by design per the PR-019 plan decision; this converter
//! only translates text that is already in hand.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tt = @import("../tinfo/termtype.zig");
const shim = @import("../tinfo/termcap_shim.zig");

/// Largest termcap input accepted, matching the tic source limit.
pub const MAX_INPUT_SIZE = 64 << 20;

/// `MAX_USES` from ncurses `include/term_entry.h`.
pub const max_uses = 32;

/// Capability lines are indented to this column, like `dump_entry.c`.
const indent = 8;

/// `MIN_TC_FIXUPS` from ncurses `curses.priv.h`.
const min_tc_fixups = 4;

pub const Options = struct {
    /// Wrap capability lines at this column; 0 disables wrapping.
    width: usize = 60,
    /// Receives conversion warnings; null discards them.
    log: ?*std.Io.Writer = null,
};

pub const Stats = struct {
    entries: usize = 0,
    caps: usize = 0,
    uses: usize = 0,
};

pub const ConvertError = error{
    /// The entry has no usable name field.
    InvalidEntry,
    /// A string value ends inside a backslash or caret escape.
    InvalidEscape,
    /// More than `max_uses` `tc=` references in one entry.
    TooManyUses,
    /// The input is larger than `MAX_INPUT_SIZE`.
    InputTooLarge,
    /// The reader failed.
    ReadFailed,
} || Allocator.Error || std.Io.Writer.Error;

/// One converted termcap entry.
///
/// `term.names` borrows from the input text; string values and `uses` are
/// owned by `allocator` and released by `deinit`.
pub const Entry = struct {
    term: tt.Termtype,
    uses: []const []const u8,
    allocator: Allocator,

    pub fn deinit(self: *Entry) void {
        for (self.uses) |use_name| self.allocator.free(use_name);
        if (self.uses.len > 0) self.allocator.free(self.uses);
        for (self.term.strings) |value| {
            switch (value) {
                .value => |bytes| self.allocator.free(bytes),
                else => {},
            }
        }
        self.* = undefined;
    }
};

/// Convert every termcap entry in `reader` to terminfo source on `writer`.
///
/// The input is consumed completely; temporary storage is an arena over
/// `allocator`, so nothing leaks after the call.
pub fn convert(
    allocator: Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    options: Options,
) ConvertError!Stats {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const input = reader.allocRemaining(arena, .limited(MAX_INPUT_SIZE)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.InputTooLarge,
        error.ReadFailed => return error.ReadFailed,
    };

    var stats: Stats = .{};
    var entries: EntryIterator = .{ .input = input };
    while (true) {
        const text = try entries.next(arena) orelse break;
        var entry = try parseEntry(arena, text, options);
        try dumpEntry(arena, writer, &entry, options);
        stats.entries += 1;
        stats.uses += entry.uses.len;
        stats.caps += countCaps(&entry.term);
    }
    return stats;
}

/// Convert one termcap entry (continuations allowed) to terminfo source.
pub fn convertEntry(
    allocator: Allocator,
    text: []const u8,
    writer: *std.Io.Writer,
    options: Options,
) ConvertError!void {
    var entry = try parseEntry(allocator, text, options);
    defer entry.deinit();
    try dumpEntry(allocator, writer, &entry, options);
}

fn countCaps(term: *const tt.Termtype) usize {
    var count: usize = 0;
    for (term.booleans) |value| {
        if (value == .on or value == .cancelled) count += 1;
    }
    for (term.numbers) |value| {
        if (value != tt.ABSENT_NUMERIC) count += 1;
    }
    for (term.strings) |value| {
        if (std.meta.activeTag(value) != .absent) count += 1;
    }
    return count;
}

/// Join backslash-continued lines into logical termcap entries and skip
/// blank and comment lines between them.
const EntryIterator = struct {
    input: []const u8,
    pos: usize = 0,

    fn lineEnd(self: *EntryIterator) usize {
        return std.mem.indexOfScalarPos(u8, self.input, self.pos, '\n') orelse self.input.len;
    }

    fn advance(self: *EntryIterator, end: usize) void {
        self.pos = if (end < self.input.len) end + 1 else end;
    }

    fn next(self: *EntryIterator, allocator: Allocator) Allocator.Error!?[]u8 {
        while (self.pos < self.input.len) {
            const end = self.lineEnd();
            const line = stripCr(self.input[self.pos..end]);
            if (line.len == 0 or line[0] == '#') {
                self.advance(end);
                continue;
            }
            break;
        }
        if (self.pos >= self.input.len) return null;

        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(allocator);
        while (self.pos < self.input.len) {
            const end = self.lineEnd();
            var line = stripCr(self.input[self.pos..end]);
            self.advance(end);

            var trailing: usize = 0;
            while (trailing < line.len and line[line.len - 1 - trailing] == '\\') trailing += 1;
            const continued = trailing % 2 == 1;
            if (continued) line = line[0 .. line.len - 1];
            try joined.appendSlice(allocator, line);
            if (!continued) break;
            // eat_escaped_newline skips whitespace after the continuation
            while (self.pos < self.input.len and
                (self.input[self.pos] == ' ' or self.input[self.pos] == '\t'))
            {
                self.pos += 1;
            }
        }
        return try joined.toOwnedSlice(allocator);
    }
};

fn stripCr(line: []const u8) []const u8 {
    return if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
}

/// Split the next `:` separated capability token, honoring `\x` and `^x`
/// escapes exactly where the C string scanner consumes them.
fn nextToken(text: []const u8, index: *usize) ?[]const u8 {
    var start = index.*;
    while (start < text.len and (text[start] == ':' or std.ascii.isWhitespace(text[start]))) {
        start += 1;
    }
    if (start >= text.len) {
        index.* = text.len;
        return null;
    }
    var i = start;
    var previous: u8 = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '\\' and i + 1 < text.len) {
            previous = text[i + 1];
            i += 2;
            continue;
        }
        if (ch == '^' and previous != '%' and i + 1 < text.len) {
            previous = 0;
            i += 2;
            continue;
        }
        if (ch == ':') break;
        previous = ch;
        i += 1;
    }
    index.* = if (i < text.len) i + 1 else i;
    return text[start..i];
}

/// Port of the termcap branch of `_nc_trans_string` with `_nc_strict_bsd`
/// off (the tic default): decode `\E`, octal escapes, `^X` and the
/// non-strict aliases into raw bytes.
fn decodeString(allocator: Allocator, raw: []const u8) ConvertError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    var last_ch: u8 = 0;
    while (i < raw.len) {
        var c = raw[i];
        i += 1;
        if (c == '^' and last_ch != '%') {
            if (i >= raw.len) return error.InvalidEscape;
            c = raw[i];
            i += 1;
            c &= 0x1f;
            if (c == 0) c = 128;
        } else if (c == '\\') {
            if (i >= raw.len) return error.InvalidEscape;
            c = raw[i];
            i += 1;
            if (isOctal(c)) {
                var number: u32 = c - '0';
                var extra: usize = 0;
                while (extra < 2) : (extra += 1) {
                    if (i >= raw.len) break;
                    const next = raw[i];
                    if (!isOctal(next) and !isDigit(next)) break;
                    number = number * 8 + (next - '0');
                    i += 1;
                }
                c = @truncate(number);
                if (c == 0) c = 0o200;
            } else {
                c = switch (c) {
                    'E' => 0x1b,
                    'n' => '\n',
                    'r' => '\r',
                    'b' => 0x08,
                    'f' => 0x0c,
                    't' => '\t',
                    '\\' => '\\',
                    '^' => '^',
                    ',' => ',',
                    'a' => 0x07,
                    'e' => 0x1b,
                    'l' => '\n',
                    's' => ' ',
                    ':' => ':',
                    else => c,
                };
            }
        }
        try out.append(allocator, c);
        last_ch = c;
    }
    return out.toOwnedSlice(allocator);
}

/// Parse one joined termcap entry into a compiled-shaped `Termtype`.
pub fn parseEntry(allocator: Allocator, text: []const u8, options: Options) ConvertError!Entry {
    const names_end = std.mem.indexOfScalar(u8, text, ':') orelse text.len;
    var names = std.mem.trim(u8, text[0..names_end], " \t\r");
    // parse_entry.c strips a leading two-character termcap name ("d0|").
    if (names.len >= 3 and isGraph(names[0]) and isGraph(names[1]) and
        names[0] != '|' and names[1] != '|' and names[2] == '|')
    {
        names = names[3..];
    }
    if (names.len == 0) return error.InvalidEntry;

    var term: tt.Termtype = .{ .names = names };
    var uses: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (uses.items) |use_name| allocator.free(use_name);
        uses.deinit(allocator);
    }
    errdefer {
        for (term.strings) |value| {
            switch (value) {
                .value => |bytes| allocator.free(bytes),
                else => {},
            }
        }
    }

    const map = shim.standardMap();
    var index: usize = if (names_end < text.len) names_end + 1 else text.len;
    while (nextToken(text, &index)) |token| {
        if (token.len == 0) continue;
        // ".." marks a commented-out capability in termcap source.
        if (std.mem.startsWith(u8, token, "..")) continue;

        var name_end: usize = 0;
        while (name_end < token.len and token[name_end] != '#' and
            token[name_end] != '=' and token[name_end] != '@')
        {
            name_end += 1;
        }
        const name = std.mem.trimEnd(u8, token[0..name_end], " \t");
        if (name.len == 0) continue;
        const marker: u8 = if (name_end < token.len) token[name_end] else 0;

        if (marker == '=' and
            (std.mem.eql(u8, name, "tc") or std.mem.eql(u8, name, "use")))
        {
            if (uses.items.len >= max_uses) return error.TooManyUses;
            const value = try decodeString(allocator, token[name_end + 1 ..]);
            if (value.len == 0) {
                allocator.free(value);
                continue;
            }
            errdefer allocator.free(value);
            try uses.append(allocator, value);
            continue;
        }

        // Special cases from parse_entry.c where a code is shared by caps of
        // different types: "ma" and "MT".
        const binding: ?shim.Binding = switch (marker) {
            '#', '@' => if (std.mem.eql(u8, name, "ma"))
                shim.lookupTypedIn(map, name, .number)
            else
                shim.lookupIn(map, name),
            '=' => if (std.mem.eql(u8, name, "MT"))
                shim.lookupTypedIn(map, name, .string)
            else
                shim.lookupIn(map, name),
            else => shim.lookupIn(map, name),
        };
        const cap = binding orelse {
            warn(options, "unknown capability '{s}'\n", .{name});
            continue;
        };
        if (isObsoleteName(cap.name)) continue;

        switch (marker) {
            '@' => cancelCap(allocator, &term, cap),
            0 => switch (cap.kind) {
                .boolean => term.booleans[cap.index] = .on,
                // ncurses treats a string capability without '=' as an
                // empty string.
                .string => putString(allocator, &term, cap.index, .{ .value = try allocator.dupe(u8, "") }),
                .number => warn(options, "wrong type for '{s}'\n", .{name}),
            },
            '#' => {
                if (cap.kind != .number) {
                    warn(options, "wrong type for '{s}'\n", .{name});
                    continue;
                }
                const value = parseNumber(token[name_end + 1 ..]) orelse {
                    warn(options, "missing value for '{s}'\n", .{name});
                    continue;
                };
                term.numbers[cap.index] = value;
            },
            '=' => {
                if (cap.kind != .string) {
                    warn(options, "wrong type for '{s}'\n", .{name});
                    continue;
                }
                const decoded = try decodeString(allocator, token[name_end + 1 ..]);
                defer allocator.free(decoded);
                const converted = try convertString(allocator, decoded, cap.parameterized);
                putString(allocator, &term, cap.index, .{ .value = converted });
            },
            else => {},
        }
    }

    return .{
        .term = term,
        .uses = try uses.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

fn putString(allocator: Allocator, term: *tt.Termtype, index: u16, value: tt.String) void {
    if (term.strings[index].bytes()) |old| allocator.free(old);
    term.strings[index] = value;
}

fn cancelCap(allocator: Allocator, term: *tt.Termtype, cap: shim.Binding) void {
    switch (cap.kind) {
        .boolean => term.booleans[cap.index] = tt.CANCELLED_BOOLEAN,
        .number => term.numbers[cap.index] = tt.CANCELLED_NUMERIC,
        .string => {
            if (term.strings[cap.index].bytes()) |old| allocator.free(old);
            term.strings[cap.index] = tt.CANCELLED_STRING;
        },
    }
}

/// Minimal `strtol(text, 0)`: sign, then decimal, `0x` hex or leading-zero
/// octal, saturating at the i32 limits like tic's value clamp.
fn parseNumber(text: []const u8) ?i32 {
    var i: usize = 0;
    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    var negative = false;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) {
        negative = text[i] == '-';
        i += 1;
    }
    var base: u32 = 10;
    if (i + 1 < text.len and text[i] == '0' and (text[i + 1] == 'x' or text[i + 1] == 'X')) {
        base = 16;
        i += 2;
    } else if (i < text.len and text[i] == '0') {
        base = 8;
    }
    var value: i64 = 0;
    var digits: usize = 0;
    const wide_base: i64 = base;
    while (i < text.len) : (i += 1) {
        const digit: i64 = switch (text[i]) {
            '0'...'9' => text[i] - '0',
            'a'...'f' => text[i] - 'a' + 10,
            'A'...'F' => text[i] - 'A' + 10,
            else => break,
        };
        if (digit >= wide_base) break;
        value = value *| wide_base +| digit;
        digits += 1;
    }
    if (digits == 0) return null;
    if (negative) value = -value;
    return @intCast(std.math.clamp(value, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Port of `_nc_captoinfo`: translate one termcap string value.
fn convertString(allocator: Allocator, input: []const u8, parameterized: i8) ConvertError![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var state: ConvertState = .{ .out = &out.writer };
    try state.convert(input, parameterized);
    return out.toOwnedSlice();
}

/// State of one `_nc_captoinfo` call: the on-stack parameter and the
/// push-down stack that models terminfo's parameter stack.
const ConvertState = struct {
    out: *std.Io.Writer,
    stack: [max_push]i32 = undefined,
    stack_ptr: usize = 0,
    on_stack: i32 = 0,
    seen_m: bool = false,
    seen_n: bool = false,
    seen_r: bool = false,
    param: i32 = 1,

    const max_push = 16;

    fn write(self: *ConvertState, bytes: []const u8) std.Io.Writer.Error!void {
        try self.out.writeAll(bytes);
    }

    fn writeByte(self: *ConvertState, byte: u8) std.Io.Writer.Error!void {
        try self.out.writeByte(byte);
    }

    fn push(self: *ConvertState) void {
        if (self.stack_ptr >= max_push) return;
        self.stack[self.stack_ptr] = self.on_stack;
        self.stack_ptr += 1;
    }

    fn pop(self: *ConvertState) void {
        if (self.stack_ptr == 0) {
            if (self.on_stack != 0) self.on_stack = 0;
        } else {
            self.stack_ptr -= 1;
            self.on_stack = self.stack[self.stack_ptr];
        }
        self.param += 1;
    }

    fn getParm(self: *ConvertState, parm_in: i32, count_in: usize) std.Io.Writer.Error!void {
        var parm = parm_in;
        if (self.seen_r) {
            if (parm == 1) {
                parm = 2;
            } else if (parm == 2) {
                parm = 1;
            }
        }
        var nn: usize = 0;
        while (nn < count_in) : (nn += 1) {
            try self.write("%p");
            try self.writeByte(parmDigit(parm));
        }
        if (self.on_stack == parm) {
            if (count_in > 1) {
                try self.write("%Pa");
                var n = count_in;
                while (n > 0) : (n -= 1) try self.write("%ga");
            }
            return;
        }
        if (self.on_stack != 0) self.push();
        self.on_stack = parm;
        if (self.seen_n and parm < 3) try self.write("%{96}%^");
        if (self.seen_m and parm < 3) try self.write("%{127}%^");
    }

    fn writeDecimal(self: *ConvertState, value: u8) std.Io.Writer.Error!void {
        var digits: [3]u8 = undefined;
        var len: usize = 0;
        var v = value;
        while (v != 0) {
            digits[len] = '0' + v % 10;
            len += 1;
            v /= 10;
        }
        if (len == 0) {
            digits[0] = '0';
            len = 1;
        }
        while (len > 0) {
            len -= 1;
            try self.writeByte(digits[len]);
        }
    }

    /// Port of `cvtchar`: translate one character (or escape) to a terminfo
    /// push and return how many input bytes it consumed.
    fn cvtChar(self: *ConvertState, s: []const u8) std.Io.Writer.Error!usize {
        var c: u8 = 0;
        var len: usize = 0;
        switch (at(s, 0)) {
            '\\' => {
                const ch = at(s, 1);
                switch (ch) {
                    '\'', '$', '\\', '%' => {
                        c = ch;
                        len = 2;
                    },
                    0 => {
                        c = '\\';
                        len = 1;
                    },
                    '0'...'3' => {
                        len = 1;
                        var i: usize = 1;
                        while (isDigit(at(s, i))) {
                            c = 8 *% c +% (at(s, i) - '0');
                            i += 1;
                            len += 1;
                        }
                    },
                    else => {
                        c = ch;
                        len = if (ch != 0) 2 else 1;
                    },
                }
            },
            '^' => {
                len = 2;
                const ch = at(s, 1);
                if (ch == '?') {
                    c = 127;
                } else if (ch == 0) {
                    len = 1;
                } else {
                    c = ch & 0x1f;
                }
            },
            else => {
                c = at(s, 0);
                len = if (c != 0) 1 else 0;
            },
        }
        if (isGraph(c) and c != ',' and c != '\'' and c != '\\' and c != ':') {
            try self.write("%'");
            try self.writeByte(c);
            try self.writeByte('\'');
        } else if (c != 0) {
            try self.write("%{");
            try self.writeDecimal(c);
            try self.writeByte('}');
        }
        return len;
    }

    fn convert02(self: *ConvertState) std.Io.Writer.Error!void {
        try self.getParm(self.param, 1);
        try self.write("%2d");
        self.pop();
    }

    fn convert03(self: *ConvertState) std.Io.Writer.Error!void {
        try self.getParm(self.param, 1);
        try self.write("%3d");
        self.pop();
    }

    fn invalid(self: *ConvertState, directive: u8) std.Io.Writer.Error!void {
        try self.writeByte('%');
        try self.writeByte(directive);
    }

    fn convert(self: *ConvertState, input: []const u8, parameterized: i8) std.Io.Writer.Error!void {
        var i: usize = 0;
        var cap_start: ?usize = null;
        if (parameterized >= 0 and input.len > 0 and isDigit(input[0])) {
            cap_start = 0;
            while (i < input.len) : (i += 1) {
                if (!(isDigit(input[i]) or input[i] == '*' or input[i] == '.')) break;
            }
        }
        while (i < input.len) {
            const ch = input[i];
            i += 1;
            if (ch != '%') {
                try self.writeByte(ch);
                continue;
            }
            if (parameterized < 1) {
                try self.writeByte('%');
                continue;
            }
            if (i >= input.len) {
                try self.writeByte('%');
                break;
            }
            const directive = input[i];
            i += 1;
            switch (directive) {
                '%' => try self.write("%%"),
                'r' => self.seen_r = true,
                'm' => self.seen_m = true,
                'n' => self.seen_n = true,
                'i' => try self.write("%i"),
                '6', 'B' => {
                    try self.getParm(self.param, 1);
                    try self.write("%{10}%/%{16}%*");
                    try self.getParm(self.param, 1);
                    try self.write("%{10}%m%+");
                },
                '8', 'D' => {
                    try self.getParm(self.param, 2);
                    try self.write("%{2}%*%-");
                },
                '>' => {
                    if (i + 1 < input.len) {
                        try self.getParm(self.param, 2);
                        try self.write("%?");
                        i += try self.cvtChar(input[i..]);
                        try self.write("%>%t");
                        i += try self.cvtChar(input[i..]);
                        try self.write("%+%;");
                    } else {
                        try self.write("%>");
                    }
                },
                'a' => {
                    var handled = false;
                    if (i + 2 < input.len and
                        (input[i] == '=' or input[i] == '+' or input[i] == '-' or
                            input[i] == '*' or input[i] == '/') and
                        (input[i + 1] == 'p' or input[i + 1] == 'c'))
                    {
                        var consumed: usize = 2;
                        if (input[i] != '=') try self.getParm(self.param, 1);
                        if (input[i + 1] == 'p') {
                            const target = self.param + @as(i32, input[i + 2]) - '@';
                            try self.getParm(target, 1);
                            if (self.param != self.on_stack) {
                                self.pop();
                                self.param -= 1;
                            }
                            consumed += 1;
                        } else {
                            consumed += try self.cvtChar(input[i + 2 ..]);
                        }
                        switch (input[i]) {
                            '+' => try self.write("%+"),
                            '-' => try self.write("%-"),
                            '*' => try self.write("%*"),
                            '/' => try self.write("%/"),
                            '=' => {
                                if (self.seen_r) {
                                    self.on_stack = if (self.param == 1)
                                        2
                                    else if (self.param == 2)
                                        1
                                    else
                                        self.param;
                                } else {
                                    self.on_stack = self.param;
                                }
                            },
                            else => unreachable,
                        }
                        i += consumed;
                        handled = true;
                    }
                    if (!handled) {
                        try self.getParm(self.param, 1);
                        i += try self.cvtChar(input[i..]);
                        try self.write("%+");
                    }
                },
                '+' => {
                    try self.getParm(self.param, 1);
                    i += try self.cvtChar(input[i..]);
                    try self.write("%+%c");
                    self.pop();
                },
                's' => {
                    try self.getParm(self.param, 1);
                    try self.write("%s");
                    self.pop();
                },
                '-' => {
                    i += try self.cvtChar(input[i..]);
                    try self.getParm(self.param, 1);
                    try self.write("%-%c");
                    self.pop();
                },
                '.' => {
                    try self.getParm(self.param, 1);
                    try self.write("%c");
                    self.pop();
                },
                '0' => {
                    if (i < input.len and input[i] == '3') {
                        i += 1;
                        try self.convert03();
                    } else if (i < input.len and input[i] == '2') {
                        i += 1;
                        try self.convert02();
                    } else {
                        try self.invalid(directive);
                    }
                },
                '2' => try self.convert02(),
                '3' => try self.convert03(),
                'd' => {
                    try self.getParm(self.param, 1);
                    try self.write("%d");
                    self.pop();
                },
                'f' => self.param += 1,
                'b' => self.param -= 1,
                '\\' => try self.write("%\\"),
                else => try self.invalid(directive),
            }
        }

        // Leading padding becomes trailing mandatory padding.
        if (cap_start) |start| {
            try self.write("$<");
            var j = start;
            while (j < input.len) : (j += 1) {
                if (!(isDigit(input[j]) or input[j] == '*' or input[j] == '.')) break;
                try self.writeByte(input[j]);
            }
            try self.write("/>");
        }
    }
};

fn parmDigit(parm: i32) u8 {
    const value: u32 = @bitCast(parm);
    return @truncate(value +% '0');
}

fn at(s: []const u8, index: usize) u8 {
    return if (index < s.len) s[index] else 0;
}

/// Write one entry as terminfo source, capabilities in table order.
pub fn dumpEntry(
    allocator: Allocator,
    writer: *std.Io.Writer,
    entry: *const Entry,
    options: Options,
) ConvertError!void {
    try writer.writeAll(entry.term.names);
    try writer.writeAll(",\n");

    var state: LineState = .{ .width = options.width };

    for (0..tt.BOOLCOUNT) |slot| {
        const value = entry.term.booleans[slot];
        if (value == .off or value == .absent) continue;
        const name = shim.capName(.boolean, @intCast(slot)) orelse continue;
        if (isObsoleteName(name)) continue;
        if (value == .on) {
            try state.begin(writer, name.len);
            try writer.writeAll(name);
            try state.end(writer, name.len);
        } else {
            var buffer: [64]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{s}@", .{name}) catch continue;
            try state.begin(writer, text.len);
            try writer.writeAll(text);
            try state.end(writer, text.len);
        }
    }
    try state.forceWrap(writer);

    for (0..tt.NUMCOUNT) |slot| {
        const value = entry.term.numbers[slot];
        if (value == tt.ABSENT_NUMERIC) continue;
        const name = shim.capName(.number, @intCast(slot)) orelse continue;
        if (isObsoleteName(name)) continue;
        var buffer: [64]u8 = undefined;
        // dump_entry.c prints '@' for any negative number.
        const text = if (value < 0)
            std.fmt.bufPrint(&buffer, "{s}@", .{name}) catch continue
        else
            std.fmt.bufPrint(&buffer, "{s}#{d}", .{ name, value }) catch continue;
        try state.begin(writer, text.len);
        try writer.writeAll(text);
        try state.end(writer, text.len);
    }
    try state.forceWrap(writer);

    for (0..tt.STRCOUNT) |slot| {
        const value = entry.term.strings[slot];
        const name = shim.capName(.string, @intCast(slot)) orelse continue;
        if (isObsoleteName(name)) continue;
        switch (value) {
            .absent => continue,
            .cancelled => {
                var buffer: [64]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "{s}@", .{name}) catch continue;
                try state.begin(writer, text.len);
                try writer.writeAll(text);
                try state.end(writer, text.len);
            },
            .value => |bytes| {
                const expanded = try expandString(allocator, bytes);
                defer allocator.free(expanded);
                const text_len = name.len + 1 + expanded.len;
                try state.begin(writer, text_len);
                try writer.writeAll(name);
                try writer.writeByte('=');
                try writer.writeAll(expanded);
                try state.end(writer, text_len);
            },
        }
    }

    for (entry.uses) |use_name| {
        var buffer: [tt.MAX_NAME_SIZE + 8]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "use={s}", .{use_name}) catch continue;
        try state.begin(writer, text.len);
        try writer.writeAll(text);
        try state.end(writer, text.len);
    }

    if (state.started) try writer.writeByte('\n');
}

fn isObsoleteName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "OT");
}

const LineState = struct {
    width: usize,
    column: usize = 0,
    started: bool = false,

    fn begin(self: *LineState, writer: *std.Io.Writer, text_len: usize) std.Io.Writer.Error!void {
        if (!self.started) {
            try writer.writeByte('\t');
            self.column = indent;
            self.started = true;
        } else if (self.width > 0 and self.column + 1 + text_len + 1 > self.width) {
            try writer.writeByte('\n');
            try writer.writeByte('\t');
            self.column = indent;
        } else {
            try writer.writeByte(' ');
            self.column += 1;
        }
    }

    fn end(self: *LineState, writer: *std.Io.Writer, text_len: usize) std.Io.Writer.Error!void {
        try writer.writeByte(',');
        self.column += text_len + 1;
    }

    /// Section break: dump_entry.c starts booleans, numbers and strings on
    /// separate lines.
    fn forceWrap(self: *LineState, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.started and self.column > indent) {
            try writer.writeByte('\n');
            self.column = 0;
            self.started = false;
        }
    }
};

/// Port of `_nc_tic_expand(src, TRUE, 0)`: encode raw capability bytes as
/// terminfo source, including the short-string `^X` rewrite.
fn expandString(allocator: Allocator, src: []const u8) Allocator.Error![]u8 {
    const Fixup = struct { ch: u8, offset: usize };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var fixups: [32]Fixup = undefined;
    var octal_count: usize = 0;

    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '%' and isRealPrint(at(src, i + 1))) {
            try out.append(allocator, '%');
            i += 1;
            if (i < src.len and src[i] == ',') try out.append(allocator, '\\');
            try out.append(allocator, src[i]);
            i += 1;
        } else if (ch == 128) {
            try out.appendSlice(allocator, "\\0");
            i += 1;
        } else if (ch == 0x1b) {
            try out.appendSlice(allocator, "\\E");
            i += 1;
        } else if (ch == '\\' and (i == 0 or src[i - 1] != '^')) {
            try out.appendSlice(allocator, "\\\\");
            i += 1;
        } else if (ch == ' ' and (i == 0 or trailingSpaces(src[i..]))) {
            try out.appendSlice(allocator, "\\s");
            i += 1;
        } else if (ch == ',' or ch == '^') {
            try out.append(allocator, '\\');
            try out.append(allocator, ch);
            i += 1;
        } else if (isRealPrint(ch) and ch != ',' and ch != '^') {
            try out.append(allocator, ch);
            i += 1;
        } else if (ch == '\r') {
            try out.appendSlice(allocator, "\\r");
            i += 1;
        } else if (ch == '\n') {
            try out.appendSlice(allocator, "\\n");
            i += 1;
        } else if (ch < 32 and isDigit(at(src, i + 1))) {
            try out.append(allocator, '^');
            try out.append(allocator, ch + '@');
            i += 1;
        } else {
            const offset = out.items.len;
            try out.append(allocator, '\\');
            try out.append(allocator, '0' + (ch / 64) % 8);
            try out.append(allocator, '0' + (ch / 8) % 8);
            try out.append(allocator, '0' + ch % 8);
            if (octal_count < fixups.len and (ch == 127 or ch < 32)) {
                fixups[octal_count] = .{ .ch = ch, .offset = offset };
                octal_count += 1;
            }
            i += 1;
        }
    }

    // Short control-heavy strings read better as ^X; comp_expand.c makes the
    // same trade-off with MIN_TC_FIXUPS (4).
    if (octal_count != 0 and (out.items.len - 4 * octal_count) < min_tc_fixups) {
        var k = octal_count;
        while (k > 0) {
            k -= 1;
            const fixup = fixups[k];
            out.items[fixup.offset] = '^';
            out.items[fixup.offset + 1] = if (fixup.ch == 127) '?' else fixup.ch + '@';
            var read = fixup.offset + 4;
            var write = fixup.offset + 2;
            while (read < out.items.len) : (read += 1) {
                out.items[write] = out.items[read];
                write += 1;
            }
            out.shrinkRetainingCapacity(out.items.len - 2);
        }
    }

    return out.toOwnedSlice(allocator);
}

fn trailingSpaces(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len and s[i] == ' ') i += 1;
    return i >= s.len;
}

fn isRealPrint(c: u8) bool {
    return c >= 0x20 and c < 0x7f;
}

fn isGraph(c: u8) bool {
    return c > 0x20 and c < 0x7f;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isOctal(c: u8) bool {
    return c >= '0' and c <= '7';
}

fn warn(options: Options, comptime fmt: []const u8, args: anytype) void {
    const log = options.log orelse return;
    log.print(fmt, args) catch {};
}

/// Thin CLI wrapper: `captoinfo [-w width] [file...]`, stdin when no file.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var width: usize = 60;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(arena);

    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "-w")) {
            index += 1;
            if (index >= args.len) usage(io);
            width = std.fmt.parseInt(usize, args[index], 10) catch usage(io);
        } else if (std.mem.startsWith(u8, arg, "-w")) {
            width = std.fmt.parseInt(usize, arg[2..], 10) catch usage(io);
        } else if (std.mem.eql(u8, arg, "-I")) {
            // Terminfo source output is the only mode implemented.
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            usage(io);
        } else if (arg.len > 0 and arg[0] == '-') {
            usage(io);
        } else {
            try paths.append(arena, arg);
        }
    }

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_writer.interface;

    if (paths.items.len == 0) {
        var stdin_buffer: [8192]u8 = undefined;
        var stdin_reader: std.Io.File.Reader = .init(.stdin(), io, &stdin_buffer);
        _ = convert(arena, &stdin_reader.interface, out, .{ .width = width }) catch |err| report(io, err);
    } else {
        for (paths.items) |path| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_INPUT_SIZE)) catch |err| {
                report(io, err);
            };
            var reader = std.Io.Reader.fixed(bytes);
            _ = convert(arena, &reader, out, .{ .width = width }) catch |err| report(io, err);
        }
    }
    out.flush() catch {};
}

fn report(io: std.Io, err: anyerror) noreturn {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    writer.interface.print("captoinfo: {s}\n", .{@errorName(err)}) catch {};
    writer.interface.flush() catch {};
    std.process.exit(1);
}

fn usage(io: std.Io) noreturn {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    writer.interface.writeAll("usage: captoinfo [-w width] [file...]\n") catch {};
    writer.interface.flush() catch {};
    std.process.exit(2);
}

const testing = std.testing;

fn expectConverted(expected: []const u8, input: []const u8, options: Options) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try convertEntry(testing.allocator, input, &out.writer, options);
    try testing.expectEqualStrings(expected, out.written());
}

test "converts am, cols and cm to terminfo source" {
    // Compared against `captoinfo -I` on the same input; the system output
    // adds defaults from postprocess_termcap, which this port does not.
    try expectConverted(
        "demo terminal,\n" ++
            "\tam,\n" ++
            "\tcols#80,\n" ++
            "\tcup=\\E[%i%p1%d;%p2%dH,\n",
        "d0|demo terminal:am:co#80:cm=\\E[%i%d;%dH:",
        .{},
    );
}

test "keeps cancelled markers for each capability type" {
    try expectConverted(
        "demo,\n" ++
            "\tam@,\n" ++
            "\tcols@,\n" ++
            "\tcup@,\n",
        "d0|demo:am@:co@:cm@:",
        .{},
    );
}

test "decodes termcap escapes and re-encodes terminfo source" {
    try expectConverted(
        "demo,\n" ++
            "\tbel=^G, cr=\\r, ht=^I,\n",
        "d0|demo:bl=^G:cr=^M:ta=^I:",
        .{},
    );

    try expectConverted(
        "demo,\n" ++
            "\tel=\\E[K\\s,\n",
        "d0|demo:ce=\\E[K\\s:",
        .{},
    );
}

test "non-parameterized strings keep their percent signs" {
    try expectConverted(
        "demo,\n" ++
            "\tel=abc%def,\n",
        "d0|demo:ce=abc%def:",
        .{},
    );
}

test "moves leading padding to mandatory trailing padding" {
    try expectConverted(
        "demo,\n" ++
            "\tcup=\\E[%i%p1%d;%p2%dH$<10/>,\n",
        "d0|demo:cm=10\\E[%i%d;%dH:",
        .{},
    );
}

test "keeps tc references as use clauses" {
    try expectConverted(
        "demo,\n" ++
            "\tam,\n" ++
            "\tuse=vt100,\n",
        "d0|demo:am:tc=vt100:",
        .{},
    );
}

test "converts several entries from one stream" {
    const input = "a0|first:am:\nb0|second:co#132:\n";
    var reader = std.Io.Reader.fixed(input);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const stats = try convert(testing.allocator, &reader, &out.writer, .{});
    try testing.expectEqual(@as(usize, 2), stats.entries);
    try testing.expectEqual(@as(usize, 2), stats.caps);
    try testing.expectEqualStrings("first,\n" ++
        "\tam,\n" ++
        "second,\n" ++
        "\tcols#132,\n", out.written());
}

test "joins backslash continuations and skips comments" {
    const input =
        "# a comment\n" ++
        "d0|demo:\\\n" ++
        "\t:am:\\\n" ++
        "\t:co#80:\n";
    var reader = std.Io.Reader.fixed(input);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try convert(testing.allocator, &reader, &out.writer, .{});
    try testing.expectEqualStrings("demo,\n" ++
        "\tam,\n" ++
        "\tcols#80,\n", out.written());
}

test "reports input that is not a termcap entry" {
    var reader = std.Io.Reader.fixed(":am:");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(
        error.InvalidEntry,
        convert(testing.allocator, &reader, &out.writer, .{}),
    );
}

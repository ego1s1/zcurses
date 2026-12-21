//! Port of the terminfo listing path of ncurses `progs/dump_entry.c`.
//!
//! `dumpEntry` writes one compiled entry in the two forms infocmp uses by
//! default: the wrapped listing and the `-1` one-capability-per-line listing.
//! Capabilities are printed in terminfo-name order (`S_TERMINFO`), absent ones
//! are omitted, cancelled ones carry `@`, numbers `#`, and strings `=` with
//! the `_nc_tic_expand(..., TRUE, 0)` escaping from
//! `ncurses/tinfo/comp_expand.c`.

const std = @import("std");
const tt = @import("../tinfo/termtype.zig");
const capnames = @import("capnames.zig");

pub const Termtype = tt.Termtype;

pub const Options = struct {
    /// `-1`: one capability per line; disables wrapping.
    one_per_line: bool = false,
    /// Line width for the wrapped listing (`-w`); ignored by `-1`.
    width: usize = 60,
};

pub const Error = error{OutOfMemory} || std.Io.Writer.Error;

const Kind = enum { boolean, number, string };

const Slot = struct {
    name: []const u8,
    kind: Kind,
    index: u16,
};

fn slotLessThan(_: void, a: Slot, b: Slot) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Port of `dump_entry`/`fmt_entry` for terminfo output.
///
/// Writes the terminal names followed by every present capability. The
/// output keeps the `@`/`#`/`=` markers and the final comma of the C
/// listing; a trailing newline ends it.
pub fn dumpEntry(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    entry: *const Termtype,
    options: Options,
) Error!void {
    // fmt_entry walks each kind separately, so the listing groups all
    // booleans, then numbers, then strings, each sorted by terminfo name.
    var booleans: [tt.BOOLCOUNT]Slot = undefined;
    var numbers: [tt.NUMCOUNT]Slot = undefined;
    var strings: [tt.STRCOUNT]Slot = undefined;
    var bool_count: usize = 0;
    var num_count: usize = 0;
    var str_count: usize = 0;

    for (0..tt.BOOLCOUNT) |index| {
        switch (entry.booleans[index]) {
            .off, .absent => continue,
            .on, .cancelled => {},
        }
        const name = capnames.bool_names[index];
        if (isObsolete(name)) continue;
        booleans[bool_count] = .{ .name = name, .kind = .boolean, .index = @intCast(index) };
        bool_count += 1;
    }
    for (0..tt.NUMCOUNT) |index| {
        // ABSENT_NUMERIC is FAIL in dump_predicate; cancelled values print @.
        if (entry.numbers[index] == tt.ABSENT_NUMERIC) continue;
        const name = capnames.num_names[index];
        if (isObsolete(name)) continue;
        numbers[num_count] = .{ .name = name, .kind = .number, .index = @intCast(index) };
        num_count += 1;
    }
    for (0..tt.STRCOUNT) |index| {
        switch (entry.strings[index]) {
            .absent => continue,
            .cancelled, .value => {},
        }
        const name = capnames.str_names[index];
        if (isObsolete(name)) continue;
        strings[str_count] = .{ .name = name, .kind = .string, .index = @intCast(index) };
        str_count += 1;
    }

    std.mem.sort(Slot, booleans[0..bool_count], {}, slotLessThan);
    std.mem.sort(Slot, numbers[0..num_count], {}, slotLessThan);
    std.mem.sort(Slot, strings[0..str_count], {}, slotLessThan);

    try writer.writeAll(entry.names);
    try writer.writeByte(',');
    if (bool_count + num_count + str_count == 0) {
        try writer.writeByte('\n');
        return;
    }
    try writer.writeAll("\n\t");

    const separator: []const u8 = if (options.one_per_line) "," else ", ";
    const width: usize = if (options.one_per_line) 0 else options.width;

    var token: std.ArrayList(u8) = .empty;
    defer token.deinit(allocator);

    var column: usize = 8; // after the leading tab, `indent` in dump_entry.c
    var first_group = true;
    const groups = [_][]const Slot{
        booleans[0..bool_count],
        numbers[0..num_count],
        strings[0..str_count],
    };
    for (groups) |group| {
        if (group.len == 0) continue;
        if (!first_group) {
            // The trailing separator of the previous group is trimmed to its
            // comma before the forced wrap.
            try writer.writeAll(",\n\t");
            column = 8;
        }
        first_group = false;

        for (group, 0..) |slot, position| {
            token.clearRetainingCapacity();
            try appendToken(&token, allocator, entry, slot);
            if (position != 0) {
                if (column > 8 and column + separator.len + token.items.len > width) {
                    // trim_trailing() then force_wrap(): keep the comma, drop
                    // the separator's space, start a new tab-indented line.
                    try writer.writeByte(',');
                    try writer.writeAll("\n\t");
                    column = 8;
                } else {
                    try writer.writeAll(separator);
                }
            }
            try writer.writeAll(token.items);
            column += token.items.len;
        }
    }
    try writer.writeAll(",\n");
}

/// Port of the `isObsolete` filter for terminfo output: capabilities named
/// `OT...` are suppressed unless the sort order is the C variable order.
fn isObsolete(name: []const u8) bool {
    return name.len >= 2 and name[0] == 'O' and name[1] == 'T';
}

fn appendToken(
    token: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    entry: *const Termtype,
    slot: Slot,
) error{OutOfMemory}!void {
    try token.appendSlice(allocator, slot.name);
    switch (slot.kind) {
        .boolean => {
            if (entry.booleans[slot.index] == .cancelled) {
                try token.append(allocator, '@');
            }
        },
        .number => {
            const value = entry.numbers[slot.index];
            if (value < 0) {
                try token.append(allocator, '@');
            } else {
                try token.append(allocator, '#');
                try appendNumber(token, allocator, value);
            }
        },
        .string => switch (entry.strings[slot.index]) {
            .absent => {},
            .cancelled => try token.append(allocator, '@'),
            .value => |value| {
                try token.append(allocator, '=');
                try appendEscaped(token, allocator, value);
            },
        },
    }
}

/// Port of `number_format`: large values close to a power of two print as
/// hexadecimal so they are easier to read.
fn appendNumber(token: *std.ArrayList(u8), allocator: std.mem.Allocator, value: i32) error{OutOfMemory}!void {
    if (value > 255) {
        const magnitude: u128 = @intCast(value);
        var bits: u7 = 8;
        while (bits < 64) : (bits += 1) {
            const power: u128 = @as(u128, 1) << bits;
            if (power - 16 <= magnitude and power + 16 > magnitude) {
                return token.print(allocator, "0x{x}", .{value});
            }
        }
    }
    try token.print(allocator, "{d}", .{value});
}

const Fixup = struct {
    byte: u8,
    /// Offset from the start of the escaped value to its octal escape.
    offset: usize,
};

const max_tc_fixups = 10;
const min_tc_fixups = 4;

/// Port of `_nc_tic_expand(src, TRUE, 0)` from
/// `ncurses/tinfo/comp_expand.c`, appended to `token`.
fn appendEscaped(token: *std.ArrayList(u8), allocator: std.mem.Allocator, source: []const u8) error{OutOfMemory}!void {
    const start = token.items.len;
    var fixups: [max_tc_fixups]Fixup = undefined;
    var fixup_count: usize = 0;

    var i: usize = 0;
    while (i < source.len) {
        const ch = source[i];
        if (ch == '%' and i + 1 < source.len and isRealPrint(source[i + 1])) {
            try token.append(allocator, ch);
            i += 1;
            // A literal comma after '%' would read as a capability separator.
            if (source[i] == ',') try token.append(allocator, '\\');
            try token.append(allocator, source[i]);
            i += 1;
        } else if (ch == 128) {
            try token.appendSlice(allocator, "\\0");
            i += 1;
        } else if (ch == 0x1b) {
            try token.appendSlice(allocator, "\\E");
            i += 1;
        } else if (ch == '\\' and (i == 0 or source[i - 1] != '^')) {
            try token.appendSlice(allocator, "\\\\");
            i += 1;
        } else if (ch == ' ' and (i == 0 or trailingSpaces(source, i))) {
            try token.appendSlice(allocator, "\\s");
            i += 1;
        } else if (ch == ',' or ch == '^') {
            try token.append(allocator, '\\');
            try token.append(allocator, ch);
            i += 1;
        } else if (isRealPrint(ch) and ch != ',' and ch != '^') {
            try token.append(allocator, ch);
            i += 1;
        } else if (ch == '\r') {
            try token.appendSlice(allocator, "\\r");
            i += 1;
        } else if (ch == '\n') {
            try token.appendSlice(allocator, "\\n");
            i += 1;
        } else if (ch < 32 and i + 1 < source.len and std.ascii.isDigit(source[i + 1])) {
            try token.append(allocator, '^');
            try token.append(allocator, ch + '@');
            i += 1;
        } else {
            const digits = "01234567";
            try token.append(allocator, '\\');
            try token.append(allocator, digits[ch >> 6]);
            try token.append(allocator, digits[(ch >> 3) & 7]);
            try token.append(allocator, digits[ch & 7]);
            if (fixup_count < max_tc_fixups and (ch == 127 or ch < 32)) {
                fixups[fixup_count] = .{ .byte = ch, .offset = token.items.len - 4 - start };
                fixup_count += 1;
            }
            i += 1;
        }
    }

    // Short strings dominated by control bytes read better as ^X: rewrite the
    // recorded octal escapes from last to first, as the C loop does.
    if (fixup_count != 0 and
        (token.items.len - start) - 4 * fixup_count < min_tc_fixups)
    {
        var remaining = fixup_count;
        while (remaining > 0) {
            remaining -= 1;
            const fixup = fixups[remaining];
            const at = start + fixup.offset;
            token.items[at] = '^';
            token.items[at + 1] = if (fixup.byte == 127) '?' else fixup.byte + '@';
            const len = token.items.len;
            std.mem.copyForwards(u8, token.items[at + 2 .. len - 2], token.items[at + 4 .. len]);
            token.shrinkRetainingCapacity(len - 2);
        }
    }
}

/// `REALPRINT`: printable in the C locale, excluding bytes past 126.
fn isRealPrint(ch: u8) bool {
    return ch < 127 and std.ascii.isPrint(ch);
}

/// `trailing_spaces`: everything from `at` on is a space.
fn trailingSpaces(source: []const u8, at: usize) bool {
    var i = at;
    while (i < source.len and source[i] == ' ') i += 1;
    return i == source.len;
}

const testing = std.testing;

fn expectListing(entry: *const Termtype, options: Options, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try dumpEntry(testing.allocator, &out.writer, entry, options);
    try testing.expectEqualStrings(expected, out.written());
}

/// Check the escaped value of a single string capability dumped in -1 mode.
fn expectEscaped(source: []const u8, expected: []const u8) !void {
    var entry: Termtype = .{ .names = "t" };
    entry.strings[0] = .{ .value = source }; // cbt
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try dumpEntry(testing.allocator, &out.writer, &entry, .{ .one_per_line = true });

    const prefix = "t,\n\tcbt=";
    const text = out.written();
    try testing.expect(std.mem.startsWith(u8, text, prefix));
    try testing.expect(std.mem.endsWith(u8, text, ",\n"));
    try testing.expectEqualStrings(expected, text[prefix.len .. text.len - 2]);
}

test "one-per-line listing keeps states and sorts by name" {
    var entry: Termtype = .{ .names = "demo|demo terminal" };
    entry.booleans[0] = .on; // bw
    entry.booleans[1] = .cancelled; // am@
    entry.booleans[2] = .off; // xsb, omitted
    entry.numbers[0] = 80; // cols#80
    entry.numbers[2] = 256; // lines#0x100
    entry.numbers[1] = tt.CANCELLED_NUMERIC; // it@
    entry.strings[5] = .{ .value = "\x1b[H\x1b[2J" }; // clear
    entry.strings[10] = .{ .value = "\x1b[%i%p1%d;%p2%dH" }; // cup
    entry.strings[1] = .cancelled; // bel@

    try expectListing(
        &entry,
        .{ .one_per_line = true },
        "demo|demo terminal,\n" ++
            "\tam@,\n" ++
            "\tbw,\n" ++
            "\tcols#80,\n" ++
            "\tit@,\n" ++
            "\tlines#0x100,\n" ++
            "\tbel@,\n" ++
            "\tclear=\\E[H\\E[2J,\n" ++
            "\tcup=\\E[%i%p1%d;%p2%dH,\n",
    );
}

test "wrapped listing breaks before a token that does not fit" {
    var entry: Termtype = .{ .names = "t" };
    for (0..5) |index| entry.booleans[index] = .on; // am, bw, xenl, xhp, xsb

    try expectListing(
        &entry,
        .{ .width = 16 },
        "t,\n" ++
            "\tam, bw,\n" ++
            "\txenl,\n" ++
            "\txhp, xsb,\n",
    );
}

test "obsolete OT capabilities are suppressed" {
    var entry: Termtype = .{ .names = "t" };
    entry.booleans[0] = .on; // bw
    entry.booleans[37] = .on; // OTbs, hidden in terminfo output

    try expectListing(
        &entry,
        .{ .one_per_line = true },
        "t,\n" ++
            "\tbw,\n",
    );
}

test "string escaping follows _nc_tic_expand" {
    // Control characters next to a digit use the ^X form.
    try expectEscaped("\x012", "^A2");
    // A short string with one control byte is rewritten to ^X.
    try expectEscaped("\x01y", "^Ay");
    try expectEscaped("\x7f", "^?");
    // With more printable text the octal escapes are kept.
    try expectEscaped("\x01yyyy\x7f", "\\001yyyy\\177");
    try expectEscaped("\x1b[H\x1b[2J", "\\E[H\\E[2J");
    try expectEscaped("a\\b", "a\\\\b");
    // A backslash after '^' is literal.
    try expectEscaped("^\\", "\\^\\");
    try expectEscaped(" x", "\\sx");
    try expectEscaped("x ", "x\\s");
    try expectEscaped("a, b^c", "a\\, b\\^c");
    try expectEscaped("\r\n", "\\r\\n");
    try expectEscaped("%,", "%\\,");
    try expectEscaped("%%", "%%");
    try expectEscaped("\x80", "\\0");
    try expectEscaped("\xa0", "\\240");
}

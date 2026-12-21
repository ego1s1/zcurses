//! Soft label keys (SLK): the state C keeps in `SCREEN->_slk` and the layout
//! algorithms from ncurses `base/lib_slk.c`, `base/lib_slkset.c` and
//! `base/lib_slkrefr.c`.
//!
//! C rips one or two lines off the bottom of stdscr and paints labels into that
//! private window with hardware-label capabilities or plain text. The merged
//! lifecycle has no ripoffline, so this port keeps the same state and formats
//! but renders into the bottom lines of a caller-supplied WINDOW (the C ABI
//! shim passes newscr). `format` follows C's `slk_format`: 0 until `slk_init`,
//! then 1 + the argument, so 1..4 for the accepted formats 0..3. Formats 1 and
//! 2 are the standard eight-label rows (3-2-3 and 4-4), formats 3 and 4 are the
//! PC-style twelve-label rows (format 4 is two lines: an F-key info line above
//! the labels).
//!
//! Label text is stored in fixed buffers instead of C's strdup'd `ent_text`
//! and `form_text`: the column limit bounds a label to `maxlen` columns, and
//! the buffers hold the longest UTF-8 expansion of that field. Hardware labels
//! (`num_labels` from terminfo) are not modelled; every label is drawn as text,
//! which is what the C library does on terminals without label capabilities.

const std = @import("std");
const addch = @import("../base/addch.zig");
const attr = @import("../core/attr.zig");
const cchar = @import("../core/cchar.zig");
const cell = @import("../core/cell.zig");
const line = @import("../core/line.zig");
const window = @import("../core/window.zig");

pub const attr_t = attr.attr_t;
pub const wchar_t = cell.wchar_t;

/// C MAX_SKEY_OLD: soft keys in the standard formats.
pub const standard_labels: usize = 8;
/// C MAX_SKEY_PC: soft keys in the PC-style formats.
pub const pc_labels: usize = 12;
/// Longest label row: the standard formats use the first eight entries.
pub const max_labels: usize = pc_labels;
/// C MAX_SKEY_LEN_OLD: label columns in the standard formats.
pub const standard_label_len: usize = 8;
/// C MAX_SKEY_LEN_PC: label columns in the PC-style formats.
pub const pc_label_len: usize = 5;
/// Widest label field, used to size the text buffers.
pub const max_label_len: usize = standard_label_len;

/// Longest byte string kept for one label: four UTF-8 bytes per column.
pub const text_capacity: usize = 4 * max_label_len;
/// Capacity of the formatted field: the column limit plus the widest
/// multibyte expansion, with room for the terminating NUL.
pub const form_capacity: usize = max_label_len + text_capacity + 1;

/// One C `slk_ent`: the label text, its justified field and its position.
pub const Label = struct {
    /// C ent_text: the label bytes, NUL-terminated at `text_len`.
    text: [text_capacity + 1]u8 = @splat(0),
    text_len: usize = 0,
    /// C form_text: the padded, justified field the renderer writes.
    form: [form_capacity]u8 = @splat(' '),
    form_len: usize = 0,
    /// C ent_x: the screen column this label starts at.
    x: usize = 0,
    /// C visible: this label is inside `maxlab`.
    visible: bool = false,

    /// The label text as a NUL-terminated slice.
    pub fn textSlice(self: *const Label) [:0]const u8 {
        return self.text[0..self.text_len :0];
    }

    /// The formatted field as a slice.
    pub fn formSlice(self: *const Label) []const u8 {
        return self.form[0..self.form_len];
    }
};

/// Everything C keeps in `SLK` plus the `slk_format` from SCREEN.
pub const SlkState = struct {
    /// C slk_format: 0 until slk_init, then 1..4 (the argument plus one).
    format: u8 = 0,
    /// One entry per possible label; the first `maxlab` are shown.
    labels: [max_labels]Label = @splat(.{}),
    /// C maxlab: labels shown (8 standard, 12 PC style).
    maxlab: usize = 0,
    /// C labcnt: labels addressable by slk_set and slk_label.
    labcnt: usize = 0,
    /// C maxlen: columns per label (8 standard, 5 PC style).
    maxlen: usize = 0,
    /// C slk->attr without the color pair: attribute flags.
    attr: attr_t = attr.A_STANDOUT,
    /// The color pair carried beside the attribute flags.
    pair: i32 = 0,
    /// Extra gap between label groups computed by the layout, C's local `gap`
    /// in _nc_format_slks.
    xpad: usize = 1,
    /// C slk->hidden: the labels are cleared from the screen.
    hidden: bool = false,
    /// C slk->dirty: some label changed and the area needs repainting.
    dirty: bool = true,

    /// C SLK_LINES: one line for the standard and single-line PC formats, two
    /// for the PC format with the F-key info line.
    pub fn lines(self: *const SlkState) usize {
        return if (self.format < 3) 1 else self.format - 2;
    }

    /// C slk_init: record the layout format (0..3, stored as 1..4). A second
    /// call fails like C's `!SoftkeyFormat` guard.
    pub fn init(self: *SlkState, format: c_int) c_int {
        if (self.format != 0 or format < 0 or format > 3) return -1;
        self.format = @intCast(format + 1);
        if (self.format < 3) {
            self.maxlab = standard_labels;
            self.maxlen = standard_label_len;
        } else {
            self.maxlab = pc_labels;
            self.maxlen = pc_label_len;
        }
        self.labcnt = self.maxlab;
        for (self.labels[0..self.maxlab]) |*label| {
            label.* = .{};
            label.visible = true;
            label.form_len = self.maxlen;
        }
        self.dirty = true;
        return 0;
    }

    /// C _nc_format_slks: place each label at its column for `cols` columns,
    /// recording the group gap in `xpad`. Fails only for format 0, which C
    /// treats through slk_failed.
    pub fn layout(self: *SlkState, cols: usize) error{InvalidFormat}!void {
        const fmt = self.format;
        if (fmt == 0) return error.InvalidFormat;

        const maxlen: i32 = @intCast(self.maxlen);
        const count: i32 = @intCast(self.maxlab);
        const screen: i32 = @intCast(@min(cols, @as(usize, std.math.maxInt(i32))));

        var gap: i32 = 1;
        if (fmt >= 3) {
            gap = @divTrunc(screen - 3 * (3 + 4 * maxlen), 2);
        } else if (fmt == 2) {
            gap = screen - count * maxlen - 6;
        } else {
            gap = @divTrunc(screen - count * maxlen - 5, 2);
        }
        if (gap < 1) gap = 1;
        self.xpad = @intCast(gap);

        var x: i32 = 0;
        for (0..self.maxlab) |i| {
            self.labels[i].x = @intCast(@max(x, 0));
            x += maxlen;
            const group_break = if (fmt >= 3)
                (i == 3 or i == 7)
            else if (fmt == 2)
                i == 3
            else
                (i == 2 or i == 4);
            x += if (group_break) gap else 1;
        }
    }

    /// C slk_set: store label `index` (1-based) justified left (0), centered
    /// (1) or right (2) in a `maxlen`-column field. Leading whitespace is
    /// skipped, only printable characters within the column limit are kept,
    /// and a null string is the empty label.
    pub fn set(self: *SlkState, index: c_int, text: []const u8, justification: c_int) c_int {
        if (self.format == 0) return -1;
        if (index < 1 or @as(usize, @intCast(index)) > self.labcnt) return -1;
        if (justification < 0 or justification > 2) return -1;

        const label = &self.labels[@intCast(index - 1)];
        var rest = text;
        while (rest.len > 0 and isSpace(rest[0])) rest = rest[1..];

        // C walks the multibyte string while each character is printable and
        // fits the column limit, accumulating bytes (numchrs) and columns.
        var numcols: usize = 0;
        var numchrs: usize = 0;
        while (numchrs < rest.len) {
            const decoded = decodeAt(rest[numchrs..]);
            if (numchrs + decoded.len > text_capacity) break;
            const width = displayWidth(decoded.cp);
            if (width < 0) break;
            const columns: usize = @intCast(width);
            if (numcols + columns > self.maxlen) break;
            numcols += columns;
            numchrs += decoded.len;
        }
        @memcpy(label.text[0..numchrs], rest[0..numchrs]);
        label.text[numchrs] = 0;
        label.text_len = numchrs;

        const limit = self.maxlen;
        const offset: usize = switch (justification) {
            0 => 0,
            1 => (limit -| numcols) / 2,
            2 => limit -| numcols,
            else => 0,
        };
        @memset(label.form[0..form_capacity], ' ');
        @memcpy(label.form[offset..][0..numchrs], label.text[0..numchrs]);
        if (offset < limit) {
            const fill = limit - (offset + numcols);
            @memset(label.form[offset + numchrs ..][0..fill], ' ');
        }
        // The field is `limit` columns; multibyte characters add the extra
        // bytes beyond their column count, exactly as C indexes the NUL.
        label.form_len = limit + (numchrs - numcols);
        label.form[label.form_len] = 0;
        self.dirty = true;
        return 0;
    }

    /// C slk_label: the stored text of label `n`, or null outside 1..labcnt.
    pub fn labelPtr(self: *SlkState, n: c_int) ?[*:0]u8 {
        if (self.format == 0 or n < 1 or @as(usize, @intCast(n)) > self.labcnt) return null;
        const label = &self.labels[@intCast(n - 1)];
        return @ptrCast(label.text[0..].ptr);
    }

    /// The pair mirrored into the legacy A_COLOR field: C's ColorPair masks
    /// an extended pair down to the eight bits the field holds.
    fn pairField(self: *const SlkState) u8 {
        if (self.pair <= 0) return 0;
        return @truncate(@as(u32, @intCast(self.pair)));
    }

    /// C slk_attr: attribute flags plus the color pair field.
    pub fn effectiveAttr(self: *const SlkState) attr_t {
        return (self.attr & attr.flag_mask) | attr.ColorPair(self.pairField());
    }

    /// Blank the label lines of `target` and queue them for the next update.
    pub fn erase(self: *SlkState, target: *window.Window) void {
        if (self.format == 0) return;
        const rows = self.lines();
        const height = target.height();
        const first = if (height > rows) height - rows else 0;
        const last = @min(first + rows, height);
        var y = first;
        while (y < last) : (y += 1) blankRow(target, y);
        self.dirty = true;
    }

    /// C slk_intern_refresh: paint the visible labels into the bottom lines of
    /// `target`. Hidden labels draw nothing, and a clean state repaints
    /// nothing, like C touching only dirty entries. Returns C OK or ERR.
    pub fn render(self: *SlkState, target: *window.Window) c_int {
        if (self.format == 0) return -1;
        if (self.hidden) return 0;
        self.layout(target.width()) catch return -1;
        if (!self.dirty) return 0;

        const rows = self.lines();
        const height = target.height();
        const first = if (height > rows) height - rows else 0;
        const last = @min(first + rows, height) - 1;
        var y = first;
        while (y <= last) : (y += 1) blankRow(target, y);

        if (self.format == 4) {
            for (self.labels[0..self.maxlab], 0..) |label, i| {
                var buffer: [16]u8 = undefined;
                const info = std.fmt.bufPrint(&buffer, "F{d}", .{i + 1}) catch continue;
                putText(target, first, label.x, info, self.attr, self.pair);
            }
        }

        for (self.labels[0..self.maxlab]) |label| {
            if (!label.visible) continue;
            putText(target, last, label.x, label.formSlice(), self.attr, self.pair);
        }
        self.dirty = false;
        return 0;
    }
};

fn isSpace(byte: u8) bool {
    return byte == ' ' or (byte >= 0x09 and byte <= 0x0d);
}

const Decoded = struct {
    /// C `wchar_t` value of one character.
    cp: wchar_t,
    /// Bytes consumed, at least one even for invalid input.
    len: usize,
};

/// Decode one UTF-8 character, falling back to the raw byte.
fn decodeAt(bytes: []const u8) Decoded {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch
        return .{ .cp = bytes[0], .len = 1 };
    if (len > bytes.len) return .{ .cp = bytes[0], .len = 1 };
    const cp: u21 = switch (len) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch
            return .{ .cp = bytes[0], .len = 1 },
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch
            return .{ .cp = bytes[0], .len = 1 },
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch
            return .{ .cp = bytes[0], .len = 1 },
        else => unreachable,
    };
    return .{ .cp = @intCast(cp), .len = len };
}

fn inRange(value: wchar_t, first: wchar_t, last: wchar_t) bool {
    return value >= first and value <= last;
}

/// Combining marks that take no column of their own.
fn isCombining(wc: wchar_t) bool {
    const ranges = [_][2]wchar_t{
        .{ 0x0300, 0x036F }, .{ 0x1AB0, 0x1AFF }, .{ 0x1DC0, 0x1DFF },
        .{ 0x20D0, 0x20FF }, .{ 0xFE00, 0xFE0F }, .{ 0xFE20, 0xFE2F },
    };
    for (ranges) |range| {
        if (inRange(wc, range[0], range[1])) return true;
    }
    return false;
}

/// East Asian wide and emoji ranges that take two columns.
fn isWide(wc: wchar_t) bool {
    const ranges = [_][2]wchar_t{
        .{ 0x1100, 0x115F },   .{ 0x2E80, 0x303E },   .{ 0x3041, 0x33FF },
        .{ 0x3400, 0x4DBF },   .{ 0x4E00, 0x9FFF },   .{ 0xA000, 0xA4CF },
        .{ 0xA960, 0xA97F },   .{ 0xAC00, 0xD7A3 },   .{ 0xF900, 0xFAFF },
        .{ 0xFE10, 0xFE19 },   .{ 0xFE30, 0xFE6F },   .{ 0xFF00, 0xFF60 },
        .{ 0xFFE0, 0xFFE6 },   .{ 0x1F300, 0x1F64F }, .{ 0x1F900, 0x1F9FF },
        .{ 0x20000, 0x3FFFD },
    };
    for (ranges) |range| {
        if (inRange(wc, range[0], range[1])) return true;
    }
    return false;
}

/// Display width of one character in columns: C `_nc_wacs_width` (wcwidth).
/// Without a locale width table this uses the Unicode ranges a terminal needs:
/// combining marks are zero, East Asian wide characters are two, controls are
/// negative and everything else is one.
pub fn displayWidth(wc: wchar_t) c_int {
    if (wc == 0) return 0;
    if (wc < 0x20 or (wc >= 0x7f and wc < 0xa0)) return -1;
    if (isCombining(wc)) return 0;
    if (isWide(wc)) return 2;
    return 1;
}

fn blankRow(target: *window.Window, y: usize) void {
    for (target.line[y].text) |*slot| slot.* = line.blankCell();
    target.line[y].firstchar = 0;
    target.line[y].lastchar = target.maxx;
}

fn makeCell(ch: wchar_t, attrs: attr_t, pair: i32) cell.NCURSES_CH_T {
    var value = line.blankCell();
    value.chars[0] = ch;
    cchar.setAttr(&value, attrs);
    cchar.setPair(&value, pair);
    return value;
}

/// Append a zero-width mark to the preceding spacing cell, stepping back over
/// wide-character continuation cells.
fn appendMark(target: *window.Window, y: usize, col: usize, mark: wchar_t) void {
    if (col == 0) return;
    var j = col - 1;
    while (j > 0 and cchar.isWidecExt(target.line[y].text[j])) j -= 1;
    for (&target.line[y].text[j].chars) |*slot| {
        if (slot.* == 0) {
            slot.* = mark;
            addch.changedCell(&target.line[y], @intCast(j));
            return;
        }
    }
}

/// Write `text` at (`y`, `x`) with `attrs` and `pair`, clipping at the right
/// edge and decoding UTF-8 into wide cells with continuation tags.
fn putText(
    target: *window.Window,
    y: usize,
    x: usize,
    text: []const u8,
    attrs: attr_t,
    pair: i32,
) void {
    if (y >= target.height()) return;
    var col = x;
    var i: usize = 0;
    while (i < text.len) {
        const decoded = decodeAt(text[i..]);
        i += decoded.len;
        const width = displayWidth(decoded.cp);
        if (width == 0) {
            appendMark(target, y, col, decoded.cp);
            continue;
        }
        const span: usize = if (width < 1) 1 else @intCast(width);
        if (col + span > target.width()) break;
        const base = makeCell(decoded.cp, attrs, pair);
        var k: usize = 0;
        while (k < span) : (k += 1) {
            var value = base;
            if (span > 1) cchar.setWidecExt(&value, @intCast(k));
            target.line[y].text[col + k] = value;
            addch.changedCell(&target.line[y], @intCast(col + k));
        }
        col += span;
    }
}

const testing = std.testing;

fn cellChar(win: *window.Window, y: usize, x: usize) cell.wchar_t {
    return (win.getCell(y, x) catch return 0).chars[0];
}

test "init records the C slk_format and label geometry" {
    var state = SlkState{};
    try testing.expectEqual(@as(c_int, -1), state.init(-1));
    try testing.expectEqual(@as(c_int, -1), state.init(4));
    try testing.expectEqual(@as(u8, 0), state.format);
    try testing.expectEqual(@as(c_int, 0), state.init(0));
    try testing.expectEqual(@as(u8, 1), state.format);
    try testing.expectEqual(@as(usize, 8), state.maxlab);
    try testing.expectEqual(@as(usize, 8), state.maxlen);
    try testing.expectEqual(@as(usize, 1), state.lines());
    // A second slk_init fails like C's already-configured guard.
    try testing.expectEqual(@as(c_int, -1), state.init(2));

    var pc = SlkState{};
    try testing.expectEqual(@as(c_int, 0), pc.init(3));
    try testing.expectEqual(@as(u8, 4), pc.format);
    try testing.expectEqual(@as(usize, 12), pc.maxlab);
    try testing.expectEqual(@as(usize, 5), pc.maxlen);
    try testing.expectEqual(@as(usize, 2), pc.lines());
}

test "layout matches _nc_format_slks for every format at 80 columns" {
    // Standard 3-2-3: gap (80 - 64 - 5) / 2 = 5.
    var three_two_three = SlkState{};
    _ = three_two_three.init(0);
    try three_two_three.layout(80);
    try testing.expectEqual(@as(usize, 5), three_two_three.xpad);
    const want_323 = [_]usize{ 0, 9, 18, 31, 40, 53, 62, 71 };
    for (want_323, 0..) |want, i| try testing.expectEqual(want, three_two_three.labels[i].x);

    // Standard 4-4: gap 80 - 64 - 6 = 10.
    var four_four = SlkState{};
    _ = four_four.init(1);
    try four_four.layout(80);
    try testing.expectEqual(@as(usize, 10), four_four.xpad);
    const want_44 = [_]usize{ 0, 9, 18, 27, 45, 54, 63, 72 };
    for (want_44, 0..) |want, i| try testing.expectEqual(want, four_four.labels[i].x);

    // PC style: gap (80 - 3 * (3 + 20)) / 2 = 5.
    var pc = SlkState{};
    _ = pc.init(2);
    try pc.layout(80);
    try testing.expectEqual(@as(usize, 5), pc.xpad);
    const want_pc = [_]usize{ 0, 6, 12, 18, 28, 34, 40, 46, 56, 62, 68, 74 };
    for (want_pc, 0..) |want, i| try testing.expectEqual(want, pc.labels[i].x);

    // A narrow screen shrinks the gap to its minimum of one.
    try pc.layout(10);
    try testing.expectEqual(@as(usize, 1), pc.xpad);

    var unset = SlkState{};
    try testing.expectError(error.InvalidFormat, unset.layout(80));
}

test "set justifies pads and truncates within the column limit" {
    var state = SlkState{};
    _ = state.init(0);

    try testing.expectEqual(@as(c_int, 0), state.set(1, "abc", 0));
    try testing.expectEqualStrings("abc     ", state.labels[0].formSlice());
    try testing.expectEqual(@as(c_int, 0), state.set(1, "abc", 1));
    try testing.expectEqualStrings("  abc   ", state.labels[0].formSlice());
    try testing.expectEqual(@as(c_int, 0), state.set(1, "abc", 2));
    try testing.expectEqualStrings("     abc", state.labels[0].formSlice());

    // Only the first eight printable columns are kept.
    try testing.expectEqual(@as(c_int, 0), state.set(1, "abcdefghij", 0));
    try testing.expectEqualStrings("abcdefgh", state.labels[0].formSlice());
    try testing.expectEqualStrings("abcdefgh", state.labels[0].textSlice());

    // Leading whitespace is skipped and a null string is empty.
    try testing.expectEqual(@as(c_int, 0), state.set(2, "   xy", 0));
    try testing.expectEqualStrings("xy", state.labels[1].textSlice());
    try testing.expectEqual(@as(c_int, 0), state.set(3, "", 0));
    try testing.expectEqualStrings("", state.labels[2].textSlice());

    // Index and justification are validated.
    try testing.expectEqual(@as(c_int, -1), state.set(0, "x", 0));
    try testing.expectEqual(@as(c_int, -1), state.set(9, "x", 0));
    try testing.expectEqual(@as(c_int, -1), state.set(1, "x", 3));
}

test "set counts multibyte columns while keeping the bytes" {
    var state = SlkState{};
    _ = state.init(0);

    // One Han character is three bytes and two columns.
    try testing.expectEqual(@as(c_int, 0), state.set(1, "\xE6\xBC\xA2", 0));
    try testing.expectEqual(@as(usize, 3), state.labels[0].text_len);
    // Eight columns plus one extra byte beyond the column count.
    try testing.expectEqual(@as(usize, 9), state.labels[0].form_len);
    try testing.expectEqualStrings("\xE6\xBC\xA2      ", state.labels[0].formSlice());

    // A label wider than the column limit stops at the limit: four Han
    // characters fill eight columns and twelve bytes.
    try testing.expectEqual(@as(c_int, 0), state.set(2, "\xE6\xBC\xA2\xE6\xBC\xA2\xE6\xBC\xA2\xE6\xBC\xA2\xE6\xBC\xA2", 0));
    try testing.expectEqual(@as(usize, 12), state.labels[1].text_len);
    try testing.expectEqual(@as(usize, 12), state.labels[1].form_len);
}

test "labelPtr addresses the stored text of valid labels only" {
    var state = SlkState{};
    _ = state.init(0);
    _ = state.set(4, "four", 0);
    try testing.expectEqualStrings("four", std.mem.span(state.labelPtr(4).?));
    try testing.expectEqual(@as(?[*:0]u8, null), state.labelPtr(0));
    try testing.expectEqual(@as(?[*:0]u8, null), state.labelPtr(9));

    var unset = SlkState{};
    try testing.expectEqual(@as(?[*:0]u8, null), unset.labelPtr(1));
}

test "effectiveAttr combines flags and the color pair" {
    var state = SlkState{};
    _ = state.init(0);
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT), state.effectiveAttr());
    state.attr |= attr.A_BOLD;
    state.pair = 7;
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT | attr.A_BOLD | attr.ColorPair(7)), state.effectiveAttr());
    state.pair = 300;
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT | attr.A_BOLD | attr.ColorPair(44)), state.effectiveAttr());
    state.pair = -1;
    try testing.expectEqual(@as(attr_t, attr.A_STANDOUT | attr.A_BOLD), state.effectiveAttr());
}

test "render paints the bottom line and clips at the window edge" {
    const win = try window.create(testing.allocator, 24, 80, 0, 0, 0);
    defer window.destroy(win, testing.allocator);

    var state = SlkState{};
    _ = state.init(0);
    _ = state.set(1, "One", 0);
    _ = state.set(2, "Two", 1);

    try testing.expectEqual(@as(c_int, 0), state.render(win));
    try testing.expectEqual(@as(cell.wchar_t, 'O'), cellChar(win, 23, 0));
    try testing.expectEqual(@as(cell.wchar_t, 'e'), cellChar(win, 23, 2));
    // Label 2 starts at column 9 and centers "Two" in eight columns.
    try testing.expectEqual(@as(cell.wchar_t, 'T'), cellChar(win, 23, 11));
    try testing.expectEqual(@as(cell.wchar_t, 'o'), cellChar(win, 23, 13));
    // Rows above the label line are untouched.
    try testing.expectEqual(line.blankCell(), try win.getCell(22, 0));

    // A clean state repaints nothing, so an edit made behind its back stays.
    _ = state.render(win);
    try win.setCell(23, 0, line.blankCell());
    try testing.expectEqual(@as(c_int, 0), state.render(win));
    try testing.expectEqual(@as(cell.wchar_t, ' '), cellChar(win, 23, 0));

    // The label attribute lands on the cells.
    try testing.expectEqual(attr.A_STANDOUT, (try win.getCell(23, 1)).attr & attr.flag_mask);
}

test "render of format 4 paints the info line above the labels" {
    const win = try window.create(testing.allocator, 10, 80, 0, 0, 0);
    defer window.destroy(win, testing.allocator);

    var state = SlkState{};
    _ = state.init(3); // PC style, two lines
    _ = state.set(1, "one", 0);
    _ = state.set(13, "x", 0); // out of range for 12 labels

    try testing.expectEqual(@as(c_int, 0), state.render(win));
    // Info line is row 8, labels row 9.
    try testing.expectEqual(@as(cell.wchar_t, 'F'), cellChar(win, 8, 0));
    try testing.expectEqual(@as(cell.wchar_t, '1'), cellChar(win, 8, 1));
    try testing.expectEqual(@as(cell.wchar_t, 'F'), cellChar(win, 8, 6));
    try testing.expectEqual(@as(cell.wchar_t, '2'), cellChar(win, 8, 7));
    try testing.expectEqual(@as(cell.wchar_t, 'o'), cellChar(win, 9, 0));
}

test "render honors a narrow window and hidden state" {
    const win = try window.create(testing.allocator, 3, 10, 0, 0, 0);
    defer window.destroy(win, testing.allocator);

    var state = SlkState{};
    _ = state.init(0);
    _ = state.set(1, "ABCDEFGH", 0);
    _ = state.set(2, "BCDEFGHI", 0);
    _ = state.set(3, "CLIPPED", 0);
    try testing.expectEqual(@as(c_int, 0), state.render(win));
    try testing.expectEqual(@as(cell.wchar_t, 'A'), cellChar(win, 2, 0));
    try testing.expectEqual(@as(cell.wchar_t, 'H'), cellChar(win, 2, 7));
    // The second label starts at column 9, so only its first column fits.
    try testing.expectEqual(@as(cell.wchar_t, 'B'), cellChar(win, 2, 9));

    state.hidden = true;
    state.erase(win);
    try testing.expectEqual(@as(c_int, 0), state.render(win));
    try testing.expectEqual(@as(cell.wchar_t, ' '), cellChar(win, 2, 0));
}

test "erase blanks the label lines and queues them" {
    const win = try window.create(testing.allocator, 6, 20, 0, 0, 0);
    defer window.destroy(win, testing.allocator);

    var state = SlkState{};
    _ = state.init(0);
    _ = state.set(1, "hi", 0);
    _ = state.render(win);
    try testing.expectEqual(@as(cell.wchar_t, 'h'), cellChar(win, 5, 0));
    win.untouch();

    state.erase(win);
    try testing.expectEqual(@as(cell.wchar_t, ' '), cellChar(win, 5, 0));
    try testing.expect(win.isTouched());
    try testing.expect(state.dirty);
}

//! Screen-file codec: `getwin`/`putwin` and `scr_dump`/`scr_restore`/
//! `scr_init`/`scr_set`.
//!
//! Ports `ncurses/base/lib_screen.c` for the new-format printable dump
//! enabled by NCURSES_EXT_PUTWIN with NCURSES_WIDECHAR and NCURSES_EXT_COLORS,
//! the configured build. The text format is kept byte compatible with the C
//! writer: four magic bytes, a version line, one `name=value` line per
//! non-default WINDOW field, `rows:`, then one `N:` line per row whose cell
//! records encode attributes and colors relative to the previous cell.
//!
//! IO is the caller's `std.Io.Reader`/`std.Io.Writer`, matching the rest of
//! the tree; the `*File` wrappers open a path for it.
//!
//! Limitations of this slice, because the merged WINDOW (window.zig) does not
//! carry the state yet: the `_attrs`, `_bkgd`, `_bkgrnd` and `_color` window
//! attributes, every boolean except `_scroll` (`_notimeout`, `_clear`,
//! `_leaveok`, `_idlok`, `_idcok`, `_immed`, `_sync`, `_use_keypad`), and
//! `_delay`, `_regtop`, `_regbottom`, `_pad.*`, `_yoffset`. The C reader
//! accepts those header lines and stores them in a temporary WINDOW; here they
//! are parsed past and dropped, and the writer never emits them. Pads keep
//! only their ISPAD flag. The old binary WINDOW dump is rejected: its layout
//! is the C struct, which this WINDOW does not mirror.

const std = @import("std");
const attr = @import("attr.zig");
const cchar = @import("cchar.zig");
const cell = @import("cell.zig");
const line = @import("line.zig");
const screen = @import("screen.zig");
const window = @import("window.zig");

const testing = std.testing;

/// C `my_magic`: four high bytes that cannot be the first bytes of the old
/// binary format, whose file starts with the `_cury`/`_curx` pair.
pub const magic = "\x88\x88\x88\x88";

/// Version line after the magic. C writes `curses_version()`; the reader
/// skips every header line without `=`, so this text does not affect parsing.
pub const version_text = "zcurses 6.4.0";

/// C `MAX_SIZE`: the largest dimension index a dump may carry.
pub const max_size: i32 = 0x3fff;

/// Width of one wide character (C `_nc_wacs_width`). No width table is part of
/// this slice, so the caller supplies the policy, as cchar.zig does.
pub const WidthFn = cchar.WidthFn;

pub const Error = error{
    /// The input ended before the four magic bytes or a row line.
    Truncated,
    /// The input is the old binary WINDOW dump, which this slice rejects.
    UnsupportedFormat,
    /// The header ended before the `rows:` line.
    MissingRows,
    /// A header value was not a decimal integer that fits the C field.
    InvalidValue,
    /// `_maxy` or `_maxx` was zero, negative or beyond MAX_SIZE.
    InvalidDimensions,
    /// A row line did not start with its 1-based row number and a colon.
    BadRowNumber,
    /// A SCREEN slot that should hold a window was empty.
    NoWindow,
} || std.Io.Reader.DelimiterError || std.Io.Writer.Error || std.mem.Allocator.Error || screen.DelwinError;

// Format markers from lib_screen.c.
const marker = '\\';
const append = '+';
const gutter = '|';
const l_curl = '{';
const r_curl = '}';

const AttrName = struct { name: []const u8, value: attr.attr_t };

/// C `scr_attrs`, in order. The C decoder matches by token length only and
/// takes the first hit, so a later name of the same length (INVIS after
/// BLINK, LOW after DIM, ITALIC after NORMAL, ...) never decodes; the order is
/// part of the format and must not change.
const attr_names = [_]AttrName{
    .{ .name = "NORMAL", .value = attr.A_NORMAL },
    .{ .name = "STANDOUT", .value = attr.A_STANDOUT },
    .{ .name = "UNDERLINE", .value = attr.A_UNDERLINE },
    .{ .name = "REVERSE", .value = attr.A_REVERSE },
    .{ .name = "BLINK", .value = attr.A_BLINK },
    .{ .name = "DIM", .value = attr.A_DIM },
    .{ .name = "BOLD", .value = attr.A_BOLD },
    .{ .name = "ALTCHARSET", .value = attr.A_ALTCHARSET },
    .{ .name = "INVIS", .value = attr.A_INVIS },
    .{ .name = "PROTECT", .value = attr.A_PROTECT },
    .{ .name = "HORIZONTAL", .value = attr.A_HORIZONTAL },
    .{ .name = "LEFT", .value = attr.A_LEFT },
    .{ .name = "LOW", .value = attr.A_LOW },
    .{ .name = "RIGHT", .value = attr.A_RIGHT },
    .{ .name = "TOP", .value = attr.A_TOP },
    .{ .name = "VERTICAL", .value = attr.A_VERTICAL },
    .{ .name = "ITALIC", .value = attr.A_ITALIC },
};

/// WINDOW fields recovered from the header, mirroring the `scr_params`
/// entries this slice can represent.
const Header = struct {
    cury: line.NCURSES_SIZE_T = 0,
    curx: line.NCURSES_SIZE_T = 0,
    maxy: line.NCURSES_SIZE_T = 0,
    maxx: line.NCURSES_SIZE_T = 0,
    begy: line.NCURSES_SIZE_T = 0,
    begx: line.NCURSES_SIZE_T = 0,
    flags: u16 = 0,
    scroll: bool = false,
};

/// C putwin: write `win` in the printable text format.
pub fn putwin(
    win: *const window.Window,
    writer: *std.Io.Writer,
    width: WidthFn,
) std.Io.Writer.Error!void {
    try writer.writeAll(magic);
    try writer.writeAll(version_text);
    try writer.writeByte('\n');

    // scr_params order in C: _cury, _curx, _maxy, _maxx, _begy, _begx,
    // _flags, _attrs, _bkgd, _notimeout, _clear, _leaveok, _scroll, _idlok,
    // _idcok, _immed, _sync, _use_keypad, _delay, _regtop, _regbottom,
    // _pad.*, _yoffset, _bkgrnd, _color. Only the fields the merged WINDOW
    // carries are emitted; each of the rest is skipped as a zero default
    // would be (see the module limitations).
    try writeField(writer, "_cury", win.cury);
    try writeField(writer, "_curx", win.curx);
    try writeField(writer, "_maxy", win.maxy);
    try writeField(writer, "_maxx", win.maxx);
    try writeField(writer, "_begy", win.begy);
    try writeField(writer, "_begx", win.begx);
    try writeField(writer, "_flags", @bitCast(win.flags));
    if (win.scroll_ok) try writer.writeAll("flag=_scroll\n");

    try writer.writeAll("rows:\n");

    // C memset's last_cell to zero, not to a blank cell; the first encoded
    // cell is therefore compared against an all-zero cell.
    var last = std.mem.zeroes(cell.NCURSES_CH_T);
    var encoder: Encoder = .{};
    var y: usize = 0;
    while (y < win.height()) : (y += 1) {
        try writer.print("{d}:", .{y + 1});
        var x: usize = 0;
        while (x < win.width()) {
            const data = win.line[y].text[x];
            const char_width = width(data.chars[0]);
            encoder.reset();
            encodeCell(&encoder, data, last);
            last = data;
            try writer.writeAll(encoder.text());
            x += 1;
            // A wide character's continuation cells are not stored; the
            // reader rebuilds them from the width function.
            if (char_width > 1) x += @intCast(char_width - 1);
        }
        try writer.writeByte('\n');
    }
}

/// C getwin on `sp`: read a window from `reader` and register it on the
/// screen. The caller owns the result and releases it with `Screen.delwin`.
pub fn getwin(
    sp: *screen.Screen,
    reader: *std.Io.Reader,
    width: WidthFn,
) Error!*window.Window {
    var magic_bytes: [magic.len]u8 = undefined;
    for (&magic_bytes) |*byte| {
        byte.* = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.Truncated,
            error.ReadFailed => return error.ReadFailed,
        };
    }
    if (!std.mem.eql(u8, &magic_bytes, magic)) return error.UnsupportedFormat;

    const header = try readHeader(reader);
    if (@as(i32, header.maxy) < 1 or @as(i32, header.maxy) > max_size or
        @as(i32, header.maxx) < 1 or @as(i32, header.maxx) > max_size)
    {
        // C rejects zero and oversized indices and lets newwin reject a
        // negative one; all collapse to one typed error here.
        return error.InvalidDimensions;
    }

    const height: usize = @as(usize, @intCast(header.maxy)) + 1;
    const columns: usize = @as(usize, @intCast(header.maxx)) + 1;
    // C calls newwin(height, width, 0, 0) and then overwrites the origin and
    // flags from the dump, so the window is created at the origin first.
    const win = try newRegistered(sp, height, columns);
    errdefer sp.delwin(win) catch {};

    win.cury = header.cury;
    win.curx = header.curx;
    win.begy = header.begy;
    win.begx = header.begx;
    win.flags = header.flags & ~window.SUBWIN;
    win.scroll_ok = header.scroll;

    // C keeps `prior` across rows, starting from a blank cell.
    var prior = line.blankCell();
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const raw = (try readLine(reader)) orelse return error.Truncated;
        const txt = textAtNul(raw);
        const parsed = rowNumber(txt) orelse return error.BadRowNumber;
        if (parsed.number != y + 1 or parsed.end >= txt.len or txt[parsed.end] != ':') {
            return error.BadRowNumber;
        }
        readRow(txt[parsed.end + 1 ..], &prior, win.line[y].text, width);
    }

    win.touch();
    return win;
}

/// C scr_dump: write the screen's newscr.
pub fn scrDump(
    sp: *screen.Screen,
    writer: *std.Io.Writer,
    width: WidthFn,
) Error!void {
    const target = sp.newscr orelse return error.NoWindow;
    try putwin(target, writer, width);
}

/// C scr_restore: replace the screen's newscr with a dumped window, resized
/// to the old window's size when they differ.
pub fn scrRestore(
    sp: *screen.Screen,
    reader: *std.Io.Reader,
    width: WidthFn,
) Error!void {
    try replaceWindow(sp, &sp.newscr, reader, width);
}

/// C scr_init: replace the screen's curscr with a dumped window, resized to
/// the old window's size when they differ. The C terminal-capability gate
/// (`caninit`) is not part of this slice; the caller decides to call it.
pub fn scrInit(
    sp: *screen.Screen,
    reader: *std.Io.Reader,
    width: WidthFn,
) Error!void {
    try replaceWindow(sp, &sp.curscr, reader, width);
}

/// C scr_set: run scr_init, then discard newscr and refill it as a copy of
/// curscr.
pub fn scrSet(
    sp: *screen.Screen,
    reader: *std.Io.Reader,
    width: WidthFn,
) Error!void {
    try scrInit(sp, reader, width);
    if (sp.newscr) |old| try sp.delwin(old);
    sp.newscr = try duplicateWindow(sp, sp.curscr.?);
}

/// Open `path` for writing and scr_dump into it.
pub fn scrDumpFile(
    sp: *screen.Screen,
    io: std.Io,
    path: []const u8,
    width: WidthFn,
) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(file, io, &buffer);
    try scrDump(sp, &file_writer.interface, width);
    try file_writer.interface.flush();
}

/// Open `path` for reading and scr_restore from it.
pub fn scrRestoreFile(
    sp: *screen.Screen,
    io: std.Io,
    path: []const u8,
    width: WidthFn,
) !void {
    // Read the whole dump so a long row line is not capped by a file
    // reader's buffer; C's read_txt grows its line without limit.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, sp.allocator, .unlimited);
    defer sp.allocator.free(bytes);
    var reader = std.Io.Reader.fixed(bytes);
    try scrRestore(sp, &reader, width);
}

/// Open `path` for reading and scr_init from it.
pub fn scrInitFile(
    sp: *screen.Screen,
    io: std.Io,
    path: []const u8,
    width: WidthFn,
) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, sp.allocator, .unlimited);
    defer sp.allocator.free(bytes);
    var reader = std.Io.Reader.fixed(bytes);
    try scrInit(sp, &reader, width);
}

/// Open `path` for reading and scr_set from it.
pub fn scrSetFile(
    sp: *screen.Screen,
    io: std.Io,
    path: []const u8,
    width: WidthFn,
) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, sp.allocator, .unlimited);
    defer sp.allocator.free(bytes);
    var reader = std.Io.Reader.fixed(bytes);
    try scrSet(sp, &reader, width);
}

/// C replace_window: load a dump into `slot`, resize it to the window already
/// there, and delete that window. Like C, the old window is deleted even when
/// the dump cannot be read, leaving the slot empty on failure.
fn replaceWindow(
    sp: *screen.Screen,
    slot: *?*window.Window,
    reader: *std.Io.Reader,
    width: WidthFn,
) Error!void {
    const result = getwin(sp, reader, width) catch |err| {
        if (slot.*) |target| {
            sp.delwin(target) catch {};
            slot.* = null;
        }
        return err;
    };
    const target = slot.* orelse {
        slot.* = result;
        return;
    };
    var replacement = result;
    if (replacement.height() != target.height() or
        replacement.width() != target.width())
    {
        replacement = resizeWindow(sp, replacement, target.height(), target.width()) catch |err| {
            sp.delwin(result) catch {};
            sp.delwin(target) catch {};
            slot.* = null;
            return err;
        };
    }
    try sp.delwin(target);
    slot.* = replacement;
}

/// Local stand-in for `wresize`, which is outside this slice: allocate a
/// window of the wanted size, copy the overlapping cells and header fields,
/// and delete the source.
fn resizeWindow(
    sp: *screen.Screen,
    source: *window.Window,
    height: usize,
    columns: usize,
) Error!*window.Window {
    const resized = try newRegistered(sp, height, columns);
    errdefer sp.delwin(resized) catch {};
    resized.begy = source.begy;
    resized.begx = source.begx;
    resized.flags = source.flags;
    resized.scroll_ok = source.scroll_ok;
    resized.cury = @min(source.cury, resized.maxy);
    resized.curx = @min(source.curx, resized.maxx);
    const rows = @min(source.height(), height);
    const overlap = @min(source.width(), columns);
    var y: usize = 0;
    while (y < rows) : (y += 1) {
        @memcpy(resized.line[y].text[0..overlap], source.line[y].text[0..overlap]);
    }
    try sp.delwin(source);
    return resized;
}

/// Local stand-in for `dupwin`, which is outside this slice: a registered
/// window with the same geometry, header fields and cells.
fn duplicateWindow(sp: *screen.Screen, source: *const window.Window) Error!*window.Window {
    const copy = try newRegistered(sp, source.height(), source.width());
    errdefer sp.delwin(copy) catch {};
    copy.cury = source.cury;
    copy.curx = source.curx;
    copy.begy = source.begy;
    copy.begx = source.begx;
    copy.flags = source.flags;
    copy.scroll_ok = source.scroll_ok;
    var y: usize = 0;
    while (y < source.height()) : (y += 1) {
        @memcpy(copy.line[y].text, source.line[y].text);
        copy.line[y].firstchar = source.line[y].firstchar;
        copy.line[y].lastchar = source.line[y].lastchar;
        copy.line[y].oldindex = source.line[y].oldindex;
    }
    return copy;
}

/// Allocate a registered window at the origin. Callers overwrite the origin
/// and flags from the dump, as C getwin does, so the InvalidOrigin branch of
/// Screen.newWindow cannot happen here.
fn newRegistered(sp: *screen.Screen, height: usize, columns: usize) Error!*window.Window {
    return sp.newWindow(height, columns, 0, 0) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidDimensions => error.InvalidDimensions,
        error.InvalidOrigin => unreachable,
    };
}

/// C read_win: parse header lines up to `rows:`.
fn readHeader(reader: *std.Io.Reader) Error!Header {
    var header: Header = .{};
    while (try readLine(reader)) |raw| {
        const txt = textAtNul(raw);
        if (std.mem.eql(u8, txt, "rows:")) return header;
        const equals = std.mem.indexOfScalar(u8, txt, '=') orelse continue;
        const key = txt[0..equals];
        // C's atoi tolerates a carriage return left by a text-mode copy.
        const value = std.mem.trimEnd(u8, txt[equals + 1 ..], "\r");
        const name = if (std.mem.eql(u8, key, "flag")) value else key;
        if (std.mem.eql(u8, name, "_cury")) {
            header.cury = try parseSize(value);
        } else if (std.mem.eql(u8, name, "_curx")) {
            header.curx = try parseSize(value);
        } else if (std.mem.eql(u8, name, "_maxy")) {
            header.maxy = try parseSize(value);
        } else if (std.mem.eql(u8, name, "_maxx")) {
            header.maxx = try parseSize(value);
        } else if (std.mem.eql(u8, name, "_begy")) {
            header.begy = try parseSize(value);
        } else if (std.mem.eql(u8, name, "_begx")) {
            header.begx = try parseSize(value);
        } else if (std.mem.eql(u8, name, "_flags")) {
            header.flags = try parseFlags(value);
        } else if (std.mem.eql(u8, name, "_scroll")) {
            // C's bool parameters become TRUE whatever the value text is.
            header.scroll = true;
        }
        // Every other scr_params name is WINDOW state this slice does not
        // carry; like unknown names from newer versions, it is dropped.
    }
    return error.MissingRows;
}

fn writeField(
    writer: *std.Io.Writer,
    name: []const u8,
    value: line.NCURSES_SIZE_T,
) std.Io.Writer.Error!void {
    // C writes only non-default values.
    if (value == 0) return;
    try writer.print("{s}={d}\n", .{ name, value });
}

fn readLine(reader: *std.Io.Reader) std.Io.Reader.DelimiterError!?[]u8 {
    return reader.takeDelimiter('\n');
}

fn textAtNul(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse text.len];
}

/// C `(NCURSES_SIZE_T) atoi(value)`: a decimal int truncated to the short
/// field. Values that do not fit an int are rejected instead of wrapping.
fn parseSize(value: []const u8) Error!line.NCURSES_SIZE_T {
    const number = std.fmt.parseInt(i32, value, 10) catch return error.InvalidValue;
    return @bitCast(@as(u16, @truncate(@as(u32, @bitCast(number)))));
}

/// C `(short) atoi(value)` for `_flags`.
fn parseFlags(value: []const u8) Error!u16 {
    const number = std.fmt.parseInt(i32, value, 10) catch return error.InvalidValue;
    return @truncate(@as(u32, @bitCast(number)));
}

const RowNumber = struct { number: usize, end: usize };

/// The decimal prefix of a row line, like C strtol: leading space, an
/// optional sign and saturating digits. A sign is parsed so its character is
/// consumed, but a negative row can never match.
fn rowNumber(text: []const u8) ?RowNumber {
    var index: usize = 0;
    while (index < text.len and std.ascii.isWhitespace(text[index])) : (index += 1) {}
    var negative = false;
    if (index < text.len and (text[index] == '+' or text[index] == '-')) {
        negative = text[index] == '-';
        index += 1;
    }
    const digits = index;
    var magnitude: usize = 0;
    while (index < text.len and std.ascii.isDigit(text[index])) : (index += 1) {
        magnitude = magnitude *| 10 +| (text[index] - '0');
    }
    if (index == digits) return null;
    return .{ .number = if (negative) 0 else magnitude, .end = index };
}

/// Scratch buffer for one encoded cell. The longest record is far below the
/// C writer's 1024-byte buffer: 17 attribute names with gutters, one color
/// token and five wide characters of at most eleven bytes each.
const Encoder = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    fn reset(self: *Encoder) void {
        self.len = 0;
    }

    fn text(self: *const Encoder) []const u8 {
        return self.buffer[0..self.len];
    }

    fn byte(self: *Encoder, ch: u8) void {
        std.debug.assert(self.len < self.buffer.len);
        self.buffer[self.len] = ch;
        self.len += 1;
    }

    fn bytes(self: *Encoder, value: []const u8) void {
        std.debug.assert(self.len + value.len <= self.buffer.len);
        @memcpy(self.buffer[self.len..][0..value.len], value);
        self.len += value.len;
    }

    fn print(self: *Encoder, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(self.buffer[self.len..], fmt, args) catch unreachable;
        self.len += written.len;
    }
};

/// C encode_attr: write the attribute block only when the attribute or the
/// color pair changed. `target` is left empty when nothing changed.
fn encodeAttr(
    encoder: *Encoder,
    source_in: attr.attr_t,
    prior_in: attr.attr_t,
    source_color: i32,
    prior_color: i32,
) void {
    const source = source_in & ~attr.A_CHARTEXT;
    const prior = prior_in & ~attr.A_CHARTEXT;
    if (source == prior and source_color == prior_color) return;

    encoder.byte(marker);
    encoder.byte(l_curl);
    var first = true;
    for (attr_names) |entry| {
        if ((source & entry.value) != 0 or
            ((source & attr.flag_mask) == 0 and entry.value == attr.A_NORMAL))
        {
            if (!first) encoder.byte(gutter);
            first = false;
            encoder.bytes(entry.name);
        }
    }
    if (source_color != prior_color) {
        if (!first) encoder.byte(gutter);
        encoder.print("C{d}", .{source_color});
    }
    encoder.byte(r_curl);
}

/// C encode_cell: the attribute delta, the extended-color delta and the wide
/// characters of one cell.
fn encodeCell(encoder: *Encoder, source: cell.NCURSES_CH_T, previous: cell.NCURSES_CH_T) void {
    const source_pair = cchar.getPair(source);
    const previous_pair = cchar.getPair(previous);
    if (previous.attr != source.attr or previous_pair != source_pair) {
        encodeAttr(encoder, source.attr, previous.attr, source_pair, previous_pair);
    }
    if (previous.ext_color != source.ext_color) {
        encoder.print("\\{{C{d}}}", .{source.ext_color});
    }
    for (source.chars, 0..) |ch, n| {
        const uch: u32 = @bitCast(ch);
        if (uch == 0) continue;
        if (n != 0) {
            encoder.byte(marker);
            encoder.byte(append);
        }
        encoder.byte(marker);
        if (uch > 0xffff) {
            encoder.print("U{x:0>8}", .{uch});
        } else if (uch > 0xff) {
            encoder.print("u{x:0>4}", .{uch});
        } else if (uch < 32 or uch >= 127) {
            encoder.print("{o:0>3}", .{uch & 0xff});
        } else switch (uch) {
            ' ' => encoder.bytes("s"),
            marker => encoder.byte(marker),
            else => {
                // C backs over the marker and writes the printable byte.
                encoder.len -= 1;
                encoder.byte(@intCast(uch));
            },
        }
    }
}

/// C decode_attr: apply the attribute block at the front of `source` to
/// `target` and `color`, returning the rest. Unknown tokens are skipped, and
/// a token that consumes nothing advances one byte so malformed input cannot
/// loop as it does in C.
fn decodeAttr(source: []const u8, target: *attr.attr_t, color: *i32) []const u8 {
    var found = false;
    var index: usize = 0;
    while (index < source.len) {
        if (source[index] == marker and index + 1 < source.len and source[index + 1] == l_curl) {
            index += 2;
            found = true;
        } else if (source[index] == r_curl) {
            index += 1;
            found = false;
        } else if (found) {
            var next = index;
            if (source[next] == gutter) {
                next += 1;
            } else if (source[next] == 'C') {
                next += 1;
                var value: i64 = 0;
                while (next < source.len and std.ascii.isDigit(source[next])) : (next += 1) {
                    value = @min(value * 10 + (source[next] - '0'), std.math.maxInt(i32));
                }
                target.* &= ~attr.A_COLOR;
                const pair: attr.chtype = if (value > 256)
                    attr.ColorPair(255)
                else
                    attr.ColorPair(@truncate(@as(u32, @intCast(value))));
                target.* |= pair;
                color.* = @intCast(value);
            } else {
                while (next < source.len and std.ascii.isAlphanumeric(source[next])) : (next += 1) {}
                const token_len = next - index;
                for (attr_names) |entry| {
                    if (token_len == entry.name.len) {
                        if (entry.value != 0) {
                            target.* |= entry.value;
                        } else {
                            target.* = attr.A_NORMAL;
                        }
                        break;
                    }
                }
            }
            index = if (next == index) index + 1 else next;
        } else break;
    }
    return source[index..];
}

/// C decode_char: decode one character record (a plain byte, an escaped
/// marker, or a `\\`, `\\s`, octal, `\\u` or `\\U` escape) and return the rest.
fn decodeChar(source: []const u8, target: *cchar.wchar_t) []const u8 {
    target.* = ' ';
    if (source.len == 0) {
        // C reads the terminating NUL through the default branch.
        target.* = 0;
        return source;
    }
    if (source[0] != marker) {
        target.* = source[0];
        return source[1..];
    }
    if (source.len == 1) return source[1..];

    var base: u8 = 16;
    var limit: usize = 0;
    var digits_at: usize = 2;
    switch (source[1]) {
        append => return source[1..],
        marker => {
            target.* = marker;
            return source[2..];
        },
        's' => {
            target.* = ' ';
            return source[2..];
        },
        '0'...'3' => {
            base = 8;
            limit = 3;
            digits_at = 1;
        },
        'u' => limit = 4,
        'U' => limit = 8,
        else => return source[1..],
    }

    if (limit != 0) {
        target.* = 0;
        var position = digits_at;
        var left = limit;
        while (left > 0) : (left -= 1) {
            const ch: ?u8 = if (position < source.len) source[position] else null;
            position += 1;
            // Wrapping keeps the C int arithmetic (and its overflow) defined.
            target.* = target.* *% @as(cchar.wchar_t, base);
            if (ch) |byte| {
                if (std.mem.indexOfScalar(u8, "0123456789abcdef", byte)) |digit| {
                    if (digit < base) target.* +%= @intCast(digit);
                }
            }
        }
        return source[@min(position, source.len)..];
    }
    return source[1..];
}

/// C decode_cchar: one cell record relative to `fillin`. setcchar failures
/// (negative pair, negative leading width) are ignored as in C, leaving the
/// blank cell.
fn decodeCchar(
    source: []const u8,
    fillin: cell.NCURSES_CH_T,
    target: *cell.NCURSES_CH_T,
    width: WidthFn,
) []const u8 {
    target.* = line.blankCell();
    var color: i32 = fillin.ext_color;
    var attrs: attr.attr_t = fillin.attr;
    var rest = decodeAttr(source, &attrs, &color);

    var chars = std.mem.zeroes([cchar.CCHARW_MAX]cchar.wchar_t);
    var value: cchar.wchar_t = 0;
    rest = decodeChar(rest, &value);
    chars[0] = value;

    var appended: usize = 0;
    while (rest.len >= 2 and rest[0] == marker and rest[1] == append) {
        rest = rest[2..];
        rest = decodeChar(rest, &value);
        appended += 1;
        if (appended < cchar.CCHARW_MAX) chars[appended] = value;
    }

    cchar.setcchar(target, &chars, attrs, color, width) catch {};
    return rest;
}

/// C read_row: decode cells into `target` until the record text ends, then
/// pad the rest of the row with blanks. A wide character's continuation
/// cells are rebuilt, reproducing the C tagging sequence.
fn readRow(
    source: []const u8,
    prior: *cell.NCURSES_CH_T,
    target: []cell.NCURSES_CH_T,
    width: WidthFn,
) void {
    var rest = source;
    var index: usize = 0;
    var remaining: isize = @intCast(target.len);
    while (rest.len != 0 and remaining > 0) {
        rest = decodeCchar(rest, prior.*, &target[index], width);
        const char_width = width(target[index].chars[0]);
        if (char_width > 1) {
            const extra: usize = @intCast(char_width - 1);
            cchar.setWidecExt(&target[index], 0);
            var n: usize = 1;
            while (n <= extra) : (n += 1) {
                // C writes past the row end when a wide character sits in the
                // last column; stop at the row instead.
                if (index + n < target.len) {
                    target[index + n] = target[index];
                    // C retags the base cell each time, not the copy.
                    cchar.setWidecExt(&target[index], @intCast(n));
                }
            }
            index += extra;
            remaining -= @intCast(extra);
        }
        // C copies the cell the cursor stopped on, which for a wide character
        // is the last continuation cell.
        prior.* = target[@min(index, target.len - 1)];
        index += 1;
        remaining -= 1;
    }
    while (remaining > 0) : (remaining -= 1) {
        target[index] = line.blankCell();
        index += 1;
    }
}

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

/// Deterministic stand-in for wcwidth, shared with the cchar tests' policy:
/// control characters are -1, combining marks are 0, CJK ideographs are 2.
fn testWidth(ch: cell.wchar_t) c_int {
    if (ch == 0) return 0;
    if (ch < 0x20 or (ch >= 0x7f and ch < 0xa0)) return -1;
    if (ch >= 0x0300 and ch <= 0x036f) return 0;
    if (ch >= 0x4e00 and ch <= 0x9fff) return 2;
    return 1;
}

test "putwin then getwin round trips geometry, cursor and cells" {
    const sp = try screen.newterm(testing.allocator, 8, 10);
    defer screen.delscreen(sp);

    const source = try sp.newWindow(4, 5, 2, 3);
    source.cury = 3;
    source.curx = 4;
    source.scrollok(true);

    var bold = charCell('B');
    bold.attr = attr.A_BOLD;
    try source.setCell(0, 0, bold);

    var paired = charCell('P');
    paired.attr = attr.A_UNDERLINE | attr.A_REVERSE;
    cchar.setPair(&paired, 9);
    try source.setCell(1, 2, paired);

    var combining = charCell('e');
    combining.chars[1] = 0x0301;
    try source.setCell(3, 4, combining);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try putwin(source, &out.writer, testWidth);

    var reader = std.Io.Reader.fixed(out.written());
    const restored = try getwin(sp, &reader, testWidth);
    defer sp.delwin(restored) catch {};

    try testing.expectEqual(source.height(), restored.height());
    try testing.expectEqual(source.width(), restored.width());
    try testing.expectEqual(source.begy, restored.begy);
    try testing.expectEqual(source.begx, restored.begx);
    try testing.expectEqual(source.cury, restored.cury);
    try testing.expectEqual(source.curx, restored.curx);
    try testing.expectEqual(source.flags, restored.flags);
    try testing.expectEqual(source.scroll_ok, restored.scroll_ok);
    for (0..source.height()) |y| {
        for (0..source.width()) |x| {
            try testing.expectEqual(try source.getCell(y, x), try restored.getCell(y, x));
        }
    }
}

test "scr_dump then scr_restore round trips attrs and pairs" {
    const sp = try screen.newterm(testing.allocator, 3, 6);
    defer screen.delscreen(sp);
    const win = sp.newscr.?;
    win.cury = 2;
    win.curx = 5;
    win.scrollok(true);

    var bold = charCell('B');
    bold.attr = attr.A_BOLD;
    try win.setCell(0, 0, bold);

    var colored = charCell('C');
    colored.attr = attr.A_REVERSE | attr.A_UNDERLINE;
    cchar.setPair(&colored, 6);
    try win.setCell(1, 1, colored);

    // An extended pair beyond the 8-bit attribute field.
    var extended = charCell('W');
    cchar.setPair(&extended, 300);
    try win.setCell(2, 5, extended);

    var expected: [3][6]cell.NCURSES_CH_T = undefined;
    for (0..3) |y| {
        for (0..6) |x| expected[y][x] = try win.getCell(y, x);
    }

    var dump: std.Io.Writer.Allocating = .init(testing.allocator);
    defer dump.deinit();
    try scrDump(sp, &dump.writer, testWidth);

    // Overwrite the screen, then bring the dump back.
    for (0..3) |y| {
        for (0..6) |x| try win.setCell(y, x, charCell('z'));
    }
    win.cury = 0;
    win.curx = 0;
    win.scrollok(false);

    var reader = std.Io.Reader.fixed(dump.written());
    try scrRestore(sp, &reader, testWidth);

    const restored = sp.newscr.?;
    try testing.expectEqual(@as(usize, 3), restored.height());
    try testing.expectEqual(@as(usize, 6), restored.width());
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 2), restored.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), restored.curx);
    try testing.expect(restored.scroll_ok);
    for (0..3) |y| {
        for (0..6) |x| {
            try testing.expectEqual(expected[y][x], try restored.getCell(y, x));
        }
    }
}

test "2 by 3 dump text matches the C writer byte for byte" {
    const sp = try screen.newterm(testing.allocator, 24, 80);
    defer screen.delscreen(sp);
    const win = try sp.newWindow(2, 3, 0, 0);
    defer sp.delwin(win) catch {};

    try win.setCell(0, 0, charCell('A'));
    var bold = charCell('B');
    bold.attr = attr.A_BOLD;
    try win.setCell(0, 1, bold);
    try win.setCell(0, 2, charCell('C'));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try putwin(win, &out.writer, testWidth);

    // Derived line by line from putwin/encode_cell in lib_screen.c:
    //  - my_magic, then curses_version() (here version_text) and "\n".
    //  - scr_params in order: the only carried fields are _cury, _curx,
    //    _maxy, _maxx, _begy, _begx and _flags; zero values are skipped, so
    //    here only _maxy and _maxx are written. _attrs, _bkgd, the booleans,
    //    _delay, the pad fields, _yoffset, _bkgrnd and _color are not carried
    //    by this WINDOW, so nothing is written for them (C would add
    //    _bkgrnd=\s for a blank background cell).
    //  - "rows:".
    //  - Row 1, last_cell zeroed: "A" (plain byte, marker overwritten);
    //    "\{BOLD}B" (attr changed to BOLD); "\{NORMAL}C" (attr changed back
    //    to normal, which the encoder spells NORMAL). Row prefix "1:".
    //  - Row 2: every cell is blank and equal to the previous one, so only
    //    the character record "\s" is written for each. Row prefix "2:".
    const expected =
        "\x88\x88\x88\x88" ++ "zcurses 6.4.0\n" ++
        "_maxy=1\n" ++
        "_maxx=2\n" ++
        "rows:\n" ++
        "1:A\\{BOLD}B\\{NORMAL}C\n" ++
        "2:\\s\\s\\s\n";
    try testing.expectEqualStrings(expected, out.written());
}

test "truncated and malformed dumps are rejected with typed errors" {
    const sp = try screen.newterm(testing.allocator, 24, 80);
    defer screen.delscreen(sp);

    {
        var reader = std.Io.Reader.fixed("\x88\x88");
        try testing.expectError(error.Truncated, getwin(sp, &reader, testWidth));
    }
    {
        // No magic: the old binary format is not supported.
        var reader = std.Io.Reader.fixed("plain text");
        try testing.expectError(error.UnsupportedFormat, getwin(sp, &reader, testWidth));
    }
    {
        var reader = std.Io.Reader.fixed(magic);
        try testing.expectError(error.MissingRows, getwin(sp, &reader, testWidth));
    }
    {
        var reader = std.Io.Reader.fixed(magic ++ "_maxy=x\n_maxx=2\nrows:\n");
        try testing.expectError(error.InvalidValue, getwin(sp, &reader, testWidth));
    }
    {
        var reader = std.Io.Reader.fixed(magic ++ "_maxy=0\n_maxx=2\nrows:\n");
        try testing.expectError(error.InvalidDimensions, getwin(sp, &reader, testWidth));
    }
    {
        var reader = std.Io.Reader.fixed(magic ++ "_maxy=1\n_maxx=2\n");
        try testing.expectError(error.MissingRows, getwin(sp, &reader, testWidth));
    }
    {
        // Second row line missing.
        var reader = std.Io.Reader.fixed(magic ++ "_maxy=1\n_maxx=2\nrows:\n1:\\s\\s\n");
        try testing.expectError(error.Truncated, getwin(sp, &reader, testWidth));
    }
    {
        // Row number does not match its position.
        var reader = std.Io.Reader.fixed(magic ++ "_maxy=1\n_maxx=2\nrows:\n1:\\s\\s\n3:\\s\\s\n");
        try testing.expectError(error.BadRowNumber, getwin(sp, &reader, testWidth));
    }
    {
        // Row line without a colon.
        var reader = std.Io.Reader.fixed(magic ++ "_maxy=1\n_maxx=2\nrows:\n1\\s\\s\n");
        try testing.expectError(error.BadRowNumber, getwin(sp, &reader, testWidth));
    }
    {
        // A header field beyond the short range truncates like C to a
        // negative index, which is out of range.
        var reader = std.Io.Reader.fixed(magic ++ "_maxy=32768\n_maxx=2\nrows:\n");
        try testing.expectError(error.InvalidDimensions, getwin(sp, &reader, testWidth));
    }
}

test "C-only header fields are accepted and dropped" {
    const sp = try screen.newterm(testing.allocator, 24, 80);
    defer screen.delscreen(sp);

    const dump = magic ++
        "_maxy=1\n" ++
        "_maxx=1\n" ++
        "_attrs=\\{BOLD}\n" ++
        "_bkgd=\\s\n" ++
        "flag=_use_keypad\n" ++
        "_delay=10\n" ++
        "_bkgrnd=\\s\n" ++
        "_color=7\n" ++
        "rows:\n" ++
        "1:\\s\\s\n" ++
        "2:\\s\\s\n";
    var reader = std.Io.Reader.fixed(dump);
    const win = try getwin(sp, &reader, testWidth);
    defer sp.delwin(win) catch {};

    // The fields this WINDOW cannot hold are gone, but the cells load.
    try testing.expectEqual(@as(usize, 2), win.height());
    try testing.expectEqual(@as(usize, 2), win.width());
    try testing.expectEqual(line.blankCell(), try win.getCell(0, 0));
    try testing.expect(!win.scroll_ok);
}

test "scr_init replaces curscr and scr_set copies it into newscr" {
    const sp = try screen.newterm(testing.allocator, 4, 5);
    defer screen.delscreen(sp);

    const source = try sp.newWindow(4, 5, 0, 0);
    defer sp.delwin(source) catch {};
    var glyph = charCell('Q');
    glyph.attr = attr.A_BOLD;
    cchar.setPair(&glyph, 3);
    try source.setCell(2, 3, glyph);

    var dump: std.Io.Writer.Allocating = .init(testing.allocator);
    defer dump.deinit();
    try putwin(source, &dump.writer, testWidth);

    var first = std.Io.Reader.fixed(dump.written());
    try scrInit(sp, &first, testWidth);
    try testing.expectEqual(glyph, try sp.curscr.?.getCell(2, 3));

    var second = std.Io.Reader.fixed(dump.written());
    try scrSet(sp, &second, testWidth);
    try testing.expectEqual(glyph, try sp.curscr.?.getCell(2, 3));
    try testing.expectEqual(glyph, try sp.newscr.?.getCell(2, 3));
    try testing.expect(sp.newscr.? != sp.curscr.?);
}

test "scr_restore resizes a smaller dump to the screen window" {
    const sp = try screen.newterm(testing.allocator, 4, 5);
    defer screen.delscreen(sp);

    const small = try sp.newWindow(2, 3, 1, 1);
    defer sp.delwin(small) catch {};
    try small.setCell(0, 0, charCell('S'));

    var dump: std.Io.Writer.Allocating = .init(testing.allocator);
    defer dump.deinit();
    try putwin(small, &dump.writer, testWidth);

    var reader = std.Io.Reader.fixed(dump.written());
    try scrRestore(sp, &reader, testWidth);

    const restored = sp.newscr.?;
    try testing.expectEqual(@as(usize, 4), restored.height());
    try testing.expectEqual(@as(usize, 5), restored.width());
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), restored.begy);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 1), restored.begx);
    try testing.expectEqual(charCell('S'), try restored.getCell(0, 0));
}

test "a failed scr_restore leaves the newscr slot empty like C" {
    const sp = try screen.newterm(testing.allocator, 4, 5);
    defer screen.delscreen(sp);

    var reader = std.Io.Reader.fixed(magic);
    try testing.expectError(error.MissingRows, scrRestore(sp, &reader, testWidth));
    // replace_window deletes the target even when getwin fails.
    try testing.expectEqual(@as(?*window.Window, null), sp.newscr);
}

test "file path wrappers dump and restore through the filesystem" {
    const sp = try screen.newterm(testing.allocator, 5, 7);
    defer screen.delscreen(sp);
    const win = sp.newscr.?;

    var glyph = charCell('F');
    glyph.attr = attr.A_BOLD;
    cchar.setPair(&glyph, 4);
    try win.setCell(1, 2, glyph);
    win.cury = 3;
    win.curx = 4;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(
        testing.allocator,
        ".zig-cache/tmp/{s}/screen.dump",
        .{tmp.sub_path[0..]},
    );
    defer testing.allocator.free(path);

    try scrDumpFile(sp, testing.io, path, testWidth);
    try win.setCell(1, 2, line.blankCell());
    try scrRestoreFile(sp, testing.io, path, testWidth);

    try testing.expectEqual(glyph, try sp.newscr.?.getCell(1, 2));
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), sp.newscr.?.cury);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), sp.newscr.?.curx);
}

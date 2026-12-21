//! Minimal cooked line reader for wgetnstr.
//! Mirrors the editing loop of ncurses/base/lib_getstr.c: bytes are collected
//! until a newline, backspace deletes the previous byte and accepted bytes
//! are echoed through an injected writer when echo is on.
//!
//! The window is caller state: the buffer is supplied by the caller and echo
//! is a writer callback, so nothing here touches a WINDOW.

const std = @import("std");

/// Read one edited line from `reader` into `buffer` and return it without
/// the newline.
///
/// `reader` is any type with `readByte() !?u8`, returning null at end of
/// input; `writer` is any type with `write(u8)` used for echo when `echo` is
/// true. Both '\n' and '\r' end the line (C wgetnstr accepts either), 0x08
/// and DEL delete the last byte, and bytes past the buffer length are
/// dropped, as C beeps and ignores them.
pub fn readLine(
    buffer: []u8,
    reader: anytype,
    writer: anytype,
    echo: bool,
) ![]u8 {
    var length: usize = 0;
    while (true) {
        const ch = try reader.readByte() orelse return error.EndOfStream;
        switch (ch) {
            '\n', '\r' => return buffer[0..length],
            '\x08', 0x7f => {
                if (length > 0) {
                    length -= 1;
                    if (echo) eraseEcho(writer);
                }
            },
            else => {
                if (length == buffer.len) continue;
                buffer[length] = ch;
                length += 1;
                if (echo) writer.write(ch);
            },
        }
    }
}

/// Erase the last echoed byte: back up, overwrite with a space, back up again.
fn eraseEcho(writer: anytype) void {
    writer.write('\x08');
    writer.write(' ');
    writer.write('\x08');
}

const Bytes = struct {
    data: []const u8,
    pos: usize = 0,

    fn readByte(self: *Bytes) !?u8 {
        if (self.pos == self.data.len) return null;
        const byte = self.data[self.pos];
        self.pos += 1;
        return byte;
    }
};

const Capture = struct {
    bytes: [32]u8 = undefined,
    len: usize = 0,

    fn write(self: *Capture, ch: u8) void {
        self.bytes[self.len] = ch;
        self.len += 1;
    }

    fn slice(self: *const Capture) []const u8 {
        return self.bytes[0..self.len];
    }
};

test "reads a line without its newline and echoes it" {
    var reader = Bytes{ .data = "hello\nworld\n" };
    var writer = Capture{};
    var buffer: [8]u8 = undefined;

    const first = try readLine(&buffer, &reader, &writer, true);
    try std.testing.expectEqualStrings("hello", first);
    try std.testing.expectEqualStrings("hello", writer.slice());

    const second = try readLine(&buffer, &reader, &writer, true);
    try std.testing.expectEqualStrings("world", second);
    try std.testing.expectEqualStrings("helloworld", writer.slice());
}

test "backspace deletes the last byte and echoes an erase" {
    var reader = Bytes{ .data = "ab\x7f\x7f\x7fc\n" };
    var writer = Capture{};
    var buffer: [8]u8 = undefined;

    const line = try readLine(&buffer, &reader, &writer, true);
    try std.testing.expectEqualStrings("c", line);
    // Two deletes had something to erase; the delete on an empty line did not.
    try std.testing.expectEqualStrings("ab\x08 \x08\x08 \x08c", writer.slice());
}

test "echo off leaves the writer untouched" {
    var reader = Bytes{ .data = "ab\x7fc\r" };
    var writer = Capture{};
    var buffer: [8]u8 = undefined;

    const line = try readLine(&buffer, &reader, &writer, false);
    try std.testing.expectEqualStrings("ac", line);
    try std.testing.expectEqual(@as(usize, 0), writer.len);
}

test "carriage return also ends the line" {
    var reader = Bytes{ .data = "x\r" };
    var writer = Capture{};
    var buffer: [8]u8 = undefined;

    try std.testing.expectEqualStrings("x", try readLine(&buffer, &reader, &writer, false));
}

test "bytes past the buffer length are dropped" {
    var reader = Bytes{ .data = "abcd\n" };
    var writer = Capture{};
    var buffer: [2]u8 = undefined;

    try std.testing.expectEqualStrings("ab", try readLine(&buffer, &reader, &writer, false));
}

test "end of input before a newline is an error" {
    var reader = Bytes{ .data = "abc" };
    var writer = Capture{};
    var buffer: [8]u8 = undefined;

    try std.testing.expectError(error.EndOfStream, readLine(&buffer, &reader, &writer, false));
}

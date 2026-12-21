//! wgetch over an injected byte source.
//! Mirrors the non-keypad, non-timeout paths of ncurses/base/lib_getch.c:
//! interpreted bytes in the FIFO come back first, cooked mode fills the FIFO
//! from an edited line, and otherwise one byte is read, echoed and CR is
//! mapped to LF when the screen nl flag is set.
//!
//! The window is caller state here: refreshing before a blocking read and
//! echoing bytes are injected callbacks, so pads simply pass no echo.

const std = @import("std");
const fifo = @import("fifo.zig");
const getstr = @import("getstr.zig");
const screen = @import("../core/screen.zig");
const Screen = screen.Screen;

/// C KEY_MIN: the first function key code.
pub const KEY_MIN: i32 = 0x101;
/// C KEY_BACKSPACE: echoed as a plain backspace.
pub const KEY_BACKSPACE: i32 = 0x107;

/// A source failure: a read error or a non-blocking descriptor.
pub const ReadError = error{ ReadFailed, WouldBlock };

/// One byte of input, or null at end of file.
pub const ReadByteFn = *const fn (ctx: *anyopaque) ReadError!?u8;

/// An injected byte source: the read function and its context pointer.
pub const ByteSource = struct {
    ctx: *anyopaque,
    readByteFn: ReadByteFn,

    /// The next input byte, or null at end of file.
    pub fn readByte(self: ByteSource) ReadError!?u8 {
        return self.readByteFn(self.ctx);
    }
};

/// A byte source over a file descriptor, using std.posix.read.
pub const FdSource = struct {
    fd: std.posix.fd_t,

    /// The source view of this descriptor. The FdSource must outlive it.
    pub fn source(self: *FdSource) ByteSource {
        return .{ .ctx = self, .readByteFn = readFdByte };
    }

    fn readFdByte(ctx: *anyopaque) ReadError!?u8 {
        const self: *const FdSource = @ptrCast(@alignCast(ctx));
        var byte: [1]u8 = undefined;
        const count = std.posix.read(self.fd, &byte) catch |err| switch (err) {
            error.WouldBlock => return error.WouldBlock,
            else => return error.ReadFailed,
        };
        if (count == 0) return null;
        return byte[0];
    }
};

/// Echo output: accepted bytes are written here.
pub const EchoFn = *const fn (ctx: *anyopaque, ch: u8) void;

/// An injected echo target: the write function and its context pointer.
pub const EchoSink = struct {
    ctx: *anyopaque,
    writeFn: EchoFn,

    pub fn write(self: EchoSink, ch: u8) void {
        self.writeFn(self.ctx, ch);
    }
};

/// An injected refresh: flushes pending output before a blocking read.
pub const RefreshFn = *const fn (ctx: *anyopaque) void;

/// A refresh callback and its context pointer.
pub const Refresh = struct {
    ctx: *anyopaque,
    refreshFn: RefreshFn,

    pub fn run(self: Refresh) void {
        self.refreshFn(self.ctx);
    }
};

/// C echo handling for one returned value: KEY_BACKSPACE displays as a plain
/// backspace, and key codes at or above KEY_MIN are never echoed.
pub fn echoKey(sink: EchoSink, ch: i32) void {
    const backup: i32 = if (ch == KEY_BACKSPACE) '\x08' else ch;
    if (backup < 0 or backup >= KEY_MIN) return;
    const byte = std.math.cast(u8, backup) orelse return;
    sink.write(byte);
}

/// Everything wgetch needs from its caller: the screen flags, the pushback
/// FIFO, the byte source and the window callbacks.
pub const Input = struct {
    screen: *Screen,
    fifo: *fifo.Fifo,
    source: ByteSource,
    /// Flush pending output before blocking (C recur_wrefresh).
    refresh: ?Refresh = null,
    /// Echo accepted bytes; leave unset for a pad, which C never echoes.
    echo: ?EchoSink = null,
};

/// A source failure or an exhausted source.
pub const GetchError = ReadError || error{EndOfStream};

/// C wgetch: return the next input byte as an int, or error.EndOfStream when
/// the source is exhausted.
pub fn wgetch(input: *Input) GetchError!i32 {
    const sp = input.screen;

    // C cooked_key_in_fifo(): an interpreted byte is already queued.
    if (input.fifo.cookedKeyInFifo()) {
        runRefresh(input);
        return input.fifo.pull() orelse return error.EndOfStream;
    }

    // C cooked mode: neither raw nor cbreak, so read a whole edited line and
    // replay it through the FIFO.
    if (!sp.raw and !sp.cbreak and input.fifo.head < 0) {
        runRefresh(input);
        var buffer: [fifo.MAXCOLUMNS]u8 = undefined;
        const line = try getstr.readLine(&buffer, input.source, LineEcho{ .input = input }, sp.echo);
        // C ungetches the newline first and then the line in reverse, so the
        // FIFO replays it front to back.
        const newline = input.fifo.ungetch('\n');
        std.debug.assert(newline);
        var i = line.len;
        while (i > 0) {
            i -= 1;
            std.debug.assert(input.fifo.ungetch(line[i]));
        }
        return input.fifo.pull() orelse return error.EndOfStream;
    }

    runRefresh(input);

    // C: if (head == -1) fifo_push(); ch = fifo_pull();
    if (input.fifo.head < 0) {
        const byte = try input.source.readByte() orelse return error.EndOfStream;
        // An empty ring always has room: head -1 implies tail 0.
        std.debug.assert(input.fifo.push(byte));
    }
    const ch: i32 = input.fifo.pull() orelse return error.EndOfStream;

    // C echoes before translating CR, so a carriage return still shows as
    // itself while the returned value becomes a newline.
    if (sp.echo) {
        if (input.echo) |sink| echoKey(sink, ch);
    }

    if (ch == '\r' and sp.nl) return '\n';
    return ch;
}

fn runRefresh(input: *Input) void {
    if (input.refresh) |refresh| refresh.run();
}

/// Routes the cooked line editor's echo through the input's echo sink.
const LineEcho = struct {
    input: *Input,

    pub fn write(self: LineEcho, ch: u8) void {
        if (self.input.echo) |sink| sink.write(ch);
    }
};

const Script = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn read(self: *Script) ReadError!?u8 {
        if (self.pos == self.bytes.len) return null;
        const byte = self.bytes[self.pos];
        self.pos += 1;
        return byte;
    }

    fn readFn(ctx: *anyopaque) ReadError!?u8 {
        const self: *Script = @ptrCast(@alignCast(ctx));
        return self.read();
    }

    fn source(self: *Script) ByteSource {
        return .{ .ctx = self, .readByteFn = readFn };
    }
};

const Capture = struct {
    bytes: [32]u8 = undefined,
    len: usize = 0,

    fn write(self: *Capture, ch: u8) void {
        self.bytes[self.len] = ch;
        self.len += 1;
    }

    fn writeFn(ctx: *anyopaque, ch: u8) void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.write(ch);
    }

    fn sink(self: *Capture) EchoSink {
        return .{ .ctx = self, .writeFn = writeFn };
    }

    fn slice(self: *const Capture) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn testScreen() !*Screen {
    return screen.newterm(std.testing.allocator, 24, 80);
}

test "scripted source bytes come back through wgetch" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "ab" };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source() };

    try std.testing.expectEqual(@as(i32, 'a'), try wgetch(&input));
    try std.testing.expectEqual(@as(i32, 'b'), try wgetch(&input));
    try std.testing.expectError(error.EndOfStream, wgetch(&input));
}

test "an ungetch byte is reread before the source" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var ring = fifo.Fifo{};
    try std.testing.expect(ring.ungetch('X'));
    var script = Script{ .bytes = "a" };
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source() };

    try std.testing.expectEqual(@as(i32, 'X'), try wgetch(&input));
    try std.testing.expectEqual(@as(i32, 'a'), try wgetch(&input));
}

test "CR maps to LF only when nl is on" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var ring = fifo.Fifo{};
    var script = Script{ .bytes = "\r" };
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source() };

    sp.nl = true;
    try std.testing.expectEqual(@as(i32, '\n'), try wgetch(&input));

    var second_ring = fifo.Fifo{};
    var second_script = Script{ .bytes = "\r" };
    var second = Input{ .screen = sp, .fifo = &second_ring, .source = second_script.source() };

    sp.nl = false;
    try std.testing.expectEqual(@as(i32, '\r'), try wgetch(&second));
}

test "echo writes the returned byte and translates KEY_BACKSPACE" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var capture = Capture{};
    var ring = fifo.Fifo{};
    var script = Script{ .bytes = "a" };
    var input = Input{
        .screen = sp,
        .fifo = &ring,
        .source = script.source(),
        .echo = capture.sink(),
    };

    try std.testing.expectEqual(@as(i32, 'a'), try wgetch(&input));
    try std.testing.expectEqualStrings("a", capture.slice());

    // Key codes never reach the terminal except as the backspace translation.
    echoKey(capture.sink(), KEY_BACKSPACE);
    echoKey(capture.sink(), KEY_MIN);
    try std.testing.expectEqualStrings("a\x08", capture.slice());
}

test "cooked mode reads an edited line and replays it" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    // newterm defaults: cooked, echo and nl on.

    var capture = Capture{};
    var ring = fifo.Fifo{};
    var script = Script{ .bytes = "ab\x7fc\r" };
    var input = Input{
        .screen = sp,
        .fifo = &ring,
        .source = script.source(),
        .echo = capture.sink(),
    };

    // The line editor turns "ab<del>c" into "ac"; wgetch replays it with the
    // newline CR was translated to.
    try std.testing.expectEqual(@as(i32, 'a'), try wgetch(&input));
    try std.testing.expectEqual(@as(i32, 'c'), try wgetch(&input));
    try std.testing.expectEqual(@as(i32, '\n'), try wgetch(&input));
    try std.testing.expectError(error.EndOfStream, wgetch(&input));

    // The echo capture shows the erase sequence for the deleted byte.
    try std.testing.expectEqualStrings("ab\x08 \x08c", capture.slice());
}

test "refresh runs before a blocking read" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    const Marker = struct {
        fn run(ctx: *anyopaque) void {
            const flag: *bool = @ptrCast(@alignCast(ctx));
            flag.* = true;
        }
    };

    var refreshed = false;
    var script = Script{ .bytes = "a" };
    var ring = fifo.Fifo{};
    var input = Input{
        .screen = sp,
        .fifo = &ring,
        .source = script.source(),
        .refresh = .{ .ctx = &refreshed, .refreshFn = Marker.run },
    };

    _ = try wgetch(&input);
    try std.testing.expect(refreshed);
}

test "an empty source is an error" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "" };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source() };

    try std.testing.expectError(error.EndOfStream, wgetch(&input));
}

test "fd source reads through std.posix.read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bytes", .data = "hi" });
    const file = try tmp.dir.openFile(std.testing.io, "bytes", .{});
    defer file.close(std.testing.io);

    var fd_source = FdSource{ .fd = file.handle };
    const source = fd_source.source();
    try std.testing.expectEqual(@as(?u8, 'h'), try source.readByte());
    try std.testing.expectEqual(@as(?u8, 'i'), try source.readByte());
    try std.testing.expectEqual(@as(?u8, null), try source.readByte());
}

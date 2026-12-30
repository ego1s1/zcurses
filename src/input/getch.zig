//! wgetch over an injected byte source.
//! Mirrors ncurses/base/lib_getch.c: interpreted bytes in the FIFO come back
//! first, cooked mode fills the FIFO from an edited line, a window delay or
//! half-delay tick times the wait for input, and otherwise one byte is read,
//! echoed and CR is mapped to LF when the screen nl flag is set.
//!
//! The window is caller state here: refreshing before a blocking read and
//! echoing bytes are injected callbacks, so pads simply pass no echo.

const std = @import("std");
const fifo = @import("fifo.zig");
const getstr = @import("getstr.zig");
const mouse = @import("mouse.zig");
const options = @import("options.zig");
const tries = @import("tries.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");
const sigwinch = @import("../tty/sigwinch.zig");
const Screen = screen.Screen;

/// C KEY_MIN: the first function key code.
pub const KEY_MIN: i32 = tries.KEY_MIN;
/// C KEY_BACKSPACE: echoed as a plain backspace.
pub const KEY_BACKSPACE: i32 = tries.KEY_BACKSPACE;
/// C ESCDELAY: the default wait for the rest of a key sequence.
pub const ESCDELAY: i32 = 1000;

/// A source failure: a read error or a non-blocking descriptor.
/// `Interrupted` is EINTR: std.posix.read/poll retry it internally, which
/// would swallow SIGWINCH forever, so the fd source below uses raw calls
/// and surfaces it; checkResize turns it into KEY_RESIZE.
pub const ReadError = error{ ReadFailed, WouldBlock, Interrupted };

extern "c" fn read(fd: std.posix.fd_t, buf: [*]u8, count: usize) isize;
extern "c" fn poll(fds: [*]std.posix.pollfd, nfds: std.posix.nfds_t, timeout: c_int) c_int;

fn errnoIs(comptime err: anytype) bool {
    return std.c._errno().* == @as(c_int, @intFromEnum(err));
}

/// One byte of input, or null at end of file.
pub const ReadByteFn = *const fn (ctx: *anyopaque) ReadError!?u8;

/// One readiness step on a source: wait until a byte can be read or
/// `timeout_ms` elapses. A negative timeout waits forever. Returns true when
/// a byte is waiting and false when the wait timed out.
pub const WaitFn = *const fn (ctx: *anyopaque, timeout_ms: i32) ReadError!bool;

/// An injected byte source: the read function, an optional readiness wait
/// and their context pointer.
pub const ByteSource = struct {
    ctx: *anyopaque,
    readByteFn: ReadByteFn,
    /// Leave unset for a source that blocks in readByte instead of waiting.
    waitFn: ?WaitFn = null,

    /// The next input byte, or null at end of file.
    pub fn readByte(self: ByteSource) ReadError!?u8 {
        return self.readByteFn(self.ctx);
    }

    /// Wait up to `timeout_ms` for a byte, forever when negative. A source
    /// without a wait function reports readable immediately.
    pub fn waitReadable(self: ByteSource, timeout_ms: i32) ReadError!bool {
        if (self.waitFn) |wait| return wait(self.ctx, timeout_ms);
        return true;
    }
};

/// A byte source over a file descriptor, using std.posix.read and poll.
pub const FdSource = struct {
    fd: std.posix.fd_t,

    /// The source view of this descriptor. The FdSource must outlive it.
    pub fn source(self: *FdSource) ByteSource {
        return .{ .ctx = self, .readByteFn = readFdByte, .waitFn = waitFdReadable };
    }

    fn readFdByte(ctx: *anyopaque) ReadError!?u8 {
        const self: *const FdSource = @ptrCast(@alignCast(ctx));
        var byte: [1]u8 = undefined;
        // Raw read, not std.posix.read: the std wrapper retries EINTR,
        // which would hide SIGWINCH from checkResize forever.
        const count = read(self.fd, &byte, 1);
        if (count < 0) {
            if (errnoIs(std.c.E.INTR)) return error.Interrupted;
            if (errnoIs(std.c.E.AGAIN)) return error.WouldBlock;
            return error.ReadFailed;
        }
        if (count == 0) return null;
        return byte[0];
    }

    /// C _nc_timed_wait over poll: any descriptor activity, hangup included,
    /// counts so the following read sees EOF or the error.
    fn waitFdReadable(ctx: *anyopaque, timeout_ms: i32) ReadError!bool {
        const self: *const FdSource = @ptrCast(@alignCast(ctx));
        var fds = [1]std.posix.pollfd{.{
            .fd = self.fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        // Raw poll for the same EINTR reason as readFdByte.
        const ready = poll(&fds, 1, timeout_ms);
        if (ready < 0) {
            if (errnoIs(std.c.E.INTR)) return error.Interrupted;
            return error.ReadFailed;
        }
        return ready != 0;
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

/// A resize hook: `pendingFn` reports whether a resize is waiting (clearing
/// its own flag), `applyFn` performs the deferred resize work.
pub const ResizePendingFn = *const fn (ctx: *anyopaque) bool;
pub const ResizeApplyFn = *const fn (ctx: *anyopaque) void;

pub const Resize = struct {
    ctx: *anyopaque,
    pendingFn: ResizePendingFn,
    applyFn: ResizeApplyFn,

    pub fn pending(self: Resize) bool {
        return self.pendingFn(self.ctx);
    }

    pub fn apply(self: Resize) void {
        self.applyFn(self.ctx);
    }
};

/// Everything wgetch needs from its caller: the screen flags, the pushback
/// FIFO, the byte source, the window delay state and the window callbacks.
pub const Input = struct {
    screen: *Screen,
    fifo: *fifo.Fifo,
    source: ByteSource,
    /// The window whose delay and notimeout state gates a timed wait.
    window: *window.Window,
    /// C SCREEN._cbreak half-delay tick, set by halfdelay(t).
    halfdelay: options.HalfDelay = .{},
    /// Flush pending output before blocking (C recur_wrefresh).
    refresh: ?Refresh = null,
    /// Echo accepted bytes; leave unset for a pad, which C never echoes.
    echo: ?EchoSink = null,
    /// C win->_use_keypad: interpret input through `trie`. The merged WINDOW
    /// has no keypad field, so the context carries it beside the delay state.
    keypad: bool = false,
    /// The key sequence trie from tries.initFromTermtype or define_key. The
    /// merged SCREEN has no _keytry, so the context carries the pointer.
    trie: ?*tries.Trie = null,
    /// C ESCDELAY: milliseconds to wait for the rest of a key sequence.
    escdelay: i32 = ESCDELAY,
    /// C check_sigwinch hook: a pending terminal resize becomes KEY_RESIZE.
    /// Leave unset to watch only the SIGWINCH flag.
    resize: ?Resize = null,
    /// Mouse reporting state. When set and its mask enables reporting, the
    /// X10 and SGR 1006 reports for its injected mode are decoded from the
    /// unified queue and KEY_MOUSE is returned with the event queued.
    mouse: ?*mouse.MouseState = null,
};

/// A source failure, an exhausted source or an expired wait.
pub const GetchError = ReadError || error{ EndOfStream, Timeout };

/// C wgetch: return the next input byte as an int, error.Timeout when a
/// timed wait expires, or error.EndOfStream when the source is exhausted.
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

    // C _nc_mouse_inline: the kmous prefix is matched by the key trie and
    // the mouse code reads the rest of the report. With the unified queue
    // the report bytes are already in the FIFO, so mouse.zig decodes them
    // from there and wgetch only returns KEY_MOUSE with the event queued.
    if (input.mouse) |state| {
        if (state.isReporting()) {
            if (try mouseKey(input, state)) |key| return finish(input, key);
        }
    }

    // C kgetch runs when win->_use_keypad is set; otherwise the plain byte
    // path below applies. The merged WINDOW has no keypad flag and SCREEN has
    // no _keytry, so the Input context carries both.
    if (input.keypad and input.trie != null) {
        return finish(input, try keypadKey(input));
    }

    if (input.fifo.head < 0) {
        // Queued bytes never wait.
        if (try waitBeforeRead(input)) |key| return finish(input, key);
        const ch = try readByte(input);
        if (ch == tries.KEY_RESIZE) return finish(input, ch);
        // An empty ring always has room: head -1 implies tail 0.
        std.debug.assert(input.fifo.push(@intCast(ch)));
    }
    const ch: i32 = input.fifo.pull() orelse return error.EndOfStream;
    return finish(input, ch);
}

/// C check_sigwinch: clear a pending resize and run its deferred work.
/// Returns true when the caller should return KEY_RESIZE.
fn checkResize(input: *Input) bool {
    const flagged = sigwinch.takePending();
    const hook = input.resize orelse return flagged;
    const reported = hook.pending();
    if (!flagged and !reported) return false;
    hook.apply();
    return true;
}

/// A source readiness step: the source's answer, or a pending resize that
/// interrupted it.
const WaitResult = union(enum) {
    ready: bool,
    resize,
};

/// Wait on the source, turning a pending SIGWINCH into a resize result.
/// Without SA_RESTART the wait itself returns EINTR when the signal arrives.
fn waitSource(input: *Input, timeout_ms: i32) GetchError!WaitResult {
    const ready = input.source.waitReadable(timeout_ms) catch |err| {
        if (checkResize(input)) return .resize;
        return err;
    };
    if (checkResize(input)) return .resize;
    return .{ .ready = ready };
}

/// The wait before the first byte of a read: the timed branch applies when
/// notimeout, a window delay or a half-delay tick is set. Returns KEY_RESIZE
/// when a pending resize interrupted the wait.
fn waitBeforeRead(input: *Input) GetchError!?i32 {
    const timeout: i32 = switch (options.waitFor(input.window, input.screen, input.halfdelay)) {
        .none => return null,
        .forever => -1,
        .millis => |millis| millis,
    };
    switch (try waitSource(input, timeout)) {
        .resize => return tries.KEY_RESIZE,
        .ready => |ready| if (!ready) return error.Timeout,
    }
    return null;
}

/// Read one byte as 0 to 255, or KEY_RESIZE when the read was interrupted by
/// a pending resize. C checks _nc_handle_sigwinch whenever the read is ERR.
fn readByte(input: *Input) GetchError!i32 {
    const byte = input.source.readByte() catch |err| {
        if (checkResize(input)) return tries.KEY_RESIZE;
        return err;
    } orelse return error.EndOfStream;
    return byte;
}

/// C kgetch: walk the bytes from the FIFO and the source through the trie.
/// Each byte after the first waits at most ESCDELAY (forever with notimeout)
/// for the rest of the sequence. A terminal node consumes exactly its bytes
/// and returns the keycode; with no match the first byte is returned and the
/// rest stay queued uninterpreted.
fn keypadKey(input: *Input) GetchError!i32 {
    const trie = input.trie.?;

    if (input.fifo.head < 0) {
        if (try waitBeforeRead(input)) |key| return key;
        const ch = try readByte(input);
        if (ch == tries.KEY_RESIZE) return ch;
        std.debug.assert(input.fifo.push(@intCast(ch)));
    }

    var node: u32 = tries.Trie.root;
    while (true) {
        if (!input.fifo.rawKeyInFifo()) {
            const timeout: i32 = if (options.isNotimeout(input.window)) -1 else input.escdelay;
            switch (try waitSource(input, timeout)) {
                .resize => return tries.KEY_RESIZE,
                .ready => |ready| if (!ready) break,
            }
            const byte = try input.source.readByte() orelse break;
            std.debug.assert(input.fifo.push(byte));
        }

        const ch = input.fifo.peekByte() orelse break;
        node = trie.step(node, ch) orelse break;
        if (trie.value(node)) |keycode| {
            consumePeeked(input.fifo);
            return keycode;
        }
    }

    // C kgetch: ch = fifo_pull(); peek = head. The bytes peeked while trying
    // to match remain in the ring for the next call.
    const ch: i32 = input.fifo.pull() orelse return error.EndOfStream;
    input.fifo.peek = input.fifo.head;
    return ch;
}

/// Drop the bytes a matched sequence consumed: C's `if (peek == tail)
/// fifo_clear(); else head = peek;`.
fn consumePeeked(ring: *fifo.Fifo) void {
    if (ring.peek == ring.tail) {
        ring.clear();
    } else {
        ring.head = ring.peek;
    }
}

/// One mouse report attempt: bytes pulled from the FIFO so a failed attempt
/// can put them back.
const MouseAttempt = struct {
    input: *Input,
    consumed: [64]u8 = undefined,
    len: usize = 0,

    fn record(self: *MouseAttempt, byte: u8) void {
        self.consumed[self.len] = byte;
        self.len += 1;
    }

    /// Put every byte back, leaving them uninterpreted for the normal paths.
    fn restoreRaw(self: *MouseAttempt) void {
        self.restore(0);
        self.input.fifo.peek = self.input.fifo.head;
    }

    /// Put every byte but the first back, marked interpreted so wgetch
    /// returns them as plain bytes instead of retrying the key trie.
    fn restoreCooked(self: *MouseAttempt) void {
        self.restore(1);
    }

    fn restore(self: *MouseAttempt, keep: usize) void {
        var i = self.len;
        while (i > keep) {
            i -= 1;
            std.debug.assert(self.input.fifo.ungetch(self.consumed[i]));
        }
    }
};

/// The next byte of a mouse report.
const Next = union(enum) {
    byte: u8,
    resize,
    end,
};

/// Next byte from the unified queue: pull it from the FIFO, or read the
/// source after the key-sequence wait when the FIFO is empty. The wait is
/// ESCDELAY, or forever with notimeout, as in the keypad walk.
fn nextByte(input: *Input) GetchError!Next {
    if (input.fifo.head < 0) {
        const timeout: i32 = if (options.isNotimeout(input.window)) -1 else input.escdelay;
        switch (try waitSource(input, timeout)) {
            .resize => return .resize,
            .ready => |ready| if (!ready) return .end,
        }
        const byte = input.source.readByte() catch |err| return err;
        const value = byte orelse return .end;
        std.debug.assert(input.fifo.push(value));
    }
    return .{ .byte = input.fifo.pull().? };
}

/// Read a mouse report from the head of the unified queue. Returns KEY_MOUSE
/// once the report is queued, the first byte of an unusable report so it is
/// delivered as a plain byte, or null when the input is not a mouse report
/// and the normal paths should handle it.
fn mouseKey(input: *Input, state: *mouse.MouseState) GetchError!?i32 {
    // A full ring keeps C's full-marker tail, which rejects ungetch: skip
    // mouse decoding rather than lose the ability to put bytes back.
    if (input.fifo.tail < 0) return null;

    if (input.fifo.head < 0) {
        if (try waitBeforeRead(input)) |key| return key;
        const ch = try readByte(input);
        if (ch == tries.KEY_RESIZE) return ch;
        std.debug.assert(input.fifo.push(@intCast(ch)));
    }

    var attempt = MouseAttempt{ .input = input };
    errdefer attempt.restoreRaw();

    // The report prefix: ESC [ M for X10, ESC [ < for SGR 1006.
    while (attempt.len < 3) {
        switch (try nextByte(input)) {
            .resize => {
                attempt.restoreRaw();
                return tries.KEY_RESIZE;
            },
            .end => {
                if (attempt.len == 0) return null;
                attempt.restoreCooked();
                return attempt.consumed[0];
            },
            .byte => |byte| {
                attempt.record(byte);
                const expected: u8 = switch (attempt.len) {
                    1 => '\x1b',
                    2 => '[',
                    else => switch (state.decoder.mode) {
                        .x10 => 'M',
                        .sgr1006 => '<',
                    },
                };
                if (byte != expected) {
                    attempt.restoreRaw();
                    return null;
                }
            },
        }
    }

    state.decoder.reset();
    while (true) {
        switch (try nextByte(input)) {
            .resize => {
                attempt.restoreRaw();
                return tries.KEY_RESIZE;
            },
            .end => {
                attempt.restoreCooked();
                return attempt.consumed[0];
            },
            .byte => |byte| {
                if (attempt.len == attempt.consumed.len) {
                    attempt.restoreCooked();
                    return attempt.consumed[0];
                }
                attempt.record(byte);
                switch (state.feed(byte)) {
                    .need_more => {},
                    .event => {
                        // Land the completed report in the ring now: C's
                        // wgetch parses the run before returning KEY_MOUSE,
                        // and getmouse right after must find the event.
                        _ = state.flush();
                        return tries.KEY_MOUSE;
                    },
                    .invalid => {
                        attempt.restoreCooked();
                        return attempt.consumed[0];
                    },
                }
            },
        }
    }
}

/// C echo and CR translation after a character is read. Echo comes first, so
/// a carriage return still shows as itself while the value becomes a newline.
fn finish(input: *Input, ch: i32) i32 {
    if (input.screen.echo) {
        if (input.echo) |sink| echoKey(sink, ch);
    }
    if (ch == '\r' and input.screen.nl) return '\n';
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
    /// Last timeout handed to waitReadable, or null when it was never called.
    waited: ?i32 = null,
    /// Whether a wait reports a byte ready.
    readable: bool = true,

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

    fn wait(self: *Script, timeout_ms: i32) ReadError!bool {
        self.waited = timeout_ms;
        return self.readable;
    }

    fn waitFn(ctx: *anyopaque, timeout_ms: i32) ReadError!bool {
        const self: *Script = @ptrCast(@alignCast(ctx));
        return self.wait(timeout_ms);
    }

    fn source(self: *Script) ByteSource {
        return .{ .ctx = self, .readByteFn = readFn, .waitFn = waitFn };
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
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };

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
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };

    try std.testing.expectEqual(@as(i32, 'X'), try wgetch(&input));
    try std.testing.expectEqual(@as(i32, 'a'), try wgetch(&input));
}

test "CR maps to LF only when nl is on" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var ring = fifo.Fifo{};
    var script = Script{ .bytes = "\r" };
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };

    sp.nl = true;
    try std.testing.expectEqual(@as(i32, '\n'), try wgetch(&input));

    var second_ring = fifo.Fifo{};
    var second_script = Script{ .bytes = "\r" };
    var second = Input{ .screen = sp, .fifo = &second_ring, .source = second_script.source(), .window = sp.stdscr.? };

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
        .window = sp.stdscr.?,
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
        .window = sp.stdscr.?,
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
        .window = sp.stdscr.?,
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
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };

    try std.testing.expectError(error.EndOfStream, wgetch(&input));
}

test "wtimeout 100 on an idle source times out after requesting 100 ms" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "a", .readable = false };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };
    options.wtimeout(input.window, 100);

    try std.testing.expectError(error.Timeout, wgetch(&input));
    try std.testing.expectEqual(@as(?i32, 100), script.waited);
    // A timed-out wait does not consume the source.
    try std.testing.expectEqual(@as(usize, 0), script.pos);
}

test "nodelay requests a zero timeout" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "a", .readable = false };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };
    options.nodelay(input.window, true);

    try std.testing.expectError(error.Timeout, wgetch(&input));
    try std.testing.expectEqual(@as(?i32, 0), script.waited);
}

test "halfdelay 1 requests 100 ms ticks" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "a", .readable = false };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };
    try std.testing.expectEqual(options.OK, options.halfdelay(sp, &input.halfdelay, 1));

    try std.testing.expectError(error.Timeout, wgetch(&input));
    try std.testing.expectEqual(@as(?i32, 100), script.waited);
}

test "notimeout requests an infinite wait" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "a" };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };
    options.notimeout(input.window, true);

    try std.testing.expectEqual(@as(i32, 'a'), try wgetch(&input));
    try std.testing.expectEqual(@as(?i32, -1), script.waited);
}

test "a byte arriving during a timed wait is returned" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "a", .readable = true };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };
    options.wtimeout(input.window, 250);

    try std.testing.expectEqual(@as(i32, 'a'), try wgetch(&input));
    try std.testing.expectEqual(@as(?i32, 250), script.waited);
}

test "buffered fifo bytes bypass the wait" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var ring = fifo.Fifo{};
    try std.testing.expect(ring.ungetch('X'));
    var script = Script{ .bytes = "a", .readable = false };
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };
    options.nodelay(input.window, true);

    try std.testing.expectEqual(@as(i32, 'X'), try wgetch(&input));
    try std.testing.expectEqual(@as(?i32, null), script.waited);
}

test "fd source waits through poll" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bytes", .data = "hi" });
    const file = try tmp.dir.openFile(std.testing.io, "bytes", .{});
    defer file.close(std.testing.io);

    var fd_source = FdSource{ .fd = file.handle };
    try std.testing.expect(try fd_source.source().waitReadable(0));
}

test "fd source reports a timeout on an empty pipe" {
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var fd_source = FdSource{ .fd = fds[0] };
    try std.testing.expect(!try fd_source.source().waitReadable(0));

    _ = std.c.write(fds[1], "x", 1);
    try std.testing.expect(try fd_source.source().waitReadable(0));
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

/// An Input in keypad mode over a scripted source and a trie.
fn keypadInput(sp: *Screen, ring: *fifo.Fifo, script: *Script, trie: *tries.Trie) Input {
    return .{
        .screen = sp,
        .fifo = ring,
        .source = script.source(),
        .window = sp.stdscr.?,
        .keypad = true,
        .trie = trie,
    };
}

test "keypad decodes ESC bracket A to KEY_UP" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", tries.KEY_UP));

    var script = Script{ .bytes = "\x1b[A" };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);

    try std.testing.expectEqual(tries.KEY_UP, try wgetch(&input));
    // A terminal node consumes exactly its bytes.
    try std.testing.expectEqual(@as(i32, -1), ring.head);
    try std.testing.expectError(error.EndOfStream, wgetch(&input));
}

test "a lone ESC returns after the ESCDELAY wait" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", tries.KEY_UP));

    var script = Script{ .bytes = "\x1b" };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);

    try std.testing.expectEqual(@as(i32, 27), try wgetch(&input));
    try std.testing.expectEqual(@as(?i32, ESCDELAY), script.waited);

    // ESC is no prefix of anything in this trie, so no delay is spent on it.
    var plain_trie = try tries.Trie.init(std.testing.allocator);
    defer plain_trie.deinit();
    try std.testing.expect(try plain_trie.insert("x", tries.KEY_UP));

    var second_script = Script{ .bytes = "\x1b" };
    var second_ring = fifo.Fifo{};
    var second = keypadInput(sp, &second_ring, &second_script, &plain_trie);
    try std.testing.expectEqual(@as(i32, 27), try wgetch(&second));
    try std.testing.expectEqual(@as(?i32, null), second_script.waited);
}

test "escdelay configures the sequence wait" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", tries.KEY_UP));

    var script = Script{ .bytes = "\x1b" };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);
    input.escdelay = 25;

    try std.testing.expectEqual(@as(i32, 27), try wgetch(&input));
    try std.testing.expectEqual(@as(?i32, 25), script.waited);
}

test "define_key decodes a custom sequence and overrides one" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", tries.KEY_UP));
    try std.testing.expect(try trie.defineKey("\x1b[Z", tries.KEY_F(1)));

    var script = Script{ .bytes = "\x1b[Z" };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);
    try std.testing.expectEqual(tries.KEY_F(1), try wgetch(&input));

    // Redefining an existing sequence takes over its terminal node.
    try std.testing.expect(try trie.defineKey("\x1b[A", tries.KEY_DOWN));
    var second_script = Script{ .bytes = "\x1b[A" };
    var second_ring = fifo.Fifo{};
    var second = keypadInput(sp, &second_ring, &second_script, &trie);
    try std.testing.expectEqual(tries.KEY_DOWN, try wgetch(&second));
}

test "an incomplete sequence returns the first byte at end of input" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", tries.KEY_UP));

    var script = Script{ .bytes = "\x1b[" };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);

    try std.testing.expectEqual(@as(i32, 27), try wgetch(&input));
    // The rest of the partial sequence stays queued for the next read.
    try std.testing.expectEqual(@as(i32, '['), try wgetch(&input));
    try std.testing.expectError(error.EndOfStream, wgetch(&input));
}

test "keypad off passes bytes through unchanged" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", tries.KEY_UP));

    var script = Script{ .bytes = "\x1b[A" };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.?, .trie = &trie };

    try std.testing.expectEqual(@as(i32, 27), try wgetch(&input));
    try std.testing.expectEqual(@as(i32, '['), try wgetch(&input));
    try std.testing.expectEqual(@as(i32, 'A'), try wgetch(&input));
}

test "the walk stops at a terminal node before a longer sequence" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", tries.KEY_UP));
    try std.testing.expect(try trie.insert("\x1b[AB", tries.KEY_F(2)));

    var script = Script{ .bytes = "\x1b[AB" };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);

    try std.testing.expectEqual(tries.KEY_UP, try wgetch(&input));
    // B was not consumed by the shorter sequence.
    try std.testing.expectEqual(@as(i32, 'B'), try wgetch(&input));
}

test "keypad mode keeps the wtimeout wait" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();

    var script = Script{ .bytes = "a", .readable = false };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);
    options.wtimeout(input.window, 100);

    try std.testing.expectError(error.Timeout, wgetch(&input));
    try std.testing.expectEqual(@as(?i32, 100), script.waited);
}

/// A resize hook that reports pending once, then applies a counted resize.
const ResizeHook = struct {
    pending: bool = true,
    applied: usize = 0,

    fn pendingFn(ctx: *anyopaque) bool {
        const self: *ResizeHook = @ptrCast(@alignCast(ctx));
        const was = self.pending;
        self.pending = false;
        return was;
    }

    fn applyFn(ctx: *anyopaque) void {
        const self: *ResizeHook = @ptrCast(@alignCast(ctx));
        self.applied += 1;
    }

    fn hook(self: *ResizeHook) Resize {
        return .{ .ctx = self, .pendingFn = pendingFn, .applyFn = applyFn };
    }
};

test "a pending resize during a timed wait returns KEY_RESIZE" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "a", .readable = false };
    var ring = fifo.Fifo{};
    var resized = ResizeHook{};
    var input = Input{
        .screen = sp,
        .fifo = &ring,
        .source = script.source(),
        .window = sp.stdscr.?,
        .resize = resized.hook(),
    };
    options.wtimeout(input.window, 100);

    try std.testing.expectEqual(tries.KEY_RESIZE, try wgetch(&input));
    try std.testing.expectEqual(@as(usize, 1), resized.applied);

    // The pending flag was cleared: the next call times out normally.
    try std.testing.expectError(error.Timeout, wgetch(&input));
    try std.testing.expectEqual(@as(usize, 1), resized.applied);
    try std.testing.expectEqual(@as(?i32, 100), script.waited);
}

test "the SIGWINCH flag alone delivers KEY_RESIZE from a blocking wait" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var script = Script{ .bytes = "a", .readable = false };
    var ring = fifo.Fifo{};
    var input = Input{ .screen = sp, .fifo = &ring, .source = script.source(), .window = sp.stdscr.? };
    options.notimeout(input.window, true);

    sigwinch.markPending();
    try std.testing.expectEqual(tries.KEY_RESIZE, try wgetch(&input));
    try std.testing.expect(!sigwinch.isPending());
    try std.testing.expectEqual(@as(?i32, -1), script.waited);
    try std.testing.expectError(error.Timeout, wgetch(&input));
}

test "an interrupted read with a pending resize returns KEY_RESIZE" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    // The first read plays EINTR after SIGWINCH; later reads just fail.
    const Interrupted = struct {
        calls: usize = 0,

        fn read(ctx: *anyopaque) ReadError!?u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == 1) sigwinch.markPending();
            return error.ReadFailed;
        }
    };
    var source_state = Interrupted{};
    var ring = fifo.Fifo{};
    var input = Input{
        .screen = sp,
        .fifo = &ring,
        .source = .{ .ctx = &source_state, .readByteFn = Interrupted.read },
        .window = sp.stdscr.?,
    };

    try std.testing.expectEqual(tries.KEY_RESIZE, try wgetch(&input));
    try std.testing.expect(!sigwinch.isPending());
    try std.testing.expectError(error.ReadFailed, wgetch(&input));
}

/// An Input with mouse reporting over a scripted source.
fn mouseInput(sp: *Screen, ring: *fifo.Fifo, script: *Script, state: *mouse.MouseState) Input {
    return .{
        .screen = sp,
        .fifo = ring,
        .source = script.source(),
        .window = sp.stdscr.?,
        .mouse = state,
    };
}

test "wgetch decodes an X10 mouse report to KEY_MOUSE and queues the event" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var state = mouse.MouseState.init(.x10);
    _ = state.mousemask(mouse.ALL_MOUSE_EVENTS);

    // ESC [ M Cb Cx Cy: button 1 press at one-based (10, 5).
    var script = Script{ .bytes = "\x1b[M\x20\x2a\x25" };
    var ring = fifo.Fifo{};
    var input = mouseInput(sp, &ring, &script, &state);

    try std.testing.expectEqual(tries.KEY_MOUSE, try wgetch(&input));
    const event = state.getmouse().?;
    try std.testing.expectEqual(@as(i32, 9), event.x);
    try std.testing.expectEqual(@as(i32, 4), event.y);
    try std.testing.expectEqual(mouse.BUTTON1_PRESSED, event.bstate);
    try std.testing.expectEqual(@as(?mouse.MouseEvent, null), state.getmouse());
}

test "wgetch decodes an SGR mouse press and release" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var state = mouse.MouseState.init(.sgr1006);
    _ = state.mousemask(mouse.ALL_MOUSE_EVENTS);

    var script = Script{ .bytes = "\x1b[<0;10;5M\x1b[<0;10;5m" };
    var ring = fifo.Fifo{};
    var input = mouseInput(sp, &ring, &script, &state);

    try std.testing.expectEqual(tries.KEY_MOUSE, try wgetch(&input));
    const press = state.getmouse().?;
    try std.testing.expectEqual(@as(i32, 9), press.x);
    try std.testing.expectEqual(@as(i32, 4), press.y);
    try std.testing.expectEqual(mouse.BUTTON1_PRESSED, press.bstate);

    try std.testing.expectEqual(tries.KEY_MOUSE, try wgetch(&input));
    const release = state.getmouse().?;
    try std.testing.expectEqual(@as(i32, 9), release.x);
    try std.testing.expectEqual(@as(i32, 4), release.y);
    try std.testing.expectEqual(mouse.BUTTON1_RELEASED, release.bstate);
}

test "an invalid mouse report falls back to byte delivery" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    // The trie knows the SGR prefix, so a raw replay would become KEY_MOUSE.
    try std.testing.expect(try trie.insert("\x1b[<", tries.KEY_MOUSE));

    var state = mouse.MouseState.init(.sgr1006);
    _ = state.mousemask(mouse.ALL_MOUSE_EVENTS);

    // ':' is not a parameter separator: the SGR parser rejects the report.
    var script = Script{ .bytes = "\x1b[<0:1M" };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);
    input.mouse = &state;

    // The prefix is consumed and the report rejected: ESC comes back as a
    // plain byte...
    try std.testing.expectEqual(@as(i32, 27), try wgetch(&input));
    // ...and the rest is delivered as bytes, never as KEY_MOUSE.
    for ("[<0:1M") |ch| {
        try std.testing.expectEqual(@as(i32, ch), try wgetch(&input));
    }
    try std.testing.expectError(error.EndOfStream, wgetch(&input));
    try std.testing.expectEqual(@as(?mouse.MouseEvent, null), state.getmouse());
}

test "an incomplete mouse report at end of input falls back to bytes" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var state = mouse.MouseState.init(.sgr1006);
    _ = state.mousemask(mouse.ALL_MOUSE_EVENTS);

    var script = Script{ .bytes = "\x1b[<0" };
    var ring = fifo.Fifo{};
    var input = mouseInput(sp, &ring, &script, &state);

    try std.testing.expectEqual(@as(i32, 27), try wgetch(&input));
    for ("[<0") |ch| {
        try std.testing.expectEqual(@as(i32, ch), try wgetch(&input));
    }
    try std.testing.expectError(error.EndOfStream, wgetch(&input));
}

test "mouse reporting leaves keypad sequences alone" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var trie = try tries.Trie.init(std.testing.allocator);
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", tries.KEY_UP));

    var state = mouse.MouseState.init(.x10);
    _ = state.mousemask(mouse.ALL_MOUSE_EVENTS);

    // The three bytes look like a mouse prefix until the final byte is not
    // M or <: the bytes go back untouched and the trie decodes the arrow.
    var script = Script{ .bytes = "\x1b[A" };
    var ring = fifo.Fifo{};
    var input = keypadInput(sp, &ring, &script, &trie);
    input.mouse = &state;

    try std.testing.expectEqual(tries.KEY_UP, try wgetch(&input));
}

test "mouse reporting passes plain bytes through" {
    const sp = try testScreen();
    defer screen.delscreen(sp);
    sp.raw = true;

    var state = mouse.MouseState.init(.x10);
    _ = state.mousemask(mouse.ALL_MOUSE_EVENTS);

    var script = Script{ .bytes = "a" };
    var ring = fifo.Fifo{};
    var input = mouseInput(sp, &ring, &script, &state);

    try std.testing.expectEqual(@as(i32, 'a'), try wgetch(&input));
    try std.testing.expectError(error.EndOfStream, wgetch(&input));
}

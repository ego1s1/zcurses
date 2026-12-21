//! Input byte ring for wgetch: the pushback FIFO from ncurses.
//! Mirrors the `_fifo` array and the `_fifohead` / `_fifotail` / `_fifopeek`
//! indices in curses.priv.h with the h_inc / h_dec / t_inc / t_dec / p_inc
//! macros in fifo_defs.h.
//!
//! The ring holds FIFO_SIZE bytes. `head` is the next byte to pull, `tail`
//! the next slot to push and `peek` the next uninterpreted byte. Negative
//! indices are the C sentinels: head -1 means empty, tail -1 means full and
//! peek -1 means no uninterpreted byte is queued.

const std = @import("std");

/// C MAXCOLUMNS (curses.priv.h): the longest line a window can hold.
pub const MAXCOLUMNS: usize = 135;

/// C FIFO_SIZE: a full line, its newline and one pushback slot.
pub const FIFO_SIZE: usize = MAXCOLUMNS + 2;

/// Highest valid ring index as the signed C index type.
const LAST: i32 = @intCast(FIFO_SIZE - 1);

/// The pushback ring behind wgetch. Start it with `Fifo{}`; the defaults are
/// the state C leaves after fifo_clear.
pub const Fifo = struct {
    /// C `_fifo[FIFO_SIZE]`.
    buf: [FIFO_SIZE]u8 = @splat(0),
    /// C `_fifohead`: next byte to pull, -1 when empty.
    head: i32 = -1,
    /// C `_fifotail`: next slot to push, -1 when full.
    tail: i32 = 0,
    /// C `_fifopeek`: next uninterpreted byte.
    peek: i32 = 0,

    /// C fifo_clear: drop every byte and reset the sentinels.
    pub fn clear(self: *Fifo) void {
        self.buf = @splat(0);
        self.head = -1;
        self.tail = 0;
        self.peek = 0;
    }

    /// C cooked_key_in_fifo: an interpreted byte waits ahead of `peek`.
    pub fn cookedKeyInFifo(self: *const Fifo) bool {
        return self.head >= 0 and self.peek != self.head;
    }

    /// C raw_key_in_fifo: an uninterpreted byte waits ahead of `peek`.
    pub fn rawKeyInFifo(self: *const Fifo) bool {
        return self.head >= 0 and self.peek != self.tail;
    }

    /// C fifo_push: store one byte at the tail. Returns false when the ring
    /// is full, which is C ERR.
    pub fn push(self: *Fifo, ch: u8) bool {
        if (self.tail < 0) return false;
        self.buf[@intCast(self.tail)] = ch;
        if (self.head < 0) {
            self.head = self.tail;
            self.peek = self.tail;
        }
        self.tInc();
        return true;
    }

    /// C fifo_pull: return the byte at the head, or null when empty.
    pub fn pull(self: *Fifo) ?u8 {
        if (self.head < 0) return null;
        const ch = self.buf[@intCast(self.head)];
        const at_peek = self.peek == self.head;
        self.hInc();
        if (at_peek) self.peek = self.head;
        return ch;
    }

    /// C fifo_peek: return the byte at `peek` and advance `peek`. Only
    /// meaningful while rawKeyInFifo is true, as in C.
    pub fn peekByte(self: *Fifo) ?u8 {
        const ch: ?u8 = if (self.peek >= 0) self.buf[@intCast(self.peek)] else null;
        self.pInc();
        return ch;
    }

    /// C safe_ungetch: prepend one byte so the next pull returns it.
    /// Returns false when the ring is full, which is C ERR.
    pub fn ungetch(self: *Fifo, ch: u8) bool {
        if (self.tail < 0) return false;
        if (self.head < 0) {
            self.head = 0;
            self.tInc();
            self.peek = self.tail;
        } else {
            self.hDec();
        }
        self.buf[@intCast(self.head)] = ch;
        return true;
    }

    /// C h_inc: advance the head, wrapping, and mark the ring empty when the
    /// head meets the tail.
    fn hInc(self: *Fifo) void {
        if (self.head >= LAST) self.head = 0 else self.head += 1;
        if (self.head == self.tail) {
            self.head = -1;
            self.tail = 0;
        }
    }

    /// C h_dec: step the head back for pushback and mark the ring full when
    /// the head meets the tail.
    fn hDec(self: *Fifo) void {
        if (self.head <= 0) self.head = LAST else self.head -= 1;
        if (self.head == self.tail) self.tail = -1;
    }

    /// C t_inc: advance the tail, wrapping, and mark the ring full when the
    /// tail meets the head.
    fn tInc(self: *Fifo) void {
        if (self.tail >= LAST) self.tail = 0 else self.tail += 1;
        if (self.tail == self.head) self.tail = -1;
    }

    /// C p_inc: advance the peek cursor, wrapping.
    fn pInc(self: *Fifo) void {
        if (self.peek >= LAST) self.peek = 0 else self.peek += 1;
    }
};

test "a fresh fifo carries the C sentinels" {
    var fifo = Fifo{};

    try std.testing.expectEqual(@as(i32, -1), fifo.head);
    try std.testing.expectEqual(@as(i32, 0), fifo.tail);
    try std.testing.expectEqual(@as(i32, 0), fifo.peek);
    try std.testing.expect(!fifo.cookedKeyInFifo());
    try std.testing.expect(!fifo.rawKeyInFifo());
    try std.testing.expectEqual(@as(?u8, null), fifo.pull());
    try std.testing.expectEqual(@as(usize, 137), FIFO_SIZE);
}

test "push leaves a raw key and ungetch leaves a cooked key" {
    var fifo = Fifo{};

    // A read byte is uninterpreted: peek still points at it.
    try std.testing.expect(fifo.push('a'));
    try std.testing.expectEqual(@as(i32, 0), fifo.head);
    try std.testing.expectEqual(@as(i32, 1), fifo.tail);
    try std.testing.expectEqual(@as(i32, 0), fifo.peek);
    try std.testing.expect(!fifo.cookedKeyInFifo());
    try std.testing.expect(fifo.rawKeyInFifo());

    // Pushback steps the head back and marks the byte interpreted.
    try std.testing.expect(fifo.ungetch('X'));
    try std.testing.expectEqual(@as(i32, LAST), fifo.head);
    try std.testing.expect(fifo.cookedKeyInFifo());

    // The pushed-back byte comes out first, then the raw byte.
    try std.testing.expectEqual(@as(?u8, 'X'), fifo.pull());
    try std.testing.expectEqual(@as(?u8, 'a'), fifo.pull());
    try std.testing.expectEqual(@as(i32, -1), fifo.head);
    try std.testing.expectEqual(@as(i32, 0), fifo.tail);
    try std.testing.expectEqual(@as(?u8, null), fifo.pull());
}

test "ungetch replays in reverse order" {
    var fifo = Fifo{};
    for ("abc") |ch| try std.testing.expect(fifo.push(ch));

    try std.testing.expect(fifo.ungetch('X'));
    try std.testing.expect(fifo.ungetch('Y'));

    const expected = "YXabc";
    for (expected) |ch| {
        try std.testing.expectEqual(@as(?u8, ch), fifo.pull());
    }
    try std.testing.expectEqual(@as(?u8, null), fifo.pull());
}

test "the ring wraps with bytes in flight" {
    var fifo = Fifo{};
    var pushed: usize = 0;

    // Leave one slot free so the ring never reaches its full marker and the
    // head and tail keep chasing each other around the wrap.
    while (pushed < FIFO_SIZE - 1) : (pushed += 1) {
        try std.testing.expect(fifo.push(@truncate(pushed)));
    }

    var pulled: usize = 0;
    while (pulled < FIFO_SIZE * 3) : (pulled += 1) {
        try std.testing.expectEqual(@as(?u8, @truncate(pulled)), fifo.pull());
        try std.testing.expect(fifo.push(@truncate(pushed)));
        pushed += 1;
    }
}

test "a full ring rejects push and ungetch" {
    var fifo = Fifo{};
    for (0..FIFO_SIZE) |i| {
        try std.testing.expect(fifo.push(@truncate(i)));
    }
    // t_inc wrapped the tail onto the head: the full marker.
    try std.testing.expectEqual(@as(i32, -1), fifo.tail);
    try std.testing.expect(!fifo.push('!'));
    try std.testing.expect(!fifo.ungetch('!'));

    for (0..FIFO_SIZE) |i| {
        try std.testing.expectEqual(@as(?u8, @truncate(i)), fifo.pull());
    }

    // The C macros keep the full marker after the ring drains, so reset it.
    fifo.clear();
    try std.testing.expect(fifo.push('a'));
    try std.testing.expectEqual(@as(?u8, 'a'), fifo.pull());
}

test "peek walks forward and wraps without touching the head" {
    var fifo = Fifo{};
    try std.testing.expect(fifo.push('a'));
    try std.testing.expect(fifo.push('b'));

    try std.testing.expectEqual(@as(?u8, 'a'), fifo.peekByte());
    try std.testing.expectEqual(@as(?u8, 'b'), fifo.peekByte());
    try std.testing.expectEqual(@as(i32, 0), fifo.head);

    // Wrapping the peek cursor keeps the head in place.
    fifo.buf[LAST] = 'z';
    fifo.peek = LAST;
    try std.testing.expectEqual(@as(?u8, 'z'), fifo.peekByte());
    try std.testing.expectEqual(@as(i32, 0), fifo.peek);
    try std.testing.expectEqual(@as(i32, 0), fifo.head);
}

test "clear drops queued bytes and resets the sentinels" {
    var fifo = Fifo{};
    try std.testing.expect(fifo.push('a'));
    try std.testing.expect(fifo.ungetch('b'));

    fifo.clear();
    try std.testing.expectEqual(@as(i32, -1), fifo.head);
    try std.testing.expectEqual(@as(i32, 0), fifo.tail);
    try std.testing.expectEqual(@as(i32, 0), fifo.peek);
    try std.testing.expectEqual(@as(?u8, null), fifo.pull());
}

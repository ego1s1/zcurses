//! Mouse report decoding and mouse state for wgetch.
//! Mirrors ncurses base/lib_mouse.c: the X10 and SGR 1006 report decoders,
//! the pressed-button tracking that names a released button, the circular
//! event queue and the mousemask, getmouse, ungetmouse and mouseinterval
//! entry points.
//!
//! The decoder is fed bytes from the unified input queue instead of reading
//! the descriptor itself. The report format is injected: `modeFromXm` turns
//! the terminfo XM capability string into a Mode. Gesture parsing
//! (_nc_mouse_parse: click collapse and wheel transforms) is not part of
//! this port.

const std = @import("std");

/// C mmask_t: the button and event bit mask type from curses.h.
pub const mmask_t = u32;

/// C MAX_BUTTONS for NCURSES_MOUSE_VERSION 2.
pub const MAX_BUTTONS: u32 = 5;

/// C EV_MAX: slots in the circular mouse event queue.
pub const MAX_EVENTS: usize = 8;

/// C DEFAULT_MAXCLICK: the default mouseinterval, in milliseconds.
pub const DEFAULT_MAXCLICK: i32 = 166;

/// C NORMAL_EVENT and INVALID_EVENT: the id of a real event and of a free
/// queue slot.
pub const NORMAL_EVENT: i16 = 0;
pub const INVALID_EVENT: i16 = -1;

/// C NCURSES_MOUSE_MASK(b, m): the event bits for one button, five bits per
/// button in NCURSES_MOUSE_VERSION 2.
pub fn mouseMask(button: u32, event: u32) mmask_t {
    const shift: u5 = @intCast((button - 1) * 5);
    return event << shift;
}

/// The single-event bits from curses.h.
pub const NCURSES_BUTTON_RELEASED: u32 = 0o1;
pub const NCURSES_BUTTON_PRESSED: u32 = 0o2;
pub const NCURSES_BUTTON_CLICKED: u32 = 0o4;
pub const NCURSES_DOUBLE_CLICKED: u32 = 0o10;
pub const NCURSES_TRIPLE_CLICKED: u32 = 0o20;
pub const NCURSES_RESERVED_EVENT: u32 = 0o40;

/// Button event masks from curses.h.
pub const BUTTON1_RELEASED: mmask_t = mouseMask(1, NCURSES_BUTTON_RELEASED);
pub const BUTTON1_PRESSED: mmask_t = mouseMask(1, NCURSES_BUTTON_PRESSED);
pub const BUTTON1_CLICKED: mmask_t = mouseMask(1, NCURSES_BUTTON_CLICKED);
pub const BUTTON1_DOUBLE_CLICKED: mmask_t = mouseMask(1, NCURSES_DOUBLE_CLICKED);
pub const BUTTON1_TRIPLE_CLICKED: mmask_t = mouseMask(1, NCURSES_TRIPLE_CLICKED);

pub const BUTTON2_RELEASED: mmask_t = mouseMask(2, NCURSES_BUTTON_RELEASED);
pub const BUTTON2_PRESSED: mmask_t = mouseMask(2, NCURSES_BUTTON_PRESSED);
pub const BUTTON2_CLICKED: mmask_t = mouseMask(2, NCURSES_BUTTON_CLICKED);
pub const BUTTON2_DOUBLE_CLICKED: mmask_t = mouseMask(2, NCURSES_DOUBLE_CLICKED);
pub const BUTTON2_TRIPLE_CLICKED: mmask_t = mouseMask(2, NCURSES_TRIPLE_CLICKED);

pub const BUTTON3_RELEASED: mmask_t = mouseMask(3, NCURSES_BUTTON_RELEASED);
pub const BUTTON3_PRESSED: mmask_t = mouseMask(3, NCURSES_BUTTON_PRESSED);
pub const BUTTON3_CLICKED: mmask_t = mouseMask(3, NCURSES_BUTTON_CLICKED);
pub const BUTTON3_DOUBLE_CLICKED: mmask_t = mouseMask(3, NCURSES_DOUBLE_CLICKED);
pub const BUTTON3_TRIPLE_CLICKED: mmask_t = mouseMask(3, NCURSES_TRIPLE_CLICKED);

pub const BUTTON4_RELEASED: mmask_t = mouseMask(4, NCURSES_BUTTON_RELEASED);
pub const BUTTON4_PRESSED: mmask_t = mouseMask(4, NCURSES_BUTTON_PRESSED);
pub const BUTTON4_CLICKED: mmask_t = mouseMask(4, NCURSES_BUTTON_CLICKED);
pub const BUTTON4_DOUBLE_CLICKED: mmask_t = mouseMask(4, NCURSES_DOUBLE_CLICKED);
pub const BUTTON4_TRIPLE_CLICKED: mmask_t = mouseMask(4, NCURSES_TRIPLE_CLICKED);

pub const BUTTON5_RELEASED: mmask_t = mouseMask(5, NCURSES_BUTTON_RELEASED);
pub const BUTTON5_PRESSED: mmask_t = mouseMask(5, NCURSES_BUTTON_PRESSED);
pub const BUTTON5_CLICKED: mmask_t = mouseMask(5, NCURSES_BUTTON_CLICKED);
pub const BUTTON5_DOUBLE_CLICKED: mmask_t = mouseMask(5, NCURSES_DOUBLE_CLICKED);
pub const BUTTON5_TRIPLE_CLICKED: mmask_t = mouseMask(5, NCURSES_TRIPLE_CLICKED);

/// Modifier and position bits: button 6 carries them.
pub const BUTTON_CTRL: mmask_t = mouseMask(6, 0o1);
pub const BUTTON_SHIFT: mmask_t = mouseMask(6, 0o2);
pub const BUTTON_ALT: mmask_t = mouseMask(6, 0o4);
pub const REPORT_MOUSE_POSITION: mmask_t = mouseMask(6, 0o10);

/// Every button event bit, without the position bit.
pub const ALL_MOUSE_EVENTS: mmask_t = REPORT_MOUSE_POSITION - 1;

const BUTTON_PRESSED: mmask_t = BUTTON1_PRESSED |
    BUTTON2_PRESSED | BUTTON3_PRESSED | BUTTON4_PRESSED | BUTTON5_PRESSED;
const BUTTON_RELEASED: mmask_t = BUTTON1_RELEASED |
    BUTTON2_RELEASED | BUTTON3_RELEASED | BUTTON4_RELEASED | BUTTON5_RELEASED;
const BUTTON_CLICKED: mmask_t = BUTTON1_CLICKED |
    BUTTON2_CLICKED | BUTTON3_CLICKED | BUTTON4_CLICKED | BUTTON5_CLICKED;
const BUTTON_DOUBLE_CLICKED: mmask_t = BUTTON1_DOUBLE_CLICKED |
    BUTTON2_DOUBLE_CLICKED | BUTTON3_DOUBLE_CLICKED | BUTTON4_DOUBLE_CLICKED | BUTTON5_DOUBLE_CLICKED;
const BUTTON_TRIPLE_CLICKED: mmask_t = BUTTON1_TRIPLE_CLICKED |
    BUTTON2_TRIPLE_CLICKED | BUTTON3_TRIPLE_CLICKED | BUTTON4_TRIPLE_CLICKED | BUTTON5_TRIPLE_CLICKED;

/// The bits C mousemask accepts.
pub const supported: mmask_t = REPORT_MOUSE_POSITION |
    BUTTON_ALT | BUTTON_CTRL | BUTTON_SHIFT |
    BUTTON_PRESSED | BUTTON_RELEASED |
    BUTTON_CLICKED | BUTTON_DOUBLE_CLICKED | BUTTON_TRIPLE_CLICKED;

/// C MASK_PRESS(n) and MASK_RELEASE(n): one button's press and release bits.
fn maskPress(button: u32) mmask_t {
    return mouseMask(button, NCURSES_BUTTON_PRESSED);
}

fn maskRelease(button: u32) mmask_t {
    return mouseMask(button, NCURSES_BUTTON_RELEASED);
}

/// The mouse report format, selected from the XM capability.
pub const Mode = enum { x10, sgr1006 };

/// C init_xterm_mouse: pick the report format from the XM capability
/// string. XM lists private modes after "[?" separated by ';'; 1006 selects
/// SGR encoding and anything else keeps the X10 default. The 1005 UTF-8
/// format is not ported, so it also keeps X10, as in a C build without
/// EXP_XTERM_1005.
pub fn modeFromXm(xm: ?[]const u8) Mode {
    const string = xm orelse return .x10;
    const start = std.mem.indexOf(u8, string, "[?") orelse return .x10;
    var rest = string[start + 2 ..];
    while (rest.len > 0) {
        var end: usize = 0;
        while (end < rest.len and rest[end] >= '0' and rest[end] <= '9') end += 1;
        if (std.mem.eql(u8, rest[0..end], "1006")) return .sgr1006;
        if (end == rest.len or rest[end] != ';') break;
        rest = rest[end + 1 ..];
    }
    return .x10;
}

/// C MEVENT: one decoded mouse event. Coordinates are character-cell zero
/// based, as C stores them after subtracting the one-based report values.
pub const MouseEvent = struct {
    /// ID to distinguish multiple devices; NORMAL_EVENT for a terminal.
    id: i16 = NORMAL_EVENT,
    x: i32 = 0,
    y: i32 = 0,
    z: i32 = 0,
    bstate: mmask_t = 0,
};

/// One decoded step of a mouse report.
pub const Feed = union(enum) {
    /// The byte was taken and the report is not complete.
    need_more,
    /// The report completed with this event.
    event: MouseEvent,
    /// The report is malformed; the caller should fall back to bytes.
    invalid,
};

/// Byte-at-a-time decoder for one report format. The caller consumes the
/// report prefix (ESC [ M for X10, ESC [ < for SGR 1006) and feeds the
/// payload bytes in order.
pub const Decoder = struct {
    /// C MAX_PARAMS: the most SGR parameters read_SGR stores.
    pub const MAX_PARAMS: usize = 9;

    mode: Mode,
    /// X10 payload bytes collected so far.
    bytes: [3]u8 = undefined,
    len: usize = 0,
    /// C SGR_DATA: the SGR parameters and parser state.
    sgr: Sgr = .{},
    /// C SCREEN._mouse_bstate: buttons tracked as pressed, so a release
    /// report can name the button it released.
    pressed: mmask_t = 0,

    pub fn init(mode: Mode) Decoder {
        return .{ .mode = mode };
    }

    /// Drop any partial report, keeping the pressed-button state.
    pub fn reset(self: *Decoder) void {
        self.len = 0;
        self.sgr = .{};
    }

    /// Feed one payload byte.
    pub fn feed(self: *Decoder, byte: u8) Feed {
        switch (self.mode) {
            .x10 => {
                if (self.len == self.bytes.len) {
                    self.reset();
                    return .invalid;
                }
                self.bytes[self.len] = byte;
                self.len += 1;
                if (self.len < self.bytes.len) return .need_more;
                const intro = self.bytes[0];
                const x = self.bytes[1];
                const y = self.bytes[2];
                self.reset();
                return .{ .event = self.decodeX10(intro, x, y) };
            },
            .sgr1006 => {
                if (!self.sgr.step(byte)) return .need_more;
                const sgr = self.sgr;
                self.sgr = .{};
                if (sgr.nerror != 0) return .invalid;
                return .{ .event = self.decodeSgr(sgr) };
            },
        }
    }

    /// C SGR_DATA: read_SGR's accumulated parameters.
    const Sgr = struct {
        params: [MAX_PARAMS]i32 = @splat(0),
        /// C `now`: index of the parameter being built, -1 before the first.
        now: i32 = -1,
        /// C `marker`: the next character starts a parameter.
        marker: bool = true,
        /// Unexpected characters seen.
        nerror: usize = 0,
        /// The final character; 'M' or 'm' for a mouse report.
        final: u8 = 0,

        /// One byte of read_SGR. Returns true at the final character.
        fn step(self: *Sgr, ch: u8) bool {
            switch (ch) {
                '0'...'9' => {
                    if (self.marker) self.now += 1;
                    self.marker = false;
                    if (self.now < 0 or self.now >= @as(i32, MAX_PARAMS)) {
                        self.nerror += 1;
                    } else {
                        const index: usize = @intCast(self.now);
                        self.params[index] = (self.params[index] *| 10) +| @as(i32, ch - '0');
                    }
                },
                ';' => {
                    if (self.marker) self.now += 1;
                    self.marker = true;
                },
                else => {
                    if (ch < 32 or ch > 126) {
                        // C ignores stray bytes outside the printable range.
                        self.nerror += 1;
                    } else if (ch >= 0x40 and ch <= 0x7e) {
                        self.final = ch;
                    } else {
                        self.nerror += 1;
                    }
                },
            }
            return self.final != 0;
        }
    };

    /// C decode_xterm_X10: the three payload bytes of ESC [ M Cb Cx Cy.
    fn decodeX10(self: *Decoder, intro: u8, x_byte: u8, y_byte: u8) MouseEvent {
        var event = MouseEvent{};
        const wheel = (intro & 96) == 96;

        const button: u32 = if (intro >= 96)
            (if (intro >= 160) @as(u32, intro) - 152 else @as(u32, intro) - 92)
        else
            intro & 3;

        if (button > MAX_BUTTONS) {
            event.bstate = REPORT_MOUSE_POSITION;
        } else if (!self.handleWheel(&event, intro, wheel)) {
            if ((self.pressed & BUTTON_PRESSED) != 0) {
                event.bstate = BUTTON_RELEASED;
                var b: u32 = 1;
                while (b <= MAX_BUTTONS) : (b += 1) {
                    if ((self.pressed & maskPress(b)) == 0) {
                        event.bstate &= ~maskRelease(b);
                    }
                }
                self.pressed = 0;
            } else {
                event.bstate = REPORT_MOUSE_POSITION;
            }
        }

        if ((intro & 4) != 0) event.bstate |= BUTTON_SHIFT;
        if ((intro & 8) != 0) event.bstate |= BUTTON_ALT;
        if ((intro & 16) != 0) event.bstate |= BUTTON_CTRL;

        event.x = @as(i32, x_byte) - ' ' - 1;
        event.y = @as(i32, y_byte) - ' ' - 1;
        return event;
    }

    /// C decode_xterm_SGR1006: the parameters of ESC [ < b ; x ; y M|m.
    fn decodeSgr(self: *Decoder, sgr: Sgr) MouseEvent {
        var event = MouseEvent{};
        const b = sgr.params[0];
        const wheel = (b & 64) == 64;
        var b3: i32 = 1 + (b & 3);

        if (b >= 132) {
            b3 = @as(i32, MAX_BUTTONS) + 1;
        } else if (b >= 128) {
            b3 = b - 120; // buttons 8-11
        } else if (b >= 64) {
            b3 = b - 60; // buttons 6-7
        }

        event.id = NORMAL_EVENT;
        if (sgr.final == 'M') {
            _ = self.handleWheel(&event, @intCast(b), wheel);
        } else if (b3 > MAX_BUTTONS) {
            event.bstate = REPORT_MOUSE_POSITION;
        } else {
            const pressed = maskPress(@intCast(b3));
            const released = maskRelease(@intCast(b3));
            if ((self.pressed & pressed) != 0) {
                event.bstate = released;
                self.pressed &= ~pressed;
            } else {
                event.bstate = REPORT_MOUSE_POSITION;
            }
        }

        if ((b & 4) != 0) event.bstate |= BUTTON_SHIFT;
        if ((b & 8) != 0) event.bstate |= BUTTON_ALT;
        if ((b & 16) != 0) event.bstate |= BUTTON_CTRL;

        event.x = if (sgr.params[1] != 0) sgr.params[1] - 1 else 0;
        event.y = if (sgr.params[2] != 0) sgr.params[2] - 1 else 0;
        return event;
    }

    /// C handle_wheel: turn the button number into press bits. Returns false
    /// for the release code, where the caller infers the released buttons.
    fn handleWheel(self: *Decoder, event: *MouseEvent, button: u32, wheel: bool) bool {
        switch (button & 3) {
            0 => {
                if (wheel) {
                    event.bstate = maskPress(4);
                    // Not recorded: a wheel press has no release event.
                } else {
                    self.pressPosition(event, 1);
                }
            },
            1 => {
                if (wheel) {
                    event.bstate = maskPress(5);
                } else {
                    self.pressPosition(event, 2);
                }
            },
            2 => self.pressPosition(event, 3),
            else => {
                event.bstate = REPORT_MOUSE_POSITION;
                return false;
            },
        }
        return true;
    }

    /// C PRESS_POSITION(n): a press bit, or a position report when the
    /// button is already held.
    fn pressPosition(self: *Decoder, event: *MouseEvent, button: u32) void {
        event.bstate = if ((self.pressed & maskPress(button)) != 0)
            REPORT_MOUSE_POSITION
        else
            maskPress(button);
        self.pressed |= maskPress(button);
    }
};

/// C SCREEN's mouse state: the event queue, the requested mask, the click
/// interval and the decoder with its button tracking.
pub const MouseState = struct {
    decoder: Decoder,
    /// C _mouse_mask: the events the application asked for.
    mask: mmask_t = 0,
    /// C _mouse_events: the circular event queue. Unlike C, which hands back
    /// the newest event first, this ring is first in, first out.
    events: [MAX_EVENTS]MouseEvent = @splat(.{}),
    /// Index of the oldest event.
    head: usize = 0,
    /// Number of valid events.
    count: usize = 0,
    /// C _maxclick: the click interval in milliseconds.
    maxclick: i32 = DEFAULT_MAXCLICK,

    pub fn init(mode: Mode) MouseState {
        return .{ .decoder = Decoder.init(mode) };
    }

    /// C mousemask: record the requested events and report the previous
    /// mask. C returns the accepted mask and writes the old one through a
    /// pointer; the return value here is the old mask instead.
    pub fn mousemask(self: *MouseState, newmask: mmask_t) mmask_t {
        const previous = self.mask;
        self.mask = newmask & supported;
        return previous;
    }

    /// Whether mouse reporting is on.
    pub fn isReporting(self: *const MouseState) bool {
        return self.mask != 0;
    }

    /// Append a decoded event, dropping the oldest when the ring is full,
    /// like C overwriting the next slot of its circular list.
    pub fn push(self: *MouseState, event: MouseEvent) void {
        if (self.count == MAX_EVENTS) {
            self.events[self.head] = event;
            self.head = (self.head + 1) % MAX_EVENTS;
            return;
        }
        self.events[(self.head + self.count) % MAX_EVENTS] = event;
        self.count += 1;
    }

    /// C getmouse: pop the next event, or null (C ERR) when none is queued.
    pub fn getmouse(self: *MouseState) ?MouseEvent {
        if (self.count == 0) return null;
        const event = self.events[self.head];
        self.head = (self.head + 1) % MAX_EVENTS;
        self.count -= 1;
        return event;
    }

    /// C ungetmouse: requeue an event at the front so the next getmouse
    /// returns it. Returns false when the queue is full. C also ungetches
    /// KEY_MOUSE onto the keyboard queue; that half belongs to the caller
    /// holding the FIFO.
    pub fn ungetmouse(self: *MouseState, event: MouseEvent) bool {
        if (self.count == MAX_EVENTS) return false;
        self.head = (self.head + MAX_EVENTS - 1) % MAX_EVENTS;
        self.events[self.head] = event;
        self.count += 1;
        return true;
    }

    /// C mouseinterval: store a non-negative click interval and return the
    /// previous one.
    pub fn mouseinterval(self: *MouseState, maxclick: i32) i32 {
        const previous = self.maxclick;
        if (maxclick >= 0) self.maxclick = maxclick;
        return previous;
    }

    /// Feed one payload byte of a mouse report and queue the event when the
    /// report completes.
    pub fn feed(self: *MouseState, byte: u8) Feed {
        const result = self.decoder.feed(byte);
        switch (result) {
            .event => |event| self.push(event),
            else => {},
        }
        return result;
    }
};

/// Feed `bytes` until the decoder stops needing input and return that result.
fn feedAll(decoder: *Decoder, bytes: []const u8) Feed {
    var result: Feed = .need_more;
    for (bytes) |byte| {
        result = decoder.feed(byte);
        switch (result) {
            .need_more => {},
            else => return result,
        }
    }
    return result;
}

fn expectEvent(result: Feed, expected: MouseEvent) !void {
    switch (result) {
        .event => |event| try std.testing.expectEqualDeep(expected, event),
        .need_more => return error.TestExpectedEvent,
        .invalid => return error.TestExpectedEvent,
    }
}

test "X10 bytes decode coordinates and button press and release" {
    var decoder = Decoder.init(.x10);

    // ESC [ M Cb Cx Cy with Cb 32 (button 1 press), Cx 42 and Cy 37:
    // one-based (10, 5) becomes zero-based (9, 4).
    try expectEvent(feedAll(&decoder, &.{ 32, 42, 37 }), .{
        .x = 9,
        .y = 4,
        .bstate = BUTTON1_PRESSED,
    });

    // Cb 35 is the release code; the pressed button is inferred.
    try expectEvent(feedAll(&decoder, &.{ 35, 42, 37 }), .{
        .x = 9,
        .y = 4,
        .bstate = BUTTON1_RELEASED,
    });
}

test "X10 second and third buttons map to their masks" {
    var decoder = Decoder.init(.x10);
    try expectEvent(feedAll(&decoder, &.{ 33, 33, 33 }), .{ .bstate = BUTTON2_PRESSED });
    try expectEvent(feedAll(&decoder, &.{ 34, 33, 33 }), .{ .bstate = BUTTON3_PRESSED });
}

test "X10 modifiers map to shift alt and ctrl bits" {
    const cases = [_]struct { modifier: u8, bit: mmask_t }{
        .{ .modifier = 4, .bit = BUTTON_SHIFT },
        .{ .modifier = 8, .bit = BUTTON_ALT },
        .{ .modifier = 16, .bit = BUTTON_CTRL },
    };
    for (cases) |case| {
        var decoder = Decoder.init(.x10);
        try expectEvent(feedAll(&decoder, &.{ 32 + case.modifier, 33, 33 }), .{
            .bstate = BUTTON1_PRESSED | case.bit,
        });
    }
}

test "SGR press and release decode with M and m terminators" {
    var decoder = Decoder.init(.sgr1006);

    // ESC [ < 0 ; 10 ; 5 M: button 1 press at (9, 4).
    try expectEvent(feedAll(&decoder, "0;10;5M"), .{
        .x = 9,
        .y = 4,
        .bstate = BUTTON1_PRESSED,
    });

    // The trailing lowercase m marks the release of the held button.
    try expectEvent(feedAll(&decoder, "0;10;5m"), .{
        .x = 9,
        .y = 4,
        .bstate = BUTTON1_RELEASED,
    });
}

test "SGR modifiers map to shift alt and ctrl bits" {
    const cases = [_]struct { modifier: i32, bit: mmask_t }{
        .{ .modifier = 4, .bit = BUTTON_SHIFT },
        .{ .modifier = 8, .bit = BUTTON_ALT },
        .{ .modifier = 16, .bit = BUTTON_CTRL },
    };
    for (cases) |case| {
        var decoder = Decoder.init(.sgr1006);
        var buffer: [16]u8 = undefined;
        const sequence = try std.fmt.bufPrint(&buffer, "{};1;1M", .{case.modifier});
        try expectEvent(feedAll(&decoder, sequence), .{
            .x = 0,
            .y = 0,
            .bstate = BUTTON1_PRESSED | case.bit,
        });
    }
}

test "SGR wheel and extra buttons use the extended button numbers" {
    var decoder = Decoder.init(.sgr1006);
    // b 64 is wheel up: button 4 press.
    try expectEvent(feedAll(&decoder, "64;5;5M"), .{ .x = 4, .y = 4, .bstate = BUTTON4_PRESSED });

    var second = Decoder.init(.sgr1006);
    // b 65 is wheel down: button 5 press.
    try expectEvent(feedAll(&second, "65;5;5M"), .{ .x = 4, .y = 4, .bstate = BUTTON5_PRESSED });

    var third = Decoder.init(.sgr1006);
    // b 1 is button 2 press.
    try expectEvent(feedAll(&third, "1;3;3M"), .{ .x = 2, .y = 2, .bstate = BUTTON2_PRESSED });
}

test "invalid SGR parameters are rejected and incomplete reports wait" {
    var decoder = Decoder.init(.sgr1006);
    switch (feedAll(&decoder, "0:1M")) {
        .invalid => {},
        else => return error.TestExpectedInvalid,
    }

    var incomplete = Decoder.init(.sgr1006);
    switch (feedAll(&incomplete, "0;1")) {
        .need_more => {},
        else => return error.TestExpectedNeedMore,
    }
}

test "an X10 report needs exactly three bytes" {
    var decoder = Decoder.init(.x10);
    switch (decoder.feed(32)) {
        .need_more => {},
        else => return error.TestExpectedNeedMore,
    }
    switch (decoder.feed(42)) {
        .need_more => {},
        else => return error.TestExpectedNeedMore,
    }
    try expectEvent(decoder.feed(37), .{ .x = 9, .y = 4, .bstate = BUTTON1_PRESSED });
}

test "modeFromXm reads the private modes after the bracket question" {
    try std.testing.expectEqual(Mode.sgr1006, modeFromXm("\x1b[?1006;1000%?%p1%{1}%=%th%el%;"));
    try std.testing.expectEqual(Mode.x10, modeFromXm("\x1b[?1000%?%p1%{1}%=%th%el%;"));
    // 1005 is not ported, so it keeps the X10 default.
    try std.testing.expectEqual(Mode.x10, modeFromXm("\x1b[?1005;1000%?%p1%{1}%=%th%el%;"));
    try std.testing.expectEqual(Mode.x10, modeFromXm(null));
    try std.testing.expectEqual(Mode.x10, modeFromXm("no modes here"));
    // A 1006-containing longer number is not a match.
    try std.testing.expectEqual(Mode.x10, modeFromXm("\x1b[?10060%?%p1%{1}%=%th%el%;"));
}

test "mousemask reports the previous mask and gates reporting" {
    var state = MouseState.init(.x10);
    try std.testing.expect(!state.isReporting());

    try std.testing.expectEqual(@as(mmask_t, 0), state.mousemask(BUTTON1_PRESSED | BUTTON_SHIFT));
    try std.testing.expect(state.isReporting());
    try std.testing.expectEqual(BUTTON1_PRESSED | BUTTON_SHIFT, state.mask);

    // Unknown bits are dropped, and the whole previous mask comes back.
    const previous = state.mousemask(BUTTON2_RELEASED | 1 << 31);
    try std.testing.expectEqual(BUTTON1_PRESSED | BUTTON_SHIFT, previous);
    try std.testing.expectEqual(BUTTON2_RELEASED, state.mask);

    try std.testing.expectEqual(BUTTON2_RELEASED, state.mousemask(0));
    try std.testing.expect(!state.isReporting());
}

test "getmouse pops in order and reports none when empty" {
    var state = MouseState.init(.x10);
    const first = MouseEvent{ .x = 1, .bstate = BUTTON1_PRESSED };
    const second = MouseEvent{ .x = 2, .bstate = BUTTON1_RELEASED };

    state.push(first);
    state.push(second);
    try std.testing.expectEqualDeep(first, state.getmouse().?);
    try std.testing.expectEqualDeep(second, state.getmouse().?);
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());
}

test "the event ring wraps and drops the oldest when full" {
    var state = MouseState.init(.x10);
    for (0..MAX_EVENTS + 2) |i| {
        state.push(.{ .x = @intCast(i) });
    }
    // The first two events were overwritten.
    for (2..MAX_EVENTS + 2) |i| {
        try std.testing.expectEqual(@as(i32, @intCast(i)), state.getmouse().?.x);
    }
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());
}

test "ungetmouse requeues at the front" {
    var state = MouseState.init(.x10);
    const event = MouseEvent{ .x = 7, .y = 3, .bstate = BUTTON1_CLICKED };
    state.push(event);
    const popped = state.getmouse().?;
    try std.testing.expectEqualDeep(event, popped);

    try std.testing.expect(state.ungetmouse(popped));
    try std.testing.expectEqualDeep(event, state.getmouse().?);
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());
}

test "mouseinterval stores a non-negative interval and returns the old one" {
    var state = MouseState.init(.x10);
    try std.testing.expectEqual(DEFAULT_MAXCLICK, state.mouseinterval(100));
    try std.testing.expectEqual(@as(i32, 100), state.maxclick);

    // A negative value changes nothing but still reports the old interval.
    try std.testing.expectEqual(@as(i32, 100), state.mouseinterval(-1));
    try std.testing.expectEqual(@as(i32, 100), state.maxclick);

    try std.testing.expectEqual(@as(i32, 100), state.mouseinterval(0));
    try std.testing.expectEqual(@as(i32, 0), state.maxclick);
}

test "feed queues a completed report" {
    var state = MouseState.init(.sgr1006);
    for ("0;2;3M") |byte| _ = state.feed(byte);
    const event = state.getmouse().?;
    try std.testing.expectEqual(@as(i32, 1), event.x);
    try std.testing.expectEqual(@as(i32, 2), event.y);
    try std.testing.expectEqual(BUTTON1_PRESSED, event.bstate);
}

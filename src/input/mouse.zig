//! Mouse report decoding and mouse state for wgetch.
//! Mirrors ncurses base/lib_mouse.c: the X10 and SGR 1006 report decoders,
//! the pressed-button tracking that names a released button, the circular
//! event queue, the mousemask, getmouse, ungetmouse and mouseinterval entry
//! points, the _nc_mouse_parse gesture collapse and the wenclose and
//! wmouse_trafo transforms.
//!
//! The decoder is fed bytes from the unified input queue instead of reading
//! the descriptor itself. The report format is injected: `modeFromXm` turns
//! the terminfo XM capability string into a Mode. C times its gesture runs
//! with the read loop's click-interval wait; here events carry timestamps,
//! from explicit event times or an injected clock, so the decoder itself
//! never reads a clock.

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

fn maskClick(button: u32) mmask_t {
    return mouseMask(button, NCURSES_BUTTON_CLICKED);
}

fn maskDoubleClick(button: u32) mmask_t {
    return mouseMask(button, NCURSES_DOUBLE_CLICKED);
}

fn maskTripleClick(button: u32) mmask_t {
    return mouseMask(button, NCURSES_TRIPLE_CLICKED);
}

/// C MASK_CHANGED(x): the older event's press bit and the newer event's
/// release bit agree, so the pair really changed that button.
fn maskChanged(older: MouseEvent, newer: MouseEvent, button: u32) bool {
    return ((older.bstate & maskPress(button)) == 0) ==
        ((newer.bstate & maskRelease(button)) == 0);
}

/// The mouse report format, selected from the XM capability.
pub const Mode = enum { x10, sgr1006 };

/// C init_xterm_mouse: pick the report format from the XM capability
/// string. XM lists private modes after "[?" separated by ';'; 1006 selects
/// SGR encoding and anything else keeps the X10 default. The 1005 UTF-8
/// format is not ported, so it also keeps X10, as in a C build without
/// EXP_XTERM_1005.
pub fn modeFromXm(xm: ?[]const u8) Mode {
    // No XM capability: ncurses defaults to SGR 1006 reporting.
    const string = xm orelse return .sgr1006;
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
    /// Milliseconds on the caller's clock when the report was decoded. C has
    /// no such field: its wgetch loop measures the gap between events
    /// instead. Untimed events never collapse into gestures.
    time_ms: ?i64 = null,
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

/// Milliseconds since an arbitrary epoch, from an injected clock.
pub const ClockFn = *const fn (ctx: *anyopaque) i64;

/// An injected millisecond clock and its context, shaped like the other
/// injected hooks. Gesture timing never reads a clock on its own.
pub const Clock = struct {
    ctx: *anyopaque,
    nowFn: ClockFn,

    pub fn now(self: Clock) i64 {
        return self.nowFn(self.ctx);
    }
};

/// C SCREEN's mouse state: the event queue, the requested masks, the click
/// interval, the pending gesture run and the decoder with its button
/// tracking.
pub const MouseState = struct {
    decoder: Decoder,
    /// C _mouse_mask: the events the application asked for.
    mask: mmask_t = 0,
    /// C _mouse_mask2: `mask` widened with the press, release and click
    /// states gesture assembly needs.
    mask2: mmask_t = 0,
    /// C _mouse_events: the circular event queue. Unlike C, which hands back
    /// the newest event first, this ring is first in, first out.
    events: [MAX_EVENTS]MouseEvent = @splat(.{}),
    /// Index of the oldest event.
    head: usize = 0,
    /// Number of valid events.
    count: usize = 0,
    /// C _maxclick: the click interval in milliseconds.
    maxclick: i32 = DEFAULT_MAXCLICK,
    /// Injected clock: stamps untimed events and expires pending runs.
    clock: ?Clock = null,
    /// The pending gesture run, oldest first: C's events between
    /// `_mouse_eventp` and the last `_nc_mouse_parse` call.
    run: [MAX_EVENTS]MouseEvent = @splat(.{}),
    run_len: usize = 0,

    pub fn init(mode: Mode) MouseState {
        return .{ .decoder = Decoder.init(mode) };
    }

    /// C mousemask: record the requested events and report the previous
    /// mask. C returns the accepted mask and writes the old one through a
    /// pointer; the return value here is the old mask instead.
    pub fn mousemask(self: *MouseState, newmask: mmask_t) mmask_t {
        const previous = self.mask;
        self.mask = newmask & supported;

        // C builds _mouse_mask2 alongside _mouse_mask: requesting a gesture
        // also retains the intermediate states used to assemble it.
        self.mask2 = self.mask;
        var button: u32 = 1;
        while (button <= MAX_BUTTONS) : (button += 1) {
            if ((self.mask2 & mouseMask(button, NCURSES_TRIPLE_CLICKED)) != 0) {
                self.mask2 |= mouseMask(button, NCURSES_DOUBLE_CLICKED);
            }
            if ((self.mask2 & mouseMask(button, NCURSES_DOUBLE_CLICKED)) != 0) {
                self.mask2 |= mouseMask(button, NCURSES_BUTTON_CLICKED);
            }
            if ((self.mask2 & mouseMask(button, NCURSES_BUTTON_CLICKED)) != 0) {
                self.mask2 |= mouseMask(button, NCURSES_BUTTON_PRESSED) |
                    mouseMask(button, NCURSES_BUTTON_RELEASED);
            }
        }
        return previous;
    }

    /// Whether mouse reporting is on.
    pub fn isReporting(self: *const MouseState) bool {
        return self.mask != 0;
    }

    /// Append a decoded event. With an injected clock an untimed event is
    /// stamped with it; timed events join the pending gesture run.
    pub fn push(self: *MouseState, event: MouseEvent) void {
        var stamped = event;
        if (stamped.time_ms == null) {
            if (self.clock) |clock| stamped.time_ms = clock.now();
        }
        self.queue(stamped);
    }

    /// Append a decoded event stamped at `time_ms`.
    pub fn pushAt(self: *MouseState, event: MouseEvent, time_ms: i64) void {
        var stamped = event;
        stamped.time_ms = time_ms;
        self.queue(stamped);
    }

    /// End the pending gesture run and queue the surviving events. Returns
    /// whether the newest one matches the requested mask, C
    /// _nc_mouse_parse's result. C calls this from wgetch when the click
    /// interval expires; with timestamps the caller decides when a run ends.
    pub fn flush(self: *MouseState) bool {
        if (self.run_len == 0) return false;
        const len = self.run_len;
        self.run_len = 0;
        const kept = self.collapseRun(len);
        for (self.run[0..kept]) |event| self.pushRing(event);
        return kept > 0 and (self.run[kept - 1].bstate & self.mask) != 0;
    }

    /// C getmouse: pop the next event, or null (C ERR) when none is queued.
    pub fn getmouse(self: *MouseState) ?MouseEvent {
        self.expireRun();
        if (self.count == 0) return null;
        const event = self.events[self.head];
        self.head = (self.head + 1) % MAX_EVENTS;
        self.count -= 1;
        return event;
    }

    /// C ungetmouse: requeue an event at the front so the next getmouse
    /// returns it. Returns false when the queue is full. C also ungetches
    /// KEY_MOUSE onto the keyboard queue; that half belongs to the caller
    /// holding the FIFO. Gesture assembly is bypassed, as in C, where the
    /// event lands past the run.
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

    /// Feed one payload byte stamped at `time_ms`; a completed report
    /// carries the time of its last byte.
    pub fn feedAt(self: *MouseState, byte: u8, time_ms: i64) Feed {
        const result = self.decoder.feed(byte);
        switch (result) {
            .event => |event| self.pushAt(event, time_ms),
            else => {},
        }
        return result;
    }

    /// Queue an event: timed events join the gesture run, untimed ones go
    /// straight to the ring because a run cannot be split by time without
    /// stamps.
    fn queue(self: *MouseState, event: MouseEvent) void {
        if (event.time_ms == null) {
            _ = self.flush();
            self.pushRing(event);
            return;
        }
        self.append(event);
    }

    /// Append to the gesture run, ending the run first on a gap longer than
    /// the click interval or when the run buffer is full.
    fn append(self: *MouseState, event: MouseEvent) void {
        if (self.run_len > 0) {
            const last = self.run[self.run_len - 1].time_ms.?;
            if (event.time_ms.? - last > self.maxclick or self.run_len == self.run.len) {
                _ = self.flush();
            }
        }
        self.run[self.run_len] = event;
        self.run_len += 1;
    }

    /// Collapse the run when the injected clock shows it older than the
    /// click interval; C's wgetch gets here by its read timeout.
    fn expireRun(self: *MouseState) void {
        if (self.run_len == 0) return;
        const clock = self.clock orelse return;
        const last = self.run[self.run_len - 1].time_ms orelse return;
        if (clock.now() - last > self.maxclick) _ = self.flush();
    }

    /// Append an event to the ring, dropping the oldest when full, like C
    /// overwriting the next slot of its circular list.
    fn pushRing(self: *MouseState, event: MouseEvent) void {
        if (self.count == MAX_EVENTS) {
            self.events[self.head] = event;
            self.head = (self.head + 1) % MAX_EVENTS;
            return;
        }
        self.events[(self.head + self.count) % MAX_EVENTS] = event;
        self.count += 1;
    }

    /// C _nc_mouse_parse's two passes over a run of `len` events: merge
    /// press/release pairs into clicks, then click runs into double and
    /// triple clicks. Leaves the survivors at the front of `run` and returns
    /// how many there are.
    fn collapseRun(self: *MouseState, len: usize) usize {
        // First pass: merge press/release pairs that name the same cell and
        // whose press and release bits agree for every button.
        var ep: usize = 0;
        while (ep + 1 < len) : (ep += 1) {
            const next = ep + 1;
            if (self.run[ep].id == INVALID_EVENT or self.run[next].id == INVALID_EVENT) continue;
            if (self.run[ep].x != self.run[next].x or self.run[ep].y != self.run[next].y) continue;
            if ((self.run[ep].bstate & BUTTON_PRESSED) == 0) continue;
            if ((self.run[next].bstate & BUTTON_PRESSED) != 0) continue;

            var changed = true;
            var button: u32 = 1;
            while (button <= MAX_BUTTONS) : (button += 1) {
                if (!maskChanged(self.run[ep], self.run[next], button)) {
                    changed = false;
                    break;
                }
            }
            if (!changed) continue;

            var merge = false;
            button = 1;
            while (button <= MAX_BUTTONS) : (button += 1) {
                if ((self.mask2 & maskClick(button)) != 0 and
                    (self.run[ep].bstate & maskPress(button)) != 0)
                {
                    self.run[next].bstate &= ~maskRelease(button);
                    self.run[next].bstate |= maskClick(button);
                    merge = true;
                }
            }
            if (merge) self.run[ep].id = INVALID_EVENT;
        }

        // Discard events the application's extended mask does not cover.
        for (self.run[0..len]) |*event| {
            if (event.id != INVALID_EVENT and (event.bstate & self.mask2) == 0) {
                event.id = INVALID_EVENT;
            }
        }

        var kept: usize = 0;
        for (self.run[0..len]) |event| {
            if (event.id == INVALID_EVENT) continue;
            self.run[kept] = event;
            kept += 1;
        }

        // Second pass: merge click runs forward. Click plus click becomes a
        // double click, then double click plus click becomes a triple click,
        // so a triple click is reported by its third event only.
        var i: usize = 0;
        while (i + 1 < kept) {
            if ((self.run[i].bstate & BUTTON_CLICKED) != 0 and
                (self.run[i + 1].bstate & BUTTON_CLICKED) != 0)
            {
                var merge = false;
                var button: u32 = 1;
                while (button <= MAX_BUTTONS) : (button += 1) {
                    if ((self.mask2 & maskDoubleClick(button)) != 0 and
                        (self.run[i].bstate & maskClick(button)) != 0 and
                        (self.run[i + 1].bstate & maskClick(button)) != 0)
                    {
                        self.run[i + 1].bstate &= ~maskClick(button);
                        self.run[i + 1].bstate |= maskDoubleClick(button);
                        merge = true;
                    }
                }
                if (merge) {
                    removeRun(&self.run, i, &kept);
                    continue;
                }
            }
            if ((self.run[i].bstate & BUTTON_DOUBLE_CLICKED) != 0 and
                (self.run[i + 1].bstate & BUTTON_CLICKED) != 0)
            {
                var merge = false;
                var button: u32 = 1;
                while (button <= MAX_BUTTONS) : (button += 1) {
                    if ((self.mask2 & maskTripleClick(button)) != 0 and
                        (self.run[i].bstate & maskDoubleClick(button)) != 0 and
                        (self.run[i + 1].bstate & maskClick(button)) != 0)
                    {
                        self.run[i + 1].bstate &= ~maskClick(button);
                        self.run[i + 1].bstate |= maskTripleClick(button);
                        merge = true;
                    }
                }
                if (merge) {
                    removeRun(&self.run, i, &kept);
                    continue;
                }
            }
            i += 1;
        }
        return kept;
    }
};

/// Shift `run` left over the event at `index` and shrink `count`.
fn removeRun(run: []MouseEvent, index: usize, count: *usize) void {
    var i = index;
    while (i + 1 < count.*) : (i += 1) run[i] = run[i + 1];
    count.* -= 1;
}

/// The geometry of a window in screen cells, taken from the merged WINDOW
/// fields: the origin (begy, begx), the largest valid index (maxy, maxx) and
/// the pad row offset (C _yoffset, which the merged WINDOW does not carry so
/// ordinary windows leave it zero).
pub const WindowRect = struct {
    begy: i32,
    begx: i32,
    maxy: i32,
    maxx: i32,
    yoffset: i32 = 0,
};

/// C wenclose: whether the screen location (y, x) falls inside `rect`. Both
/// edges are inclusive as in C: the covered rows are begy+yoffset through
/// begy+maxy+yoffset and the columns begx through begx+maxx.
pub fn wenclose(rect: WindowRect, y: i32, x: i32) bool {
    const row = y - rect.yoffset;
    return rect.begy <= row and rect.begx <= x and
        (rect.begx + rect.maxx) >= x and (rect.begy + rect.maxy) >= row;
}

/// A cell in screen or window coordinates.
pub const Point = struct { y: i32, x: i32 };

/// C wmouse_trafo: convert `point` between window-relative and screen
/// coordinates. Returns null (C FALSE) when the point is outside the window
/// and leaves the caller's value unchanged, as C does.
pub fn wmouseTrafo(rect: WindowRect, point: Point, to_screen: bool) ?Point {
    if (to_screen) {
        const screen_point = Point{
            .y = point.y + rect.begy + rect.yoffset,
            .x = point.x + rect.begx,
        };
        return if (wenclose(rect, screen_point.y, screen_point.x)) screen_point else null;
    }
    if (!wenclose(rect, point.y, point.x)) return null;
    return .{
        .y = point.y - (rect.begy + rect.yoffset),
        .x = point.x - rect.begx,
    };
}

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
    // No XM capability at all: ncurses defaults to SGR 1006.
    try std.testing.expectEqual(Mode.sgr1006, modeFromXm(null));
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

test "press and release inside the interval collapse to a click" {
    var state = MouseState.init(.sgr1006);
    _ = state.mousemask(ALL_MOUSE_EVENTS);

    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_PRESSED }, 1000);
    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_RELEASED }, 1050);
    try std.testing.expect(state.flush());

    const event = state.getmouse().?;
    try std.testing.expectEqual(BUTTON1_CLICKED, event.bstate);
    try std.testing.expectEqual(@as(i32, 5), event.x);
    try std.testing.expectEqual(@as(i32, 3), event.y);
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());
}

test "a second click inside the interval becomes a double click" {
    var state = MouseState.init(.sgr1006);
    _ = state.mousemask(ALL_MOUSE_EVENTS);

    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_PRESSED }, 1000);
    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_RELEASED }, 1050);
    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_PRESSED }, 1100);
    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_RELEASED }, 1150);
    try std.testing.expect(state.flush());

    try std.testing.expectEqual(BUTTON1_DOUBLE_CLICKED, state.getmouse().?.bstate);
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());
}

test "a third click becomes a triple click on the third event only" {
    var state = MouseState.init(.sgr1006);
    _ = state.mousemask(ALL_MOUSE_EVENTS);

    var time: i64 = 1000;
    for (0..3) |_| {
        state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_PRESSED }, time);
        time += 50;
        state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_RELEASED }, time);
        time += 50;
    }
    try std.testing.expect(state.flush());

    // The first and second clicks were folded into the third: one event,
    // carrying only the triple-click bit.
    const event = state.getmouse().?;
    try std.testing.expectEqual(BUTTON1_TRIPLE_CLICKED, event.bstate);
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());
}

test "a release after the interval leaves the press and release plain" {
    var state = MouseState.init(.sgr1006);
    _ = state.mousemask(ALL_MOUSE_EVENTS);

    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_PRESSED }, 1000);
    // 300 ms is past the 166 ms default interval: the run ends at the press.
    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_RELEASED }, 1300);
    _ = state.flush();

    try std.testing.expectEqual(BUTTON1_PRESSED, state.getmouse().?.bstate);
    try std.testing.expectEqual(BUTTON1_RELEASED, state.getmouse().?.bstate);
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());
}

test "no click merge when the mask does not request clicks" {
    var state = MouseState.init(.sgr1006);
    _ = state.mousemask(BUTTON1_PRESSED | BUTTON1_RELEASED);

    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_PRESSED }, 1000);
    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_RELEASED }, 1050);
    _ = state.flush();

    try std.testing.expectEqual(BUTTON1_PRESSED, state.getmouse().?.bstate);
    try std.testing.expectEqual(BUTTON1_RELEASED, state.getmouse().?.bstate);
}

test "a motion report between press and release prevents the click merge" {
    var state = MouseState.init(.sgr1006);
    _ = state.mousemask(ALL_MOUSE_EVENTS | REPORT_MOUSE_POSITION);

    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_PRESSED }, 1000);
    state.pushAt(.{ .x = 6, .y = 3, .bstate = REPORT_MOUSE_POSITION }, 1010);
    state.pushAt(.{ .x = 5, .y = 3, .bstate = BUTTON1_RELEASED }, 1020);
    _ = state.flush();

    try std.testing.expectEqual(BUTTON1_PRESSED, state.getmouse().?.bstate);
    try std.testing.expectEqual(REPORT_MOUSE_POSITION, state.getmouse().?.bstate);
    try std.testing.expectEqual(BUTTON1_RELEASED, state.getmouse().?.bstate);
}

test "mousemask widens the assembly mask for requested gestures" {
    var state = MouseState.init(.x10);
    _ = state.mousemask(BUTTON1_DOUBLE_CLICKED);
    try std.testing.expectEqual(BUTTON1_DOUBLE_CLICKED, state.mask);
    try std.testing.expect((state.mask2 & BUTTON1_DOUBLE_CLICKED) != 0);
    try std.testing.expect((state.mask2 & BUTTON1_CLICKED) != 0);
    try std.testing.expect((state.mask2 & BUTTON1_PRESSED) != 0);
    try std.testing.expect((state.mask2 & BUTTON1_RELEASED) != 0);
    try std.testing.expect((state.mask2 & BUTTON1_TRIPLE_CLICKED) == 0);

    _ = state.mousemask(BUTTON1_TRIPLE_CLICKED);
    try std.testing.expect((state.mask2 & BUTTON1_DOUBLE_CLICKED) != 0);
    try std.testing.expect((state.mask2 & BUTTON1_CLICKED) != 0);

    _ = state.mousemask(0);
    try std.testing.expectEqual(@as(mmask_t, 0), state.mask2);
}

test "an injected clock stamps events and expires the pending run" {
    const FakeClock = struct {
        time: i64 = 0,
        fn now(ctx: *anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.time;
        }
    };
    var fake = FakeClock{ .time = 1000 };
    var state = MouseState.init(.sgr1006);
    _ = state.mousemask(ALL_MOUSE_EVENTS);
    state.clock = .{ .ctx = &fake, .nowFn = FakeClock.now };

    state.push(.{ .x = 5, .y = 3, .bstate = BUTTON1_PRESSED });
    fake.time = 1050;
    state.push(.{ .x = 5, .y = 3, .bstate = BUTTON1_RELEASED });

    // The run is still open: getmouse has nothing to hand back yet.
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());

    // Once the clock passes the click interval the run collapses.
    fake.time = 1400;
    try std.testing.expectEqual(BUTTON1_CLICKED, state.getmouse().?.bstate);
    try std.testing.expectEqual(@as(?MouseEvent, null), state.getmouse());
}

test "X10 wheel reports map to buttons 4 and 5" {
    var up = Decoder.init(.x10);
    try expectEvent(feedAll(&up, &.{ 96, 33, 33 }), .{ .bstate = BUTTON4_PRESSED });

    var down = Decoder.init(.x10);
    try expectEvent(feedAll(&down, &.{ 97, 33, 33 }), .{ .bstate = BUTTON5_PRESSED });
}

test "wenclose includes the C boundary rows and columns" {
    const rect = WindowRect{ .begy = 2, .begx = 3, .maxy = 5, .maxx = 10 };
    // The covered rows are 2 through 7 and columns 3 through 13.
    try std.testing.expect(wenclose(rect, 2, 3));
    try std.testing.expect(wenclose(rect, 4, 8));
    try std.testing.expect(wenclose(rect, 7, 13));
    try std.testing.expect(!wenclose(rect, 1, 3));
    try std.testing.expect(!wenclose(rect, 2, 2));
    try std.testing.expect(!wenclose(rect, 8, 13));
    try std.testing.expect(!wenclose(rect, 7, 14));

    // A pad's row offset shifts the covered rows down the screen.
    const pad = WindowRect{ .begy = 2, .begx = 3, .maxy = 5, .maxx = 10, .yoffset = 1 };
    try std.testing.expect(!wenclose(pad, 2, 3));
    try std.testing.expect(wenclose(pad, 3, 3));
    try std.testing.expect(wenclose(pad, 8, 13));
    try std.testing.expect(!wenclose(pad, 9, 13));
}

test "wmouseTrafo converts screen to window coordinates and back" {
    const rect = WindowRect{ .begy = 2, .begx = 3, .maxy = 5, .maxx = 10 };

    try std.testing.expectEqual(Point{ .y = 2, .x = 3 }, wmouseTrafo(rect, .{ .y = 0, .x = 0 }, true).?);
    try std.testing.expectEqual(Point{ .y = 7, .x = 13 }, wmouseTrafo(rect, .{ .y = 5, .x = 10 }, true).?);
    try std.testing.expectEqual(Point{ .y = 5, .x = 10 }, wmouseTrafo(rect, .{ .y = 7, .x = 13 }, false).?);

    // Outside the window nothing converts, matching wenclose.
    try std.testing.expectEqual(@as(?Point, null), wmouseTrafo(rect, .{ .y = 8, .x = 13 }, false));
    try std.testing.expectEqual(@as(?Point, null), wmouseTrafo(rect, .{ .y = 1, .x = 3 }, false));
    try std.testing.expectEqual(@as(?Point, null), wmouseTrafo(rect, .{ .y = 7, .x = 14 }, true));

    // The pad row offset applies on the way out and on the way back.
    const pad = WindowRect{ .begy = 2, .begx = 3, .maxy = 5, .maxx = 10, .yoffset = 1 };
    try std.testing.expectEqual(Point{ .y = 3, .x = 3 }, wmouseTrafo(pad, .{ .y = 0, .x = 0 }, true).?);
    try std.testing.expectEqual(Point{ .y = 0, .x = 0 }, wmouseTrafo(pad, .{ .y = 3, .x = 3 }, false).?);
}

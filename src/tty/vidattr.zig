//! Attribute-mode output selection (`vidputs`).
//!
//! Ports the output-selection half of `vidputs` from ncurses 6.4
//! `ncurses/tty/lib_vidattr.c` (lines 110-346): the `A_NORMAL` path that emits
//! `sgr0`, the parameterized `set_attributes` path, and the per-attribute
//! turn-off/turn-on path, with ncurses' magic-cookie limit.
//!
//! The slice is standalone by design. Capability strings and numeric caps
//! arrive in a caller-built `VidCaps` instead of the generated capability
//! module, output goes to a caller-supplied `std.Io.Writer`, color-pair
//! changes are reported to a caller-supplied `ColorHook` so color state stays
//! in the caller, the previous attribute word lives in a caller-owned `State`,
//! and `set_attributes` is expanded by an injected `ExpandFn`. Capability
//! strings are written whole through the writer, so tputs-style padding stays
//! with the caller's writer implementation. Attribute constants come from
//! `src/core/attr.zig`.

const std = @import("std");
const attr = @import("../core/attr.zig");

/// Packed character, attribute flags and color pair word (C `chtype`).
pub const chtype = attr.chtype;
/// Attribute word stored on windows (C `attr_t`, same width as `chtype`).
pub const attr_t = attr.attr_t;

/// Output-write failures, or a `set_attributes` cap with no expander.
pub const Error = std.Io.Writer.Error || error{MissingExpander};

/// NCURSES_ATTR_SHIFT: attribute and color bits start above the character byte.
const attr_shift: u5 = 8;

/// C `NCURSES_BITS`: move a curses.h attribute number into the attribute word.
fn bits(mask: chtype, shift: u5) chtype {
    return mask << (shift + attr_shift);
}

/// Attribute bits from include/curses.h.in (`NCURSES_ATTR_SHIFT` = 8), as
/// defined once in src/core/attr.zig.
const A_NORMAL: chtype = attr.A_NORMAL;
const A_ATTRIBUTES: chtype = attr.A_ATTRIBUTES;
const A_COLOR: chtype = attr.A_COLOR;
const A_STANDOUT: chtype = attr.A_STANDOUT;
const A_UNDERLINE: chtype = attr.A_UNDERLINE;
const A_REVERSE: chtype = attr.A_REVERSE;
const A_BLINK: chtype = attr.A_BLINK;
const A_DIM: chtype = attr.A_DIM;
const A_BOLD: chtype = attr.A_BOLD;
const A_ALTCHARSET: chtype = attr.A_ALTCHARSET;
const A_INVIS: chtype = attr.A_INVIS;
const A_PROTECT: chtype = attr.A_PROTECT;
const A_HORIZONTAL: chtype = attr.A_HORIZONTAL;
const A_LEFT: chtype = attr.A_LEFT;
const A_LOW: chtype = attr.A_LOW;
const A_RIGHT: chtype = attr.A_RIGHT;
const A_TOP: chtype = attr.A_TOP;
const A_VERTICAL: chtype = attr.A_VERTICAL;
const A_ITALIC: chtype = attr.A_ITALIC;

/// C `ALL_BUT_COLOR`: every attribute bit except the color pair field.
const all_but_color: chtype = ~A_COLOR;

/// Attribute bits that the `set_attributes` parameter list covers.
const tparm_attr: attr_t = A_STANDOUT | A_UNDERLINE | A_REVERSE | A_BLINK |
    A_DIM | A_BOLD | A_ALTCHARSET | A_INVIS | A_PROTECT;

/// Order ncurses applies the magic-cookie attribute limit in.
const xmc_table = [_]attr_t{
    A_STANDOUT,
    A_UNDERLINE,
    A_REVERSE,
    A_BLINK,
    A_DIM,
    A_BOLD,
    A_INVIS,
    A_PROTECT,
    A_ITALIC,
};

fn attrOf(word: chtype) attr_t {
    return word & A_ATTRIBUTES;
}

fn pairNumber(word: chtype) u8 {
    return @truncate((word & A_COLOR) >> attr_shift);
}

/// Expands a parameterized capability (`set_attributes`) with the nine
/// attribute flags in ncurses order: standout, underline, reverse, blink,
/// dim, bold, invis, protect, altcharset.
pub const ExpandFn = *const fn (
    writer: *std.Io.Writer,
    format: []const u8,
    params: [9]i32,
) Error!void;

/// Terminal capabilities and limits that `vidputs` reads.
///
/// String fields are the terminfo capabilities of the same name; a null
/// field means the terminal lacks that capability.
pub const VidCaps = struct {
    /// `sgr0`: leave all attributes (but not color).
    exit_attribute_mode: ?[]const u8 = null,
    /// `rmacs`: leave the alternate character set.
    exit_alt_charset_mode: ?[]const u8 = null,
    /// `smacs`: enter the alternate character set.
    enter_alt_charset_mode: ?[]const u8 = null,
    /// `rmul`: leave underline mode.
    exit_underline_mode: ?[]const u8 = null,
    /// `smul`: enter underline mode.
    enter_underline_mode: ?[]const u8 = null,
    /// `rmso`: leave standout mode.
    exit_standout_mode: ?[]const u8 = null,
    /// `smso`: enter standout mode.
    enter_standout_mode: ?[]const u8 = null,
    /// `ritm`: leave italics mode.
    exit_italics_mode: ?[]const u8 = null,
    /// `sitm`: enter italics mode.
    enter_italics_mode: ?[]const u8 = null,
    /// `blink`: enter blink mode.
    enter_blink_mode: ?[]const u8 = null,
    /// `bold`: enter bold mode.
    enter_bold_mode: ?[]const u8 = null,
    /// `dim`: enter half-bright mode.
    enter_dim_mode: ?[]const u8 = null,
    /// `rev`: enter reverse-video mode.
    enter_reverse_mode: ?[]const u8 = null,
    /// `prot`: enter protected mode.
    enter_protected_mode: ?[]const u8 = null,
    /// `invis`: enter invisible mode.
    enter_secure_mode: ?[]const u8 = null,
    /// `smhline`: enter horizontal-line mode (wide build).
    enter_horizontal_hl_mode: ?[]const u8 = null,
    /// `smleft`: enter left-line mode (wide build).
    enter_left_hl_mode: ?[]const u8 = null,
    /// `smlow`: enter low-line mode (wide build).
    enter_low_hl_mode: ?[]const u8 = null,
    /// `smright`: enter right-line mode (wide build).
    enter_right_hl_mode: ?[]const u8 = null,
    /// `smtop`: enter top-line mode (wide build).
    enter_top_hl_mode: ?[]const u8 = null,
    /// `smvert`: enter vertical-line mode (wide build).
    enter_vertical_hl_mode: ?[]const u8 = null,
    /// `sgr`: set attributes from parameters.
    set_attributes: ?[]const u8 = null,

    /// `magic_cookie_glitch > 0`: changing attributes needs padding, so
    /// ncurses limits how many attributes it sets at once.
    magic_cookie: bool = false,
    /// `max_attributes`: how many attributes the magic-cookie limit allows.
    max_attributes: i32 = 1,
    /// SCREEN `_ok_attributes`: attribute bits the terminal supports.
    ok_attributes: attr_t = A_ATTRIBUTES,
    /// `ncv`: attributes that cannot be combined with color.
    no_color_video: i32 = 0,
};

/// Runtime screen state that changes how capabilities are selected.
pub const Options = struct {
    /// C `SP_PARM->_coloron`; true also when there is no screen.
    color_on: bool = true,
    /// C `_coloron && !_default_color`; false when there is no screen.
    fix_pair0: bool = false,
    /// C `SP_PARM->_use_rmul`.
    use_rmul: bool = true,
    /// C `SP_PARM->_use_rmso`.
    use_rmso: bool = true,
    /// C `SP_PARM->_use_ritm`.
    use_ritm: bool = true,
};

/// Caller-owned attribute word (C `_nc_prescreen.previous_attr`).
pub const State = struct {
    previous_attr: chtype = A_NORMAL,
    /// Extended pair emitted by the last call when it overrode the
    /// eight-bit colour field; -1 when the field itself was authoritative.
    previous_ext_pair: i32 = -1,
};

/// Receives color-pair changes. Resolving a pair and emitting `setaf`/`setab`
/// is `_nc_do_color`'s job, which belongs to the color slice; this file only
/// decides when it would be called.
pub const ColorHook = struct {
    context: ?*anyopaque = null,
    /// `emit(context, old_pair, pair, reverse)`.
    emit: ?*const fn (
        context: ?*anyopaque,
        old_pair: i32,
        pair: i32,
        reverse: bool,
    ) void = null,
};

/// Callbacks the caller supplies for work outside this slice.
pub const Hooks = struct {
    color: ColorHook = .{},
    /// Expander for `set_attributes`; without one, using that capability is
    /// an error rather than a silently different escape sequence.
    expand: ?ExpandFn = null,
};

/// Select and emit the terminal sequence that puts the terminal in `newmode`.
///
/// `state.previous_attr` is both the current terminal attribute word and the
/// place the new word is stored, like ncurses' screen attribute field.
pub fn vidputs(
    writer: *std.Io.Writer,
    caps: VidCaps,
    options: Options,
    state: *State,
    newmode_in: chtype,
    hooks: Hooks,
) Error!void {
    return vidputsPair(writer, caps, options, state, newmode_in, null, hooks);
}

/// `vidputs` with an explicit colour pair that may not fit the eight-bit
/// field of `newmode` (extended pairs). The field's clamped bits are only
/// bookkeeping; the override is authoritative for emission.
pub fn vidputsPair(
    writer: *std.Io.Writer,
    caps: VidCaps,
    options: Options,
    state: *State,
    newmode_in: chtype,
    pair_override: ?i32,
    hooks: Hooks,
) Error!void {
    var newmode = newmode_in & A_ATTRIBUTES;
    var previous = attrOf(state.previous_attr);
    var reverse = false;

    // Magic-cookie terminals need padding around every attribute change, so
    // ncurses caps how many attributes it asks for at once.
    if (caps.magic_cookie) {
        const limit: i32 = if (caps.max_attributes <= 0) 1 else caps.max_attributes;
        var used: i32 = 0;
        var retain: chtype = 0;
        for (xmc_table) |entry| {
            if ((entry & caps.ok_attributes) == 0) {
                newmode &= ~entry;
            } else if ((entry & newmode) != 0) {
                if (used >= limit) {
                    newmode &= ~entry;
                    if (newmode == retain) break;
                } else {
                    used += 1;
                    retain = newmode;
                }
            }
        }
    }

    // A terminal that cannot combine color with video attributes gets the
    // colors; reverse is extracted first so the color code can decide it.
    if (((newmode & A_COLOR) != 0 or options.fix_pair0) and caps.no_color_video > 0) {
        const value: u32 = @intCast(caps.no_color_video);
        var mask = bits(
            (value & 63) | ((value & 192) << 1) | ((value & 256) >> 2),
            8,
        );
        if ((mask & A_REVERSE) != 0 and (newmode & A_REVERSE) != 0) {
            reverse = true;
            mask &= ~A_REVERSE;
        }
        newmode &= ~mask;
    }

    if (newmode == previous and pair_override == null) return;
    if (newmode == previous and pair_override != null and state.previous_ext_pair == pair_override.?) return;

    const pair: i32 = pair_override orelse @as(i32, pairNumber(newmode));
    const old_pair: i32 = if (state.previous_ext_pair >= 0) state.previous_ext_pair else @as(i32, pairNumber(previous));

    if (reverse) newmode &= ~A_REVERSE;

    var turn_off: attr_t = (~newmode & previous) & all_but_color;
    var turn_on: attr_t = (newmode & ~(previous & tparm_attr)) & all_but_color;

    setColorsIf(options, hooks.color, previous, old_pair, pair, reverse, pair == 0 and !options.fix_pair0);

    if (newmode == A_NORMAL) {
        if ((previous & A_ALTCHARSET) != 0) {
            if (caps.exit_alt_charset_mode) |cap| {
                try writer.writeAll(cap);
                previous &= ~A_ALTCHARSET;
            }
        }
        if (previous != 0) {
            if (caps.exit_attribute_mode) |cap| {
                try writer.writeAll(cap);
            } else {
                if (options.use_rmul)
                    try turnOff(writer, &turn_off, A_UNDERLINE, caps.exit_underline_mode);
                if (options.use_rmso)
                    try turnOff(writer, &turn_off, A_STANDOUT, caps.exit_standout_mode);
                if (options.use_ritm)
                    try turnOff(writer, &turn_off, A_ITALIC, caps.exit_italics_mode);
            }
            previous &= all_but_color;
        }
        setColorsIf(options, hooks.color, previous, old_pair, pair, reverse, pair != 0 or options.fix_pair0);
    } else if (caps.set_attributes) |sgr| {
        const expand = hooks.expand orelse return error.MissingExpander;
        if (turn_on != 0 or turn_off != 0) {
            const params: [9]i32 = .{
                @intFromBool((newmode & A_STANDOUT) != 0),
                @intFromBool((newmode & A_UNDERLINE) != 0),
                @intFromBool((newmode & A_REVERSE) != 0),
                @intFromBool((newmode & A_BLINK) != 0),
                @intFromBool((newmode & A_DIM) != 0),
                @intFromBool((newmode & A_BOLD) != 0),
                @intFromBool((newmode & A_INVIS) != 0),
                @intFromBool((newmode & A_PROTECT) != 0),
                @intFromBool((newmode & A_ALTCHARSET) != 0),
            };
            try expand(writer, sgr, params);
            previous &= all_but_color;
        }
        if (options.use_ritm) {
            if ((turn_on & A_ITALIC) != 0) {
                try turnOn(writer, turn_on, A_ITALIC, caps.enter_italics_mode);
            } else if ((turn_off & A_ITALIC) != 0) {
                try turnOff(writer, &turn_off, A_ITALIC, caps.exit_italics_mode);
            }
        }
        setColorsIf(options, hooks.color, previous, old_pair, pair, reverse, pair != 0 or options.fix_pair0);
    } else {
        try turnOff(writer, &turn_off, A_ALTCHARSET, caps.exit_alt_charset_mode);
        if (options.use_rmul)
            try turnOff(writer, &turn_off, A_UNDERLINE, caps.exit_underline_mode);
        if (options.use_rmso)
            try turnOff(writer, &turn_off, A_STANDOUT, caps.exit_standout_mode);
        if (options.use_ritm)
            try turnOff(writer, &turn_off, A_ITALIC, caps.exit_italics_mode);
        if (turn_off != 0) {
            if (caps.exit_attribute_mode) |cap| {
                try writer.writeAll(cap);
                turn_on |= newmode & all_but_color;
                previous &= all_but_color;
            }
        }
        setColorsIf(options, hooks.color, previous, old_pair, pair, reverse, pair != 0 or options.fix_pair0);

        try turnOn(writer, turn_on, A_ALTCHARSET, caps.enter_alt_charset_mode);
        try turnOn(writer, turn_on, A_BLINK, caps.enter_blink_mode);
        try turnOn(writer, turn_on, A_BOLD, caps.enter_bold_mode);
        try turnOn(writer, turn_on, A_DIM, caps.enter_dim_mode);
        try turnOn(writer, turn_on, A_REVERSE, caps.enter_reverse_mode);
        try turnOn(writer, turn_on, A_STANDOUT, caps.enter_standout_mode);
        try turnOn(writer, turn_on, A_PROTECT, caps.enter_protected_mode);
        try turnOn(writer, turn_on, A_INVIS, caps.enter_secure_mode);
        try turnOn(writer, turn_on, A_UNDERLINE, caps.enter_underline_mode);
        // ncurses turns italics on here without consulting `_use_ritm`.
        try turnOn(writer, turn_on, A_ITALIC, caps.enter_italics_mode);
        try turnOn(writer, turn_on, A_HORIZONTAL, caps.enter_horizontal_hl_mode);
        try turnOn(writer, turn_on, A_LEFT, caps.enter_left_hl_mode);
        try turnOn(writer, turn_on, A_LOW, caps.enter_low_hl_mode);
        try turnOn(writer, turn_on, A_RIGHT, caps.enter_right_hl_mode);
        try turnOn(writer, turn_on, A_TOP, caps.enter_top_hl_mode);
        try turnOn(writer, turn_on, A_VERTICAL, caps.enter_vertical_hl_mode);
    }

    if (reverse) newmode |= A_REVERSE;

    state.previous_attr = newmode;
    state.previous_ext_pair = pair_override orelse -1;
}

/// C `SetColorsIf`: ask the color hook only when the pair or reverse state
/// actually changes.
fn setColorsIf(
    options: Options,
    color: ColorHook,
    previous: chtype,
    old_pair: i32,
    pair: i32,
    reverse: bool,
    why: bool,
) void {
    if (!options.color_on or !why) return;
    if (pair != old_pair or
        (options.fix_pair0 and pair == 0) or
        (reverse != ((previous & A_REVERSE) != 0)))
    {
        if (color.emit) |emit| {
            emit(color.context, old_pair, pair, reverse);
        }
    }
}

/// C `TurnOn`: emit `mode` when its attribute is wanted and the cap exists.
fn turnOn(
    writer: *std.Io.Writer,
    turn_on: attr_t,
    mask: attr_t,
    mode: ?[]const u8,
) Error!void {
    if ((turn_on & mask) != 0) {
        if (mode) |cap| try writer.writeAll(cap);
    }
}

/// C `TurnOff`: emit `mode` when its attribute is set and the cap exists,
/// then clear the attribute so it is not handled twice.
fn turnOff(
    writer: *std.Io.Writer,
    turn_off: *attr_t,
    mask: attr_t,
    mode: ?[]const u8,
) Error!void {
    if ((turn_off.* & mask) != 0) {
        if (mode) |cap| {
            try writer.writeAll(cap);
            turn_off.* &= ~mask;
        }
    }
}

const testing = std.testing;

fn colorPair(pair: u8) chtype {
    return @as(chtype, pair) << attr_shift;
}

/// Records color hook calls.
const Recorder = struct {
    calls: usize = 0,
    old_pair: i32 = -1,
    pair: i32 = -1,
    reverse: bool = false,

    fn emit(context: ?*anyopaque, old_pair: i32, pair: i32, reverse: bool) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        self.old_pair = old_pair;
        self.pair = pair;
        self.reverse = reverse;
    }

    fn hook(self: *Recorder) ColorHook {
        return .{ .context = self, .emit = emit };
    }
};

/// One vidputs call with its writer, attribute state and captured bytes.
const Harness = struct {
    out: std.Io.Writer.Allocating,
    state: State,

    fn init(from: chtype) Harness {
        return .{
            .out = .init(testing.allocator),
            .state = .{ .previous_attr = from },
        };
    }

    fn deinit(self: *Harness) void {
        self.out.deinit();
    }

    fn run(self: *Harness, caps: VidCaps, options: Options, to: chtype, hooks: Hooks) !void {
        try vidputs(&self.out.writer, caps, options, &self.state, to, hooks);
    }

    fn bytes(self: *Harness) []const u8 {
        return self.out.written();
    }
};

/// xterm-256color `sgr0`, from `TERM=xterm-256color tput sgr0`.
const xterm_sgr0 = "\x1b(B\x1b[m";

test "normal to bold turns on bold" {
    var h: Harness = .init(A_NORMAL);
    defer h.deinit();
    // TERM=xterm-256color tput bold
    try h.run(.{ .enter_bold_mode = "\x1b[1m" }, .{}, A_BOLD, .{});
    try testing.expectEqualStrings("\x1b[1m", h.bytes());
    try testing.expectEqual(@as(chtype, A_BOLD), h.state.previous_attr);
}

test "bold to normal emits sgr0" {
    var h: Harness = .init(A_BOLD);
    defer h.deinit();
    try h.run(.{ .exit_attribute_mode = xterm_sgr0 }, .{}, A_NORMAL, .{});
    try testing.expectEqualStrings(xterm_sgr0, h.bytes());
    try testing.expectEqual(@as(chtype, A_NORMAL), h.state.previous_attr);
}

test "bold to underline resets then turns on underline" {
    var h: Harness = .init(A_BOLD);
    defer h.deinit();
    // TERM=xterm-256color tput sgr0 followed by tput smul
    try h.run(.{
        .exit_attribute_mode = xterm_sgr0,
        .enter_underline_mode = "\x1b[4m",
    }, .{}, A_UNDERLINE, .{});
    try testing.expectEqualStrings(xterm_sgr0 ++ "\x1b[4m", h.bytes());
    try testing.expectEqual(@as(chtype, A_UNDERLINE), h.state.previous_attr);
}

test "color pair change calls the color hook once" {
    var h: Harness = .init(colorPair(1));
    defer h.deinit();
    var recorder: Recorder = .{};
    try h.run(.{}, .{}, colorPair(2), .{ .color = recorder.hook() });
    try testing.expectEqual(@as(usize, 0), h.bytes().len);
    try testing.expectEqual(@as(usize, 1), recorder.calls);
    try testing.expectEqual(@as(i32, 1), recorder.old_pair);
    try testing.expectEqual(@as(i32, 2), recorder.pair);
    try testing.expect(!recorder.reverse);
    try testing.expectEqual(colorPair(2), h.state.previous_attr);
}

test "no-op transition emits nothing" {
    const mode = A_BOLD | colorPair(3);
    var h: Harness = .init(mode);
    defer h.deinit();
    var recorder: Recorder = .{};
    try h.run(.{
        .exit_attribute_mode = xterm_sgr0,
        .enter_bold_mode = "\x1b[1m",
    }, .{}, mode, .{ .color = recorder.hook() });
    try testing.expectEqual(@as(usize, 0), h.bytes().len);
    try testing.expectEqual(@as(usize, 0), recorder.calls);
    try testing.expectEqual(mode, h.state.previous_attr);
}

test "alt charset uses the ACS caps" {
    var h: Harness = .init(A_NORMAL);
    defer h.deinit();
    const caps: VidCaps = .{
        // TERM=xterm-256color tput smacs / tput rmacs / tput sgr0
        .enter_alt_charset_mode = "\x1b(0",
        .exit_alt_charset_mode = "\x1b(B",
        .exit_attribute_mode = xterm_sgr0,
    };
    try h.run(caps, .{}, A_ALTCHARSET, .{});
    try testing.expectEqualStrings("\x1b(0", h.bytes());
    try h.run(caps, .{}, A_NORMAL, .{});
    // Leaving ACS emits rmacs; no other attribute is left, so sgr0 is skipped.
    try testing.expectEqualStrings("\x1b(0\x1b(B", h.bytes());
    try testing.expectEqual(@as(chtype, A_NORMAL), h.state.previous_attr);
}

fn flagExpand(writer: *std.Io.Writer, _: []const u8, params: [9]i32) Error!void {
    for (params, 1..) |flag, index| {
        if (flag != 0) try writer.print("p{d}", .{index});
    }
}

test "set_attributes receives the nine flags in ncurses order" {
    var h: Harness = .init(A_NORMAL);
    defer h.deinit();
    try h.run(.{ .set_attributes = "sgr" }, .{}, A_STANDOUT | A_BOLD | A_ALTCHARSET, .{
        .expand = flagExpand,
    });
    try testing.expectEqualStrings("p1p6p9", h.bytes());
    try testing.expectEqual(@as(chtype, A_STANDOUT | A_BOLD | A_ALTCHARSET), h.state.previous_attr);
}

test "set_attributes without an expander is an error" {
    var h: Harness = .init(A_NORMAL);
    defer h.deinit();
    try testing.expectError(
        error.MissingExpander,
        h.run(.{ .set_attributes = "sgr" }, .{}, A_BOLD, .{}),
    );
}

test "color-only change does not emit set_attributes" {
    var h: Harness = .init(colorPair(1));
    defer h.deinit();
    var recorder: Recorder = .{};
    try h.run(.{ .set_attributes = "sgr" }, .{}, colorPair(2), .{
        .color = recorder.hook(),
        .expand = flagExpand,
    });
    try testing.expectEqual(@as(usize, 0), h.bytes().len);
    try testing.expectEqual(@as(usize, 1), recorder.calls);
}

test "normal without sgr0 turns off underline" {
    var h: Harness = .init(A_UNDERLINE);
    defer h.deinit();
    // TERM=xterm-256color tput rmul
    try h.run(.{ .exit_underline_mode = "\x1b[24m" }, .{}, A_NORMAL, .{});
    try testing.expectEqualStrings("\x1b[24m", h.bytes());
    try testing.expectEqual(@as(chtype, A_NORMAL), h.state.previous_attr);
}

test "use_rmul gates the underline turn-off" {
    var h: Harness = .init(A_UNDERLINE);
    defer h.deinit();
    try h.run(.{ .exit_underline_mode = "\x1b[24m" }, .{ .use_rmul = false }, A_NORMAL, .{});
    try testing.expectEqual(@as(usize, 0), h.bytes().len);
}

test "magic cookie limits the attributes it sets" {
    var h: Harness = .init(A_NORMAL);
    defer h.deinit();
    try h.run(.{
        .enter_bold_mode = "\x1b[1m",
        .enter_underline_mode = "\x1b[4m",
        .magic_cookie = true,
        .ok_attributes = A_BOLD,
        .max_attributes = 1,
    }, .{}, A_BOLD | A_UNDERLINE, .{});
    try testing.expectEqualStrings("\x1b[1m", h.bytes());
    try testing.expectEqual(@as(chtype, A_BOLD), h.state.previous_attr);
}

test "magic cookie suppression is off by default" {
    var h: Harness = .init(A_NORMAL);
    defer h.deinit();
    try h.run(.{
        .enter_bold_mode = "\x1b[1m",
        .enter_underline_mode = "\x1b[4m",
        .ok_attributes = A_BOLD,
        .max_attributes = 1,
    }, .{}, A_BOLD | A_UNDERLINE, .{});
    try testing.expectEqualStrings("\x1b[1m\x1b[4m", h.bytes());
    try testing.expectEqual(@as(chtype, A_BOLD | A_UNDERLINE), h.state.previous_attr);
}

test "no_color_video extracts reverse for the color hook" {
    var h: Harness = .init(A_NORMAL);
    defer h.deinit();
    var recorder: Recorder = .{};
    try h.run(.{
        .enter_bold_mode = "\x1b[1m",
        .enter_reverse_mode = "\x1b[7m",
        // Bit 2 of `ncv` is reverse video.
        .no_color_video = 4,
    }, .{}, A_REVERSE | A_BOLD | colorPair(1), .{ .color = recorder.hook() });
    // Reverse is handed to the color hook instead of the reverse cap.
    try testing.expectEqualStrings("\x1b[1m", h.bytes());
    try testing.expectEqual(@as(usize, 1), recorder.calls);
    try testing.expect(recorder.reverse);
    try testing.expectEqual(A_REVERSE | A_BOLD | colorPair(1), h.state.previous_attr);
}

test "reverse change alone calls the color hook" {
    var h: Harness = .init(A_REVERSE);
    defer h.deinit();
    var recorder: Recorder = .{};
    try h.run(.{ .enter_bold_mode = "\x1b[1m" }, .{}, A_BOLD, .{ .color = recorder.hook() });
    try testing.expectEqualStrings("\x1b[1m", h.bytes());
    try testing.expectEqual(@as(usize, 1), recorder.calls);
    try testing.expect(!recorder.reverse);
}

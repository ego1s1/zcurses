//! Terminal screen entry, exit and resume.
//!
//! Ports `_nc_mvcur_resume` and `_nc_mvcur_wrap` from ncurses 6.4
//! `ncurses/tty/lib_mvcur.c` (lines 288-320 and 470-500) and
//! `_nc_screen_resume` from `ncurses/tty/tty_update.c` (lines 2150-2199).
//! Resuming enters the alternate screen, resets the scroll region to the full
//! screen and forgets the physical cursor. Wrapping parks the cursor at the
//! bottom left, resets the scroll region and leaves the alternate screen.
//! Resuming the screen puts the terminal modes back to normal and forces the
//! next update to repaint from scratch through the `ops.CLEAR` flag from
//! `base/ops.zig`.
//!
//! Capabilities arrive in `Caps`; output goes through a caller-supplied
//! `putchar.Emitter`, so the caller injects the writer, cursor state and
//! tputs options.
//!
//! Not ported: the color-pair reset and user-defined color restore in
//! `_nc_screen_resume`, and the cursor-shape restore (`curs_set`) in
//! `_nc_mvcur_resume`, which belong to the color and cursor slices.

const std = @import("std");
const attr = @import("../core/attr.zig");
const screen = @import("../core/screen.zig");
const base_ops = @import("../base/ops.zig");
const putchar = @import("putchar.zig");

pub const Error = putchar.Error;

/// Capabilities used when entering, leaving and resuming the screen.
///
/// Field names are terminfo short names. The caller resolves them from a
/// `Termtype` during integration; tests inject literals.
pub const Caps = struct {
    /// enter_ca_mode (smcup).
    enter_ca_mode: ?[]const u8 = null,
    /// exit_ca_mode (rmcup).
    exit_ca_mode: ?[]const u8 = null,
    /// change_scroll_region (csr).
    change_scroll_region: ?[]const u8 = null,
    /// exit_attribute_mode (sgr0).
    exit_attribute_mode: ?[]const u8 = null,
    /// exit_alt_charset_mode (rmacs).
    exit_alt_charset_mode: ?[]const u8 = null,
    /// exit_standout_mode (rmso).
    exit_standout_mode: ?[]const u8 = null,
    /// exit_underline_mode (rmul).
    exit_underline_mode: ?[]const u8 = null,
    /// exit_insert_mode (rmir).
    exit_insert_mode: ?[]const u8 = null,
    /// enter_am_mode (smam).
    enter_am_mode: ?[]const u8 = null,
    /// exit_am_mode (rmam).
    exit_am_mode: ?[]const u8 = null,
    /// auto_right_margin (am).
    auto_right_margin: bool = true,
};

/// C doupdate's resume block: `_nc_mvcur_resume` then `_nc_screen_resume`.
pub fn resumeFromSuspend(em: *putchar.Emitter, sp: *screen.Screen, caps: Caps) Error!void {
    try mvcurResume(em, caps);
    try screenResume(em, sp, caps);
}

/// C `_nc_mvcur_resume`: enter the alternate screen, reset the scroll region
/// to the full screen and forget the physical cursor.
pub fn mvcurResume(em: *putchar.Emitter, caps: Caps) Error!void {
    try enterAltScreen(em, caps);
    try resetScrollRegion(em, caps);
    // csr may have moved the cursor; C invalidates it here for that reason.
    em.cursor.invalidate();
}

/// C `_nc_mvcur_wrap`: park the cursor at the bottom left, leave the
/// alternate screen and reset the terminal's tab counter.
pub fn mvcurWrap(em: *putchar.Emitter, caps: Caps) Error!void {
    // C resets the region only when resuming. Resetting it here too keeps a
    // region set by the application from leaking into the outer screen.
    try resetScrollRegion(em, caps);
    em.cursor.invalidate();
    em.goTo(em.rows - 1, 0) catch |err| switch (err) {
        // C ignores a failed TINFO_MVCUR; the alternate-screen exit below
        // must still run.
        error.NoMotion => {},
        else => return err,
    };
    try exitAltScreen(em, caps);
    try em.writer.writeByte('\r');
}

/// C `enter_ca_mode`: switch to the alternate screen.
pub fn enterAltScreen(em: *putchar.Emitter, caps: Caps) Error!void {
    if (caps.enter_ca_mode) |cap| try em.putCap(cap, 1);
}

/// C `exit_ca_mode`: switch back from the alternate screen.
pub fn exitAltScreen(em: *putchar.Emitter, caps: Caps) Error!void {
    if (caps.exit_ca_mode) |cap| try em.putCap(cap, 1);
}

/// C `reset_scroll_region`: put the scroll region back to the full screen.
pub fn resetScrollRegion(em: *putchar.Emitter, caps: Caps) Error!void {
    if (caps.change_scroll_region) |cap| {
        try em.putCapParams(cap, &.{ 0, em.rows - 1 });
    }
}

/// C `_nc_screen_resume`: put attributes back to normal and force the next
/// update to repaint every line.
pub fn screenResume(em: *putchar.Emitter, sp: *screen.Screen, caps: Caps) Error!void {
    // SetAttr(SCREEN_ATTRS(SP_PARM), A_NORMAL).
    em.attr_state.previous_attr = attr.A_NORMAL;
    // NewScreen->_clear = TRUE, recorded with the base/ops.zig convention;
    // doupdate consumes it and clears the flag after the full repaint.
    if (sp.newscr) |newscr| newscr.flags |= base_ops.CLEAR;

    if (caps.exit_attribute_mode) |cap| {
        try em.putCap(cap, 1);
    } else {
        if (caps.exit_alt_charset_mode) |cap| try em.putCap(cap, 1);
        if (caps.exit_standout_mode) |cap| try em.putCap(cap, 1);
        if (caps.exit_underline_mode) |cap| try em.putCap(cap, 1);
    }
    if (caps.exit_insert_mode) |cap| try em.putCap(cap, 1);
    if (caps.enter_am_mode != null and caps.exit_am_mode != null) {
        if (caps.auto_right_margin) {
            try em.putCap(caps.enter_am_mode.?, 1);
        } else {
            try em.putCap(caps.exit_am_mode.?, 1);
        }
    }
}

const testing = std.testing;

fn testEmitter(writer: *std.Io.Writer, rows: i32, cols: i32) putchar.Emitter {
    return .{
        .writer = writer,
        .rows = rows,
        .cols = cols,
        .move_caps = .{ .cup = "\x1b[%i%p1%d;%p2%dH" },
        .move_costs = .{ .cup = 8 },
    };
}

test "entering the alternate screen resets the scroll region and cursor" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 3, 4);
    em.cursor = .{ .row = 1, .col = 2 };

    try mvcurResume(&em, .{
        .enter_ca_mode = "<SM>",
        .change_scroll_region = "\x1b[%i%p1%d;%p2%dr",
    });

    try testing.expectEqualStrings("<SM>\x1b[1;3r", writer.buffered());
    try testing.expect(!em.cursor.isKnown());
}

test "leaving the alternate screen parks the cursor, resets the region and exits" {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 3, 4);
    em.cursor = .{ .row = 0, .col = 0 };

    try mvcurWrap(&em, .{
        .exit_ca_mode = "<RM>",
        .change_scroll_region = "\x1b[%i%p1%d;%p2%dr",
    });

    try testing.expectEqualStrings("\x1b[1;3r\x1b[3;1H<RM>\r", writer.buffered());
    try testing.expectEqual(@as(i32, 2), em.cursor.row);
    try testing.expectEqual(@as(i32, 0), em.cursor.col);
}

test "wrap still exits when the cursor cannot be placed" {
    var buffer: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 3, 4);
    em.move_caps = .{};

    try mvcurWrap(&em, .{ .exit_ca_mode = "<RM>" });

    try testing.expectEqualStrings("<RM>\r", writer.buffered());
    try testing.expect(!em.cursor.isKnown());
}

test "resume forces a full redraw and resets the terminal modes" {
    const sp = try screen.newterm(testing.allocator, 2, 4);
    defer screen.delscreen(sp);
    sp.newscr.?.flags &= ~base_ops.CLEAR;

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);
    em.attr_state.previous_attr = attr.A_BOLD;

    try screenResume(&em, sp, .{
        .exit_attribute_mode = "<SGR0>",
        .exit_insert_mode = "<RMI>",
        .enter_am_mode = "<AM>",
        .exit_am_mode = "<NOM>",
    });

    try testing.expectEqualStrings("<SGR0><RMI><AM>", writer.buffered());
    try testing.expect(base_ops.isCleared(sp.newscr.?));
    try testing.expectEqual(attr.A_NORMAL, em.attr_state.previous_attr);
}

test "screen resume leaves auto margin off when the terminal has no am" {
    const sp = try screen.newterm(testing.allocator, 2, 4);
    defer screen.delscreen(sp);

    var buffer: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);

    try screenResume(&em, sp, .{
        .enter_am_mode = "<AM>",
        .exit_am_mode = "<NOM>",
        .auto_right_margin = false,
    });

    try testing.expectEqualStrings("<NOM>", writer.buffered());
}

test "screen resume falls back to the individual exit modes" {
    const sp = try screen.newterm(testing.allocator, 2, 4);
    defer screen.delscreen(sp);

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);

    try screenResume(&em, sp, .{
        .exit_alt_charset_mode = "<RACS>",
        .exit_standout_mode = "<RSO>",
        .exit_underline_mode = "<RUL>",
    });

    try testing.expectEqualStrings("<RACS><RSO><RUL>", writer.buffered());
}

test "resume enters the alternate screen then forces the redraw" {
    const sp = try screen.newterm(testing.allocator, 2, 4);
    defer screen.delscreen(sp);
    sp.newscr.?.flags &= ~base_ops.CLEAR;

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var em = testEmitter(&writer, 2, 4);

    try resumeFromSuspend(&em, sp, .{
        .enter_ca_mode = "<SM>",
        .exit_attribute_mode = "<SGR0>",
    });

    try testing.expectEqualStrings("<SM><SGR0>", writer.buffered());
    try testing.expect(base_ops.isCleared(sp.newscr.?));
    try testing.expect(!em.cursor.isKnown());
}

//! Panel stack for ncurses: PANEL nodes over merged WINDOWs plus composition
//! of the visible stack into a target window.
//! Mirrors ncurses/panel/panel.h (struct panel), panel.priv.h (PANEL_UPDATE,
//! PANEL_UNLINK and HIDE_PANEL) and the p_*.c entry points.
//!
//! The stack is caller-owned (`PanelStack`), so independent terminals can
//! coexist without globals. C keeps its stack on the SCREEN hook; this slice
//! deliberately does not add a hook field to the merged SCREEN and takes the
//! stack explicitly instead, with `updatePanels` composing into a
//! caller-supplied target window. The stdscr pseudo-panel at the bottom of
//! the C stack is folded into that target rather than being a node.
//!
//! Windows are not owned here: the caller creates and destroys them. Panel
//! nodes are allocator-owned and freed with `delPanel`.

const std = @import("std");
const addch = @import("base/addch.zig");
const cell = @import("core/cell.zig");
const line = @import("core/line.zig");
const window = @import("core/window.zig");

/// One entry of the panel stack (C `struct panel` in panel.h).
pub const Panel = struct {
    /// C `win`: the window this panel displays.
    win: *window.Window,
    /// Panel below this one (C `below`); null at the bottom.
    below: ?*Panel = null,
    /// Panel above this one (C `above`); null at the top.
    above: ?*Panel = null,
    /// Opaque application slot (C `user`).
    user: ?*const anyopaque = null,
    /// C keeps hidden panels unlinked from the stack; this records that
    /// state so callers can inspect it without walking the links.
    hidden: bool = true,
};

/// A stack of panels, bottom to top. The caller owns it; nodes are linked
/// through their own `above` and `below` fields.
pub const PanelStack = struct {
    /// Topmost shown panel (C `_nc_top_panel`); null when nothing is shown.
    top: ?*Panel = null,
    /// Bottommost shown panel (C `_nc_bottom_panel`); null when empty.
    bottom: ?*Panel = null,
};

/// C new_panel: allocate a panel over `win` and show it on top of the stack.
/// The node is freed with `delPanel`, never by the stack itself.
pub fn newPanel(allocator: std.mem.Allocator, stack: *PanelStack, win: *window.Window) !*Panel {
    const pan = try allocator.create(Panel);
    pan.* = .{ .win = win };
    pushTop(stack, pan);
    return pan;
}

/// C del_panel: remove the panel from the stack if shown, then free it.
pub fn delPanel(allocator: std.mem.Allocator, stack: *PanelStack, pan: *Panel) void {
    hidePanel(stack, pan);
    allocator.destroy(pan);
}

/// C replace_panel: point the panel at a different window. The stack links
/// are untouched. C touches the old window and marks overlapping panels
/// changed first; here `updatePanels` recomposes the stack, so the caller
/// only touches the new window when it wants that.
pub fn replacePanel(pan: *Panel, win: *window.Window) void {
    pan.win = win;
}

/// C move_panel's mvwin step: reposition the panel's window and touch it.
/// Without a SCREEN in this slice only the origin itself can be checked; the
/// screen-bound check mvwin performs lands with the SCREEN hook.
pub const MoveError = error{ InvalidWindow, OutOfBounds };

pub fn movePanel(pan: *Panel, y: i32, x: i32) MoveError!void {
    if (pan.win.flags & window.ISPAD != 0) return error.InvalidWindow;
    if (y < 0 or x < 0) return error.OutOfBounds;
    if (y > @as(i32, std.math.maxInt(line.NCURSES_SIZE_T)) or
        x > @as(i32, std.math.maxInt(line.NCURSES_SIZE_T)))
    {
        return error.OutOfBounds;
    }
    pan.win.begy = @intCast(y);
    pan.win.begx = @intCast(x);
    pan.win.touch();
}

/// C hide_panel: unlink a shown panel from the stack. Hiding an already
/// hidden panel is a no-op, matching C's HIDE_PANEL, which only acts when
/// the panel is linked. C also touches the hidden window and marks
/// overlapping panels changed so the vacated area repaints; the next
/// `updatePanels` recomposes the remaining stack instead.
pub fn hidePanel(stack: *PanelStack, pan: *Panel) void {
    if (pan.hidden) return;
    unlink(stack, pan);
}

/// C show_panel: put a panel on top of the stack, removing it from its old
/// position first when it is already shown. Showing the top panel is a
/// no-op, as in C.
pub fn showPanel(stack: *PanelStack, pan: *Panel) void {
    if (stack.top == pan) return;
    if (!pan.hidden) unlink(stack, pan);
    pushTop(stack, pan);
}

/// C top_panel: alias of `showPanel`.
pub fn topPanel(stack: *PanelStack, pan: *Panel) void {
    showPanel(stack, pan);
}

/// C bottom_panel: put a panel at the bottom of the stack, removing it from
/// its old position first when it is already shown.
pub fn bottomPanel(stack: *PanelStack, pan: *Panel) void {
    if (stack.bottom == pan) return;
    if (!pan.hidden) unlink(stack, pan);
    pushBottom(stack, pan);
}

/// C panel_above: the panel above `pan`, or the bottom panel when `pan` is
/// null (the C pseudo-panel is not represented here).
pub fn panelAbove(stack: *const PanelStack, pan: ?*const Panel) ?*Panel {
    if (pan) |p| return p.above;
    return stack.bottom;
}

/// C panel_below: the panel below `pan`, or the top panel when `pan` is
/// null (the C pseudo-panel is not represented here).
pub fn panelBelow(stack: *const PanelStack, pan: ?*const Panel) ?*Panel {
    if (pan) |p| return p.below;
    return stack.top;
}

/// C update_panels without wnoutrefresh: compose every visible panel, bottom
/// to top, into `target`, clipping at the target's bounds. Each composed
/// target row is marked changed over the painted columns through the merged
/// line model, so the refresh path repaints exactly those cells.
///
/// C is incremental: wnoutrefresh copies only a window's changed range, and
/// hide, move and replace propagate touches to overlapping panels. Painting
/// each visible window's full rectangle instead makes the target always hold
/// the current stack image and matches C whenever the panel windows are fully
/// touched, which is the usual case after drawing.
pub fn updatePanels(stack: *const PanelStack, target: *window.Window) void {
    var it = stack.bottom;
    while (it) |pan| : (it = pan.above) {
        if (pan.hidden) continue;
        compose(pan.win, target);
    }
}

/// Paint one window's visible rectangle into `target`, clipped at the
/// target's bounds, marking each painted row changed over the painted span.
fn compose(source: *window.Window, target: *window.Window) void {
    if (source.maxy < 0 or source.maxx < 0 or target.maxy < 0 or target.maxx < 0) return;
    if (source.begy < 0 or source.begx < 0) return;

    const target_height = target.height();
    const target_width = target.width();
    const start_y: usize = @intCast(source.begy);
    const start_x: usize = @intCast(source.begx);
    if (start_y >= target_height or start_x >= target_width) return;

    const rows = @min(source.height(), target_height - start_y);
    const columns = @min(source.width(), target_width - start_x);

    for (0..rows) |y| {
        const src_row = &source.line[y];
        const dst_row = &target.line[start_y + y];
        @memcpy(dst_row.text[start_x..][0..columns], src_row.text[0..columns]);
        addch.changedRange(dst_row, @intCast(start_x), @intCast(start_x + columns - 1));
    }
}

/// C PANEL_UNLINK: remove a shown panel, repairing the stack ends.
fn unlink(stack: *PanelStack, pan: *Panel) void {
    if (pan.below) |below| {
        below.above = pan.above;
    } else if (stack.bottom == pan) {
        stack.bottom = pan.above;
    }
    if (pan.above) |above| {
        above.below = pan.below;
    } else if (stack.top == pan) {
        stack.top = pan.below;
    }
    pan.above = null;
    pan.below = null;
    pan.hidden = true;
}

/// Link a panel at the top of the stack.
fn pushTop(stack: *PanelStack, pan: *Panel) void {
    pan.above = null;
    pan.below = stack.top;
    if (stack.top) |top| {
        top.above = pan;
    } else {
        stack.bottom = pan;
    }
    stack.top = pan;
    pan.hidden = false;
}

/// Link a panel at the bottom of the stack.
fn pushBottom(stack: *PanelStack, pan: *Panel) void {
    pan.below = null;
    pan.above = stack.bottom;
    if (stack.bottom) |bottom| {
        bottom.below = pan;
    } else {
        stack.top = pan;
    }
    stack.bottom = pan;
    pan.hidden = false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn charCell(ch: u8) cell.NCURSES_CH_T {
    var c = line.blankCell();
    c.chars[0] = ch;
    return c;
}

fn fill(win: *window.Window, ch: u8) !void {
    for (0..win.height()) |y| {
        for (0..win.width()) |x| {
            try win.setCell(y, x, charCell(ch));
        }
    }
}

fn expectChar(win: *window.Window, y: usize, x: usize, ch: u8) !void {
    try testing.expectEqual(@as(cell.wchar_t, ch), (try win.getCell(y, x)).chars[0]);
}

test "stack order after create hide show and move" {
    var stack = PanelStack{};
    const allocator = testing.allocator;

    const win_a = try window.create(allocator, 2, 2, 0, 0, 0);
    defer window.destroy(win_a, allocator);
    const win_b = try window.create(allocator, 2, 2, 2, 2, 0);
    defer window.destroy(win_b, allocator);

    const a = try newPanel(allocator, &stack, win_a);
    defer delPanel(allocator, &stack, a);
    const b = try newPanel(allocator, &stack, win_b);
    defer delPanel(allocator, &stack, b);

    // new_panel pushes on top.
    try testing.expectEqual(a, stack.bottom.?);
    try testing.expectEqual(b, stack.top.?);
    try testing.expect(!a.hidden);
    try testing.expect(!b.hidden);

    hidePanel(&stack, b);
    try testing.expect(b.hidden);
    try testing.expectEqual(a, stack.top.?);
    try testing.expectEqual(a, stack.bottom.?);
    try testing.expectEqual(@as(?*Panel, null), a.above);
    try testing.expectEqual(@as(?*Panel, null), a.below);

    showPanel(&stack, b);
    try testing.expect(!b.hidden);
    try testing.expectEqual(b, stack.top.?);
    try testing.expectEqual(a, b.below.?);

    try movePanel(b, 4, 5);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win_b.begy);
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 5), win_b.begx);
    // Moving does not change the stack position.
    try testing.expectEqual(b, stack.top.?);
    try testing.expectEqual(a, stack.bottom.?);

    try testing.expectError(error.OutOfBounds, movePanel(b, -1, 0));
    try testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), win_b.begy);
}

test "panelAbove and panelBelow chain" {
    var stack = PanelStack{};
    const allocator = testing.allocator;

    try testing.expectEqual(@as(?*Panel, null), panelAbove(&stack, null));
    try testing.expectEqual(@as(?*Panel, null), panelBelow(&stack, null));

    const win_a = try window.create(allocator, 2, 2, 0, 0, 0);
    defer window.destroy(win_a, allocator);
    const win_b = try window.create(allocator, 2, 2, 1, 1, 0);
    defer window.destroy(win_b, allocator);
    const win_c = try window.create(allocator, 2, 2, 2, 2, 0);
    defer window.destroy(win_c, allocator);

    const a = try newPanel(allocator, &stack, win_a);
    defer delPanel(allocator, &stack, a);
    const b = try newPanel(allocator, &stack, win_b);
    defer delPanel(allocator, &stack, b);
    const c = try newPanel(allocator, &stack, win_c);
    defer delPanel(allocator, &stack, c);

    // a is the bottom, c the top.
    try testing.expectEqual(a, panelAbove(&stack, null));
    try testing.expectEqual(b, panelAbove(&stack, a));
    try testing.expectEqual(c, panelAbove(&stack, b));
    try testing.expectEqual(@as(?*Panel, null), panelAbove(&stack, c));

    try testing.expectEqual(c, panelBelow(&stack, null));
    try testing.expectEqual(b, panelBelow(&stack, c));
    try testing.expectEqual(a, panelBelow(&stack, b));
    try testing.expectEqual(@as(?*Panel, null), panelBelow(&stack, a));

    // A hidden panel leaves the chain.
    hidePanel(&stack, b);
    try testing.expectEqual(c, panelAbove(&stack, a));
    try testing.expectEqual(a, panelBelow(&stack, c));
}

test "topPanel and bottomPanel reorder the stack" {
    var stack = PanelStack{};
    const allocator = testing.allocator;

    const win_a = try window.create(allocator, 2, 2, 0, 0, 0);
    defer window.destroy(win_a, allocator);
    const win_b = try window.create(allocator, 2, 2, 1, 1, 0);
    defer window.destroy(win_b, allocator);
    const win_c = try window.create(allocator, 2, 2, 2, 2, 0);
    defer window.destroy(win_c, allocator);

    const a = try newPanel(allocator, &stack, win_a);
    defer delPanel(allocator, &stack, a);
    const b = try newPanel(allocator, &stack, win_b);
    defer delPanel(allocator, &stack, b);
    const c = try newPanel(allocator, &stack, win_c);
    defer delPanel(allocator, &stack, c);

    // From bottom a, b, c top, move c to the bottom: c, a, b.
    bottomPanel(&stack, c);
    try testing.expectEqual(c, stack.bottom.?);
    try testing.expectEqual(b, stack.top.?);
    try testing.expectEqual(a, c.above.?);
    try testing.expectEqual(b, a.above.?);

    // Move a to the top: c, b, a.
    topPanel(&stack, a);
    try testing.expectEqual(c, stack.bottom.?);
    try testing.expectEqual(a, stack.top.?);
    try testing.expectEqual(b, c.above.?);
    try testing.expectEqual(a, b.above.?);

    // Reordering the top or bottom panel is a no-op.
    topPanel(&stack, a);
    bottomPanel(&stack, c);
    try testing.expectEqual(c, stack.bottom.?);
    try testing.expectEqual(a, stack.top.?);
}

test "replacePanel swaps the window without moving the panel" {
    var stack = PanelStack{};
    const allocator = testing.allocator;

    const first = try window.create(allocator, 2, 2, 0, 0, 0);
    defer window.destroy(first, allocator);
    const second = try window.create(allocator, 3, 3, 1, 1, 0);
    defer window.destroy(second, allocator);

    const pan = try newPanel(allocator, &stack, first);
    defer delPanel(allocator, &stack, pan);

    replacePanel(pan, second);
    try testing.expectEqual(second, pan.win);
    try testing.expectEqual(pan, stack.top.?);
    try testing.expectEqual(pan, stack.bottom.?);
}

test "updatePanels composes overlapping panels bottom to top" {
    var stack = PanelStack{};
    const allocator = testing.allocator;

    const lower_win = try window.create(allocator, 5, 5, 0, 0, 0);
    defer window.destroy(lower_win, allocator);
    const upper_win = try window.create(allocator, 3, 3, 1, 1, 0);
    defer window.destroy(upper_win, allocator);
    const target = try window.create(allocator, 5, 5, 0, 0, 0);
    defer window.destroy(target, allocator);

    try fill(lower_win, 'L');
    try fill(upper_win, 'U');

    const lower = try newPanel(allocator, &stack, lower_win);
    defer delPanel(allocator, &stack, lower);
    const upper = try newPanel(allocator, &stack, upper_win);
    defer delPanel(allocator, &stack, upper);

    // Start untouched so the marking below is observable.
    target.untouch();
    updatePanels(&stack, target);

    const expected = [_][]const u8{
        "LLLLL",
        "LUUUL",
        "LUUUL",
        "LUUUL",
        "LLLLL",
    };
    for (expected, 0..) |row, y| {
        for (row, 0..) |ch, x| try expectChar(target, y, x, ch);
    }

    // Every composed row is marked over its painted span.
    for (0..5) |y| {
        try testing.expectEqual(@as(line.NCURSES_SIZE_T, 0), target.line[y].firstchar);
        try testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), target.line[y].lastchar);
    }
}

test "hidden panel is skipped by updatePanels" {
    var stack = PanelStack{};
    const allocator = testing.allocator;

    const lower_win = try window.create(allocator, 4, 4, 0, 0, 0);
    defer window.destroy(lower_win, allocator);
    const upper_win = try window.create(allocator, 2, 2, 1, 1, 0);
    defer window.destroy(upper_win, allocator);
    const target = try window.create(allocator, 4, 4, 0, 0, 0);
    defer window.destroy(target, allocator);

    try fill(lower_win, 'L');
    try fill(upper_win, 'U');

    const lower = try newPanel(allocator, &stack, lower_win);
    defer delPanel(allocator, &stack, lower);
    const upper = try newPanel(allocator, &stack, upper_win);
    defer delPanel(allocator, &stack, upper);

    updatePanels(&stack, target);
    try expectChar(target, 0, 0, 'L');
    try expectChar(target, 1, 1, 'U');
    try expectChar(target, 2, 2, 'U');

    hidePanel(&stack, upper);
    updatePanels(&stack, target);
    for (0..4) |y| {
        for (0..4) |x| try expectChar(target, y, x, 'L');
    }
}

test "updatePanels clips at target bounds" {
    var stack = PanelStack{};
    const allocator = testing.allocator;

    // A 6 by 6 panel at row 1, column 3 on a 4 by 5 target.
    const source = try window.create(allocator, 6, 6, 1, 3, 0);
    defer window.destroy(source, allocator);
    const target = try window.create(allocator, 4, 5, 0, 0, 0);
    defer window.destroy(target, allocator);

    try fill(source, 'S');

    const pan = try newPanel(allocator, &stack, source);
    defer delPanel(allocator, &stack, pan);

    target.untouch();
    updatePanels(&stack, target);

    // Rows 1 to 3 and columns 3 to 4 are the visible part.
    for (0..4) |y| {
        for (0..5) |x| {
            const expected: u8 = if (y >= 1 and x >= 3) 'S' else ' ';
            try expectChar(target, y, x, expected);
        }
    }

    try testing.expectEqual(line.NOCHANGE, target.line[0].firstchar);
    for (1..4) |y| {
        try testing.expectEqual(@as(line.NCURSES_SIZE_T, 3), target.line[y].firstchar);
        try testing.expectEqual(@as(line.NCURSES_SIZE_T, 4), target.line[y].lastchar);
    }
}

test "delPanel unlinks and frees with zero leaks" {
    var stack = PanelStack{};
    const allocator = testing.allocator;

    const win = try window.create(allocator, 2, 3, 0, 0, 0);
    defer window.destroy(win, allocator);

    const pan = try newPanel(allocator, &stack, win);
    try testing.expectEqual(pan, stack.top.?);
    try testing.expectEqual(pan, stack.bottom.?);

    // testing.allocator fails this test if the node leaks.
    delPanel(allocator, &stack, pan);
    try testing.expectEqual(@as(?*Panel, null), stack.top);
    try testing.expectEqual(@as(?*Panel, null), stack.bottom);
}

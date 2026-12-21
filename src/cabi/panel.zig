//! C ABI shims for the panel library (panel.h): the PANEL stack entry
//! points, delegating to the merged implementation in src/panel.zig.
//!
//! Every export carries the full C prototype from panel.h. PANEL and WINDOW
//! are opaque at this boundary; a PANEL is the merged `Panel` node and a
//! WINDOW is the merged `Window`, so the pointers are cast at the edge.
//!
//! C keeps the panel stack on the SCREEN hook and models stdscr as a
//! pseudo-panel at the bottom of the stack. This shim keeps one process-wide
//! stack (see `stack`) and no pseudo-panel: panel_above(NULL) and
//! panel_below(NULL) return the bottom and top real panels, and
//! ground_panel/ceiling_panel return those for any screen.
//!
//! update_panels cannot compose into stdscr the way the merged
//! `updatePanels` does, because libncursesw does not export the stdscr
//! pointer. Like C's final loop it calls wnoutrefresh on every panel window,
//! bottom to top, and lets the curses library that owns them update newscr.

const std = @import("std");
const zcurses = @import("zcurses");

const panel = zcurses.panel;
const window = zcurses.core.window;

/// C WINDOW and SCREEN are opaque here; only pointers cross the boundary.
const WINDOW = opaque {};
const SCREEN = opaque {};

const TRUE: c_int = 1;
const FALSE: c_int = 0;
const ERR: c_int = -1;
const OK: c_int = 0;

const allocator = std.heap.c_allocator;

/// The one process-wide panel stack, standing in for the C library's
/// per-SCREEN panel hook. Unlike C there is no stdscr pseudo-panel at the
/// bottom, and the stack is not per-screen: multi-screen C programs share it.
var stack: panel.PanelStack = .{};

/// wnoutrefresh from libncursesw: the panel library refreshes the windows it
/// stacks through the curses library that created them.
extern fn wnoutrefresh(win: ?*WINDOW) c_int;

fn windowFrom(handle: ?*WINDOW) ?*window.Window {
    const opaque_handle = handle orelse return null;
    return @ptrCast(@alignCast(opaque_handle));
}

fn windowHandle(win: *window.Window) *WINDOW {
    return @ptrCast(win);
}

/// C new_panel: allocate a panel over `win` and put it on top of the stack.
export fn new_panel(win: ?*WINDOW) callconv(.c) ?*panel.Panel {
    const merged_win = windowFrom(win) orelse return null;
    return panel.newPanel(allocator, &stack, merged_win) catch null;
}

/// C del_panel: unlink and free a panel node.
export fn del_panel(pan: ?*panel.Panel) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    panel.delPanel(allocator, &stack, merged_pan);
    return OK;
}

/// C replace_panel: point a panel at another window without moving it.
export fn replace_panel(pan: ?*panel.Panel, win: ?*WINDOW) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    const merged_win = windowFrom(win) orelse return ERR;
    panel.replacePanel(merged_pan, merged_win);
    return OK;
}

/// C move_panel: reposition the panel's window and touch it.
export fn move_panel(pan: ?*panel.Panel, y: c_int, x: c_int) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    panel.movePanel(merged_pan, y, x) catch return ERR;
    return OK;
}

/// C hide_panel: unlink a shown panel from the stack.
export fn hide_panel(pan: ?*panel.Panel) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    panel.hidePanel(&stack, merged_pan);
    return OK;
}

/// C show_panel: put a panel on top of the stack.
export fn show_panel(pan: ?*panel.Panel) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    panel.showPanel(&stack, merged_pan);
    return OK;
}

/// C top_panel: alias of show_panel.
export fn top_panel(pan: ?*panel.Panel) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    panel.topPanel(&stack, merged_pan);
    return OK;
}

/// C bottom_panel: put a panel at the bottom of the stack.
export fn bottom_panel(pan: ?*panel.Panel) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    panel.bottomPanel(&stack, merged_pan);
    return OK;
}

/// C panel_above: the panel above `pan`; the bottom panel for NULL.
export fn panel_above(pan: ?*const panel.Panel) callconv(.c) ?*panel.Panel {
    return panel.panelAbove(&stack, pan);
}

/// C panel_below: the panel below `pan`; the top panel for NULL.
export fn panel_below(pan: ?*const panel.Panel) callconv(.c) ?*panel.Panel {
    return panel.panelBelow(&stack, pan);
}

/// C panel_window: the window a panel displays.
export fn panel_window(pan: ?*const panel.Panel) callconv(.c) ?*WINDOW {
    const merged_pan = pan orelse return null;
    return windowHandle(merged_pan.win);
}

/// C panel_userptr: the application pointer stored on a panel.
export fn panel_userptr(pan: ?*const panel.Panel) callconv(.c) ?*const anyopaque {
    const merged_pan = pan orelse return null;
    return merged_pan.user;
}

/// C set_panel_userptr: store an application pointer on a panel.
export fn set_panel_userptr(pan: ?*panel.Panel, ptr: ?*const anyopaque) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    merged_pan.user = ptr;
    return OK;
}

/// C panel_hidden: TRUE when the panel is not linked into the stack.
export fn panel_hidden(pan: ?*const panel.Panel) callconv(.c) c_int {
    const merged_pan = pan orelse return ERR;
    return if (merged_pan.hidden) TRUE else FALSE;
}

/// Refresh every shown panel's window, bottom to top (C's update loop).
fn refreshStack() void {
    var it = stack.bottom;
    while (it) |merged_pan| : (it = merged_pan.above) {
        if (merged_pan.hidden) continue;
        _ = wnoutrefresh(windowHandle(merged_pan.win));
    }
}

/// C update_panels: refresh the stacked windows into newscr.
export fn update_panels() callconv(.c) void {
    refreshStack();
}

/// C update_panels_sp: the stack is process-wide here, so the screen is
/// accepted for the prototype and unused.
export fn update_panels_sp(sp: ?*SCREEN) callconv(.c) void {
    _ = sp;
    refreshStack();
}

/// C ground_panel: the bottom panel of the stack for a screen.
export fn ground_panel(sp: ?*SCREEN) callconv(.c) ?*panel.Panel {
    _ = sp;
    return stack.bottom;
}

/// C ceiling_panel: the top panel of the stack for a screen.
export fn ceiling_panel(sp: ?*SCREEN) callconv(.c) ?*panel.Panel {
    _ = sp;
    return stack.top;
}

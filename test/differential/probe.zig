const std = @import("std");
const c = @import("curses_bindings.zig");

const items = [_][]const u8{ "alpha", "beta", "gamma", "delta" };
const nitems: c_int = @intCast(items.len);

fn addAt(win: ?*c.WINDOW, y: c_int, x: c_int, text: []const u8) void {
    _ = c.wmove(win, y, x);
    _ = c.waddnstr(win, text.ptr, @intCast(text.len));
}

pub fn main() void {
    const stdscr = c.initscr();
    if (c.has_colors()) {
        _ = c.start_color();
        _ = c.init_pair(1, c.COLOR_WHITE, c.COLOR_BLUE);
        _ = c.init_pair(2, c.COLOR_YELLOW, c.COLOR_BLACK);
    }
    _ = c.noecho();
    _ = c.raw();
    _ = c.keypad(stdscr, true);
    _ = c.curs_set(0);

    var sel: c_int = 0;
    var ch: c_int = 0;
    while (ch != 'q' and ch != 'Q' and ch != 3 and ch != 4) {
        _ = c.werase(stdscr);
        if (c.has_colors()) _ = c.wattr_on(stdscr, c.COLOR_PAIR(1), null);
        addAt(stdscr, 0, 0, "PROBE-HEADER");
        if (c.has_colors()) _ = c.wattr_off(stdscr, c.COLOR_PAIR(1), null);
        if (c.has_colors()) _ = c.wattr_on(stdscr, c.COLOR_PAIR(2), null);
        var selbuf: [64]u8 = undefined;
        const seltext = std.fmt.bufPrint(&selbuf, "SEL:{s}", .{items[@intCast(sel)]}) catch unreachable;
        addAt(stdscr, 1, 0, seltext);
        if (c.has_colors()) _ = c.wattr_off(stdscr, c.COLOR_PAIR(2), null);
        _ = c.refresh();

        const win = c.newwin(nitems + 2, 24, 3, 0);
        _ = c.box(win, 0, 0);
        for (items, 0..) |item, idx| {
            const i: c_int = @intCast(idx);
            if (i == sel) _ = c.wattr_on(win, c.A_REVERSE, null);
            addAt(win, 1 + i, 2, item);
            if (i == sel) _ = c.wattr_off(win, c.A_REVERSE, null);
        }
        _ = c.wrefresh(win);
        _ = c.delwin(win);

        ch = c.wgetch(stdscr);
        switch (ch) {
            c.KEY_UP, 'k' => {
                if (sel > 0) sel -= 1;
            },
            c.KEY_DOWN, 'j' => {
                if (sel < nitems - 1) sel += 1;
            },
            else => {},
        }
    }
    _ = c.endwin();
    c.writeOut("PROBE-EXIT\n");
}

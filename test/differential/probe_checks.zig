const std = @import("std");
const c = @import("curses_bindings.zig");

fn kv(key: []const u8, v: i64) void {
    var buf: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s}={d}\n", .{ key, v }) catch unreachable;
    c.writeOut(line);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], "slkpre")) {
        const r = c.slk_init(1);
        const w = c.initscr();
        const y = c.getbegy(w);
        _ = c.endwin();
        kv("slk_init_ret", r);
        kv("lines", c.LINES);
        kv("stdscr_y", y);
        return;
    }
    const stdscr = c.initscr();
    _ = c.start_color();
    const rows = c.getmaxy(stdscr);
    const cols = c.getmaxx(stdscr);
    // size=RxC is not of the form key=<int>, so emit it directly.
    {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "size={d}x{d}\n", .{ rows, cols }) catch unreachable;
        c.writeOut(line);
    }
    kv("colors", c.COLORS);
    kv("pairs", c.COLOR_PAIRS);

    const src = c.newwin(3, 10, 2, 2);
    _ = c.wattrset(src, @intCast(c.A_BOLD | c.COLOR_PAIR(1)));
    const dup = c.dupwin(src);
    var at: c.attr_t = 0;
    var pr: c.pairs_t = 0;
    _ = c.wattr_get(dup, &at, &pr, null);
    kv("dupwin_bold", @intFromBool(at & c.A_BOLD != 0));
    const sub = c.derwin(src, 2, 5, 0, 0);
    _ = c.wattr_get(sub, &at, &pr, null);
    kv("subwin_bold", @intFromBool(at & c.A_BOLD != 0));
    _ = c.wattr_on(src, c.COLOR_PAIR(2), null);
    _ = c.wattr_get(src, &at, &pr, null);
    kv("attron_pair", pr);

    _ = c.assume_default_colors(-1, -1);
    var f: c_short = 99;
    var b: c_short = 99;
    _ = c.pair_content(0, &f, &b);
    kv("pair0_fg", f);
    kv("pair0_bg", b);

    _ = c.init_pair(1, c.COLOR_YELLOW, c.COLOR_MAGENTA);
    _ = c.reset_color_pairs();
    _ = c.pair_content(1, &f, &b);
    kv("reset_pair1_fg", f);

    _ = c.wbkgd(src, '.' | c.A_REVERSE);
    _ = c.werase(src);
    const cell = c.winch(src);
    kv("erase_char", @intCast(cell & c.A_CHARTEXT));
    kv("erase_rev", @intFromBool(cell & c.A_REVERSE != 0));

    _ = c.wmove(stdscr, rows - 1, cols - 1);
    _ = c.waddch(stdscr, 'X');
    _ = c.refresh();
    _ = c.endwin();
    kv("done", 1);
}

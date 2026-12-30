//! PR-004 live fixture: tiny ncurses line editor for scenario S1.
//! Linked against the system libncursesw by the harness test.
//! Script S1: type "abc", Left, "X", "q" -> screen shows "abXc", exit 0.

const std = @import("std");

const Window = opaque {};
const ERR: c_int = -1;
const KEY_LEFT: c_int = 0o404;
const KEY_RIGHT: c_int = 0o405;
const KEY_BACKSPACE: c_int = 0o407;
const LC_ALL: c_int = 0;

extern "c" var stdscr: ?*Window;
extern "c" fn setlocale(category: c_int, locale: [*:0]const u8) ?[*:0]u8;
extern "c" fn initscr() ?*Window;
extern "c" fn cbreak() c_int;
extern "c" fn noecho() c_int;
extern "c" fn keypad(win: ?*Window, bf: bool) c_int;
extern "c" fn curs_set(vis: c_int) c_int;
extern "c" fn erase() c_int;
extern "c" fn mvaddstr(y: c_int, x: c_int, str: [*:0]const u8) c_int;
extern "c" fn mvaddnstr(y: c_int, x: c_int, str: [*:0]const u8, n: c_int) c_int;
extern "c" fn move(y: c_int, x: c_int) c_int;
extern "c" fn refresh() c_int;
extern "c" fn getch() c_int;
extern "c" fn endwin() c_int;
extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;

fn writeAll(bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = write(1, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

pub fn main() void {
    var buf: [64]u8 = undefined;
    @memset(&buf, 0);
    var len: usize = 0;
    var pos: usize = 0;

    _ = setlocale(LC_ALL, "");
    _ = initscr();
    _ = cbreak();
    _ = noecho();
    _ = keypad(stdscr, true);
    _ = curs_set(1);

    while (true) {
        _ = erase();
        _ = mvaddstr(0, 2, "zcurses PR-004 demo: type abc, Left, X, q");
        const buf_z: [*:0]const u8 = @ptrCast(&buf);
        _ = mvaddnstr(2, 4, buf_z, @intCast(len));
        _ = move(2, @intCast(4 + pos));
        _ = refresh();

        const ch = getch();
        if (ch == 'q' or ch == ERR) break;
        if (ch == KEY_LEFT) {
            if (pos > 0) pos -= 1;
        } else if (ch == KEY_RIGHT) {
            if (pos < len) pos += 1;
        } else if (ch == KEY_BACKSPACE or ch == 127 or ch == 8) {
            if (pos > 0) {
                std.mem.copyBackwards(u8, buf[pos - 1 .. len], buf[pos .. len + 1]);
                len -= 1;
                pos -= 1;
            }
        } else if (ch >= 32 and ch < 127 and len < buf.len - 1) {
            if (pos < len) {
                std.mem.copyBackwards(u8, buf[pos + 1 .. len + 1], buf[pos..len]);
            }
            buf[pos] = @intCast(ch);
            pos += 1;
            len += 1;
            buf[len] = 0;
        }
    }

    _ = endwin();
    writeAll("DEMO-FINAL:");
    writeAll(buf[0..len]);
    writeAll("\n");
}

/*
 * PR-004 live fixture: tiny ncurses line editor for scenario S1.
 * Linked against the system libncursesw by the harness test.
 * Script S1: type "abc", Left, "X", "q" -> screen shows "abXc", exit 0.
 */
#include <curses.h>
#include <locale.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    char buf[64];
    int len = 0;
    int pos = 0;

    setlocale(LC_ALL, "");
    buf[0] = '\0';
    initscr();
    cbreak();
    noecho();
    keypad(stdscr, TRUE);
    curs_set(1);

    for (;;) {
        erase();
        mvaddstr(0, 2, "zcurses PR-004 demo: type abc, Left, X, q");
        mvaddstr(2, 4, buf);
        move(2, 4 + pos);
        refresh();

        int ch = getch();
        if (ch == 'q' || ch == ERR)
            break;
        if (ch == KEY_LEFT) {
            if (pos > 0)
                pos--;
        } else if (ch == KEY_RIGHT) {
            if (pos < len)
                pos++;
        } else if (ch == KEY_BACKSPACE || ch == 127 || ch == 8) {
            if (pos > 0) {
                memmove(&buf[pos - 1], &buf[pos], (size_t)(len - pos) + 1);
                len--;
                pos--;
            }
        } else if (ch >= 32 && ch < 127 && len < (int)sizeof(buf) - 1) {
            if (pos < len)
                memmove(&buf[pos + 1], &buf[pos], (size_t)(len - pos) + 1);
            buf[pos++] = (char)ch;
            len++;
            buf[len] = '\0';
        }
    }

    endwin();
    printf("DEMO-FINAL:%s\n", buf);
    fflush(stdout);
    return 0;
}

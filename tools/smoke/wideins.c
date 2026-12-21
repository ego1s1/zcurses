/*
 * Wide insert smoke test for the zcurses C ABI shim.
 *
 * Unlike smoke.c, this program expects the wide insert exports to be real:
 * addstr writes a row, ins_wch inserts a CJK cell at the cursor so the rest
 * of the row shifts right, and refresh paints the shifted UTF-8 bytes. The
 * pty runner asserts the shifted text and MARKER reach the terminal and that
 * the program exits 0.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include wideins.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o wideins
 *   TERM=xterm-256color ./wideins   (under a pty, not a pipe)
 */
#define _XOPEN_SOURCE_EXTENDED 1
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <locale.h>
#include <stdio.h>

int main(void)
{
    setlocale(LC_ALL, "");

    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    if (addstr("ABCD") == ERR) {
        printf("FAIL: addstr returned ERR\n");
        return 1;
    }
    if (move(0, 2) == ERR) {
        printf("FAIL: move returned ERR\n");
        return 1;
    }

    /* Insert a two-column CJK cell between B and C. */
    cchar_t wch;
    if (setcchar(&wch, L"\u6f22", A_NORMAL, 0, NULL) == ERR) {
        printf("FAIL: setcchar returned ERR\n");
        return 1;
    }
    if (ins_wch(&wch) == ERR) {
        printf("FAIL: ins_wch returned ERR\n");
        return 1;
    }
    if (refresh() == ERR) {
        printf("FAIL: refresh returned ERR\n");
        return 1;
    }

    printf("\r\nMARKER wide insert\r\n");
    fflush(stdout);
    endwin();
    return 0;
}

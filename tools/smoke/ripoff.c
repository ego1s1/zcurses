/*
 * ripoffline smoke test for the zcurses C ABI shim.
 *
 * Registers one top and one bottom line callback before initscr. Each
 * callback writes its text into the one-line window it is given and keeps
 * the pointer; the program then refreshes both ripped windows and stdscr.
 * The runner checks that both RIPLINE strings and MARKER reach the terminal
 * and that the program exits 0.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include ripoff.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o ripoff
 *   TERM=xterm-256color ./ripoff   (under a pty, not a pipe)
 */
#include <curses.h>
#include <stdio.h>

static WINDOW *top_line;
static WINDOW *bottom_line;

static int init_top(WINDOW *win, int miny)
{
    (void)miny;
    top_line = win;
    mvwaddstr(win, 0, 0, "RIPLINE-TOP");
    return OK;
}

static int init_bottom(WINDOW *win, int miny)
{
    (void)miny;
    bottom_line = win;
    mvwaddstr(win, 0, 0, "RIPLINE-BOTTOM");
    return OK;
}

int main(void)
{
    if (ripoffline(1, init_top) != OK) {
        printf("FAIL: ripoffline top did not return OK\n");
        return 1;
    }
    if (ripoffline(-1, init_bottom) != OK) {
        printf("FAIL: ripoffline bottom did not return OK\n");
        return 1;
    }

    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }
    if (top_line == NULL || bottom_line == NULL) {
        printf("FAIL: ripoffline callbacks were not called\n");
        endwin();
        return 1;
    }

    wrefresh(top_line);
    wrefresh(bottom_line);
    if (wrefresh(win) == ERR) {
        printf("FAIL: wrefresh(stdscr) returned ERR\n");
        endwin();
        return 1;
    }

    printf("MARKER\n");
    fflush(stdout);
    endwin();
    return 0;
}

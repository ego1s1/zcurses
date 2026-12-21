/*
 * Window smoke test for the zcurses C ABI shim.
 *
 * Unlike smoke.c, this program expects the WINDOW exports to be real:
 * initscr must return stdscr, newwin must allocate a window, mvwaddstr must
 * write into it, wrefresh must paint it, and delwin must free it. Run it
 * under a pty: the runner checks that the window text reaches the terminal
 * and that MARKER is printed before endwin.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include windows.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o windows
 *   TERM=xterm-256color ./windows   (under a pty, not a pipe)
 */
#include <curses.h>
#include <stdio.h>

int main(void)
{
    WINDOW *std = initscr();
    if (std == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    WINDOW *win = newwin(5, 24, 2, 3);
    if (win == NULL) {
        printf("FAIL: newwin returned NULL\n");
        return 1;
    }

    if (mvwaddstr(win, 1, 1, "hello window") == ERR) {
        printf("FAIL: mvwaddstr returned ERR\n");
        return 1;
    }
    if (wrefresh(win) == ERR) {
        printf("FAIL: wrefresh returned ERR\n");
        return 1;
    }
    if (delwin(win) == ERR) {
        printf("FAIL: delwin returned ERR\n");
        return 1;
    }

    printf("MARKER: window written, refreshed and deleted\n");
    fflush(stdout);
    endwin();
    return 0;
}

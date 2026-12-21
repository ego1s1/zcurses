/*
 * Terminfo query smoke test for the zcurses C ABI shim.
 *
 * Exercises the terminfo query, parameter expansion, capability output and
 * cursor-motion exports against a real terminal entry, then the printw path.
 * Run it under a pty with TERM=xterm-256color: the runner checks the markers
 * and that DONE is printed after endwin.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include terminfoqc.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o terminfoqc
 *   TERM=xterm-256color ./terminfoqc   (under a pty, not a pipe)
 */
#include <curses.h>
#include <stdio.h>
#include <string.h>

int main(void)
{
    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    printw("MARKER printw %d %s", 42, "ok");
    if (wrefresh(win) != OK) {
        printf("FAIL: wrefresh did not return OK\n");
        return 1;
    }

    char *cup = tigetstr("cup");
    if (cup == NULL || cup == (char *)(-1)) {
        printf("FAIL: tigetstr(cup) is not a string capability\n");
        return 1;
    }
    char *addressed = tparm(cup, 3, 4);
    if (addressed == NULL) {
        printf("FAIL: tparm(cup, 3, 4) returned NULL\n");
        return 1;
    }
    if (putp(addressed) != OK) {
        printf("FAIL: putp did not return OK\n");
        return 1;
    }

    if (mvcur(0, 0, 5, 10) != OK) {
        printf("FAIL: mvcur did not return OK\n");
        return 1;
    }

    char *name = termname();
    printf("MARKER termname %s\n", name ? name : "(null)");
    fflush(stdout);

    if (endwin() != OK) {
        printf("FAIL: endwin did not return OK\n");
        return 1;
    }
    printf("DONE\n");
    return 0;
}

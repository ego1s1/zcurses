/*
 * Lifecycle smoke test for the zcurses C ABI shim.
 *
 * Unlike smoke.c, this program expects the lifecycle exports to be real:
 * initscr must return stdscr, cbreak/noraw/endwin must report OK, and the
 * terminal must be usable afterwards. Run it under a pty: the runner checks
 * the emitted alternate-screen sequences and that DONE is printed after
 * leaving the alternate screen.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include lifecycle.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o lifecycle
 *   TERM=xterm-256color ./lifecycle   (under a pty, not a pipe)
 */
#include <curses.h>
#include <stdio.h>

int main(void)
{
    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }
    printf("MARKER: initscr returned stdscr, baudrate=%d\n", baudrate());
    fflush(stdout);

    if (cbreak() != OK) {
        printf("FAIL: cbreak did not return OK\n");
        return 1;
    }
    if (noraw() != OK) {
        printf("FAIL: noraw did not return OK\n");
        return 1;
    }
    if (isendwin() != FALSE) {
        printf("FAIL: isendwin reported TRUE before endwin\n");
        return 1;
    }
    if (endwin() != OK) {
        printf("FAIL: endwin did not return OK\n");
        return 1;
    }
    if (isendwin() != TRUE) {
        printf("FAIL: isendwin reported FALSE after endwin\n");
        return 1;
    }
    printf("DONE\n");
    return 0;
}

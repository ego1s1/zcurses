/*
 * Soft label key smoke test for the zcurses C ABI shim.
 *
 * Unlike smoke.c, this program expects the SLK exports to be real: initscr
 * must install a screen, slk_init/slk_set/slk_refresh must report OK, and the
 * label text must reach the terminal. Run it under a pty with an 80-column
 * terminal; the runner checks that both labels and MARKER appear in the
 * output and that the program exits 0.
 *
 * slk_init is called after initscr on purpose: the merged lifecycle has no
 * ripoffline, so the shim accepts it at any time and paints into the bottom
 * lines of newscr instead of a ripped-off window.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include slk.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o slk
 *   TERM=xterm-256color ./slk   (under a pty, not a pipe)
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
    if (slk_init(1) != OK) {
        printf("FAIL: slk_init did not return OK\n");
        endwin();
        return 1;
    }
    if (slk_set(1, "One", 0) != OK || slk_set(2, "Two", 1) != OK) {
        printf("FAIL: slk_set did not return OK\n");
        endwin();
        return 1;
    }
    if (slk_refresh() != OK) {
        printf("FAIL: slk_refresh did not return OK\n");
        endwin();
        return 1;
    }
    printf("MARKER\n");
    fflush(stdout);
    endwin();
    return 0;
}

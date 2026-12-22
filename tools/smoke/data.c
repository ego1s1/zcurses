/*
 * Public data symbol smoke test for the zcurses C ABI shim.
 *
 * Expects the curses.h data symbols to be real: initscr must publish stdscr,
 * LINES, COLS and TABSIZE. The program prints their values, resizes stdscr
 * with wresize (which must leave the screen size, and so LINES and COLS,
 * alone), prints LINES again and leaves with endwin.
 *
 * Run it under a 24x80 pty: the runner asserts the MARKER values and DONE,
 * and that the exit status is 0.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include data.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o data
 *   TERM=xterm-256color ./data   (under a pty, not a pipe)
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
    printf("MARKER: lines=%d cols=%d stdscr=%s tabsize=%d\n",
           LINES, COLS, stdscr != NULL ? "non-null" : "null", TABSIZE);
    fflush(stdout);

    if (LINES != 24 || COLS != 80) {
        printf("FAIL: expected the pty size 24x80\n");
        return 1;
    }
    if (stdscr == NULL || stdscr != win) {
        printf("FAIL: stdscr does not match initscr's return\n");
        return 1;
    }
    if (TABSIZE != 8) {
        printf("FAIL: expected TABSIZE 8, got %d\n", TABSIZE);
        return 1;
    }

    if (wresize(stdscr, 10, 20) != OK) {
        printf("FAIL: wresize(stdscr, 10, 20) did not return OK\n");
        return 1;
    }
    printf("MARKER: after wresize lines=%d cols=%d\n", LINES, COLS);
    fflush(stdout);
    if (LINES != 24 || COLS != 80) {
        printf("FAIL: wresize changed LINES/COLS\n");
        return 1;
    }

    if (endwin() != OK) {
        printf("FAIL: endwin did not return OK\n");
        return 1;
    }
    printf("DONE\n");
    return 0;
}

/*
 * Extended color smoke test for the zcurses C ABI shim.
 *
 * Unlike smoke.c, this program expects the extended color exports to be
 * real: initscr must install a screen, start_color must succeed,
 * assume_default_colors(-1, -1) must accept the terminal defaults, and
 * init_extended_pair/extended_pair_content must round trip them. The
 * wgetdelay accessor is printed too. The pty runner asserts the PAIR, DELAY
 * and DONE lines with exit status 0.
 *
 * NCURSES_NOMACROS turns off the header macros (wgetdelay, is_keypad, ...) so
 * the function symbols are called directly; the shim exports functions, not
 * the stdscr data symbol.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include extcolor.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o extcolor
 *   TERM=xterm-256color ./extcolor   (under a pty, not a pipe)
 */
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <stdio.h>

static int failures;

int main(void)
{
    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }
    if (start_color() != OK) {
        printf("FAIL: start_color did not return OK\n");
        endwin();
        return 1;
    }
    if (assume_default_colors(-1, -1) != OK) {
        printf("FAIL: assume_default_colors(-1, -1) did not return OK\n");
        endwin();
        return 1;
    }
    if (init_extended_pair(5, -1, -1) != OK) {
        printf("FAIL: init_extended_pair(5, -1, -1) did not return OK\n");
        endwin();
        return 1;
    }

    int fg = 0;
    int bg = 0;
    if (extended_pair_content(5, &fg, &bg) != OK) {
        printf("FAIL: extended_pair_content(5) did not return OK\n");
        endwin();
        return 1;
    }
    printf("PAIR 5 FG %d BG %d\n", fg, bg);
    if (fg != -1 || bg != -1) {
        printf("FAIL: pair 5 did not keep the default colors\n");
        ++failures;
    }

    printf("DELAY %d\n", wgetdelay(win));
    printf("MARKER: extended color round trip\n");
    fflush(stdout);

    endwin();
    printf("DONE\n");
    fflush(stdout);
    return failures == 0 ? 0 : 1;
}

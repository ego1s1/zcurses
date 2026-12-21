/*
 * Input smoke test for the zcurses C ABI shim.
 *
 * Unlike smoke.c, this program expects the input exports to be real:
 * initscr must return stdscr, keypad must enable the key try, getch must
 * decode a terminal sequence sent by the pty runner and endwin must leave
 * the terminal usable. The runner sends ESC [ A after the program starts
 * waiting and asserts KEYUP and DONE appear with exit status 0.
 *
 * The shim exports functions, not the stdscr data symbol, so the header
 * macros (getch -> wgetch(stdscr), ...) are turned off.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include input.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o input
 *   TERM=xterm-256color ./input   (under a pty, not a pipe)
 */
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <stdio.h>

int main(void)
{
    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }
    if (keypad(win, TRUE) != OK) {
        printf("FAIL: keypad did not return OK\n");
        return 1;
    }

    int code = getch();
    if (code == KEY_UP) {
        printf("KEYUP\n");
    } else {
        printf("code=%d\n", code);
    }
    fflush(stdout);

    endwin();
    printf("DONE\n");
    fflush(stdout);
    return 0;
}

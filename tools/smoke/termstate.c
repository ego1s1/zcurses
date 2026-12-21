/*
 * Terminal state smoke test for the zcurses C ABI shim.
 *
 * Exercises the termstate exports against a live terminal: savetty/resetty
 * round trip a raw termios change, setscrreg/wgetscrreg report the scroll
 * region, and curs_set/use_legacy_coding/typeahead report their values. Run
 * it under a pty; the runner asserts the MARKER line and a zero exit status.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include termstate.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o termstate
 *   TERM=xterm-256color ./termstate   (under a pty, not a pipe)
 */
#include <curses.h>
#include <stdio.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

/* The header's macro forms reach into the WINDOW struct, whose C layout is
 * not this shim's; call the exported functions instead. */
#undef setscrreg
#undef wgetscrreg

int main(void)
{
    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    /* Remember the modes initscr left behind, then change one of them
     * behind curses' back and let resetty put the saved modes back. */
    struct termios before;
    if (tcgetattr(STDIN_FILENO, &before) != 0) {
        printf("FAIL: tcgetattr failed\n");
        return 1;
    }
    if (savetty() != OK) {
        printf("FAIL: savetty did not return OK\n");
        return 1;
    }

    struct termios changed = before;
    changed.c_lflag ^= (tcflag_t) ECHO;
    if (tcsetattr(STDIN_FILENO, TCSANOW, &changed) != 0) {
        printf("FAIL: tcsetattr failed\n");
        return 1;
    }
    if (((changed.c_lflag ^ before.c_lflag) & ECHO) == 0) {
        printf("FAIL: ECHO did not change\n");
        return 1;
    }
    if (resetty() != OK) {
        printf("FAIL: resetty did not return OK\n");
        return 1;
    }

    struct termios restored;
    if (tcgetattr(STDIN_FILENO, &restored) != 0) {
        printf("FAIL: tcgetattr after resetty failed\n");
        return 1;
    }
    if ((restored.c_lflag & ECHO) != (before.c_lflag & ECHO)) {
        printf("FAIL: resetty did not restore ECHO\n");
        return 1;
    }

    int top = -1;
    int bottom = -1;
    if (setscrreg(2, 10) != OK) {
        printf("FAIL: setscrreg did not return OK\n");
        return 1;
    }
    if (wgetscrreg(win, &top, &bottom) != OK || top != 2 || bottom != 10) {
        printf("FAIL: wgetscrreg did not report the region\n");
        return 1;
    }

    /* First call reports the unknown-visibility default 1, then each call
     * reports the previous visibility. */
    int curs_first = curs_set(0);
    int curs_second = curs_set(0);
    int curs_third = curs_set(1);
    int legacy = use_legacy_coding(1);
    int typeahead_rc = typeahead(STDIN_FILENO);

    printf("MARKER top=%d bottom=%d curs=%d,%d,%d legacy=%d ta=%d\n",
           top, bottom, curs_first, curs_second, curs_third, legacy,
           typeahead_rc);
    fflush(stdout);

    if (endwin() != OK) {
        printf("FAIL: endwin did not return OK\n");
        return 1;
    }
    printf("DONE\n");
    return 0;
}

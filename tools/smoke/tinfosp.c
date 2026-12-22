/*
 * Screened terminfo query smoke test for the zcurses C ABI shim.
 *
 * initscr installs a screen; set_term(NULL) reports the current SCREEN handle
 * (and the second set_term restores it). tigetnum_sp and tigetstr_sp must
 * answer from that explicit screen. Run it under a pty with
 * TERM=xterm-256color: the runner checks the MARKER lines and DONE.
 *
 * The installed 6.4 curses.h/term.h keep NCURSES_SP_FUNCS off, so the _sp
 * prototypes are declared here from the system ncurses headers.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include tinfosp.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o tinfosp
 *   TERM=xterm-256color ./tinfosp   (under a pty, not a pipe)
 */
#include <curses.h>
#include <term.h>
#include <stdio.h>

/* NCURSES_SP_NAME(tigetnum)/NCURSES_SP_NAME(tigetstr) from system term.h. */
extern int tigetnum_sp(SCREEN *, const char *);
extern char *tigetstr_sp(SCREEN *, const char *);

int main(void)
{
    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    SCREEN *sp = set_term(NULL);
    if (sp == NULL) {
        printf("FAIL: set_term did not report the current screen\n");
        return 1;
    }
    set_term(sp);

    int cols = tigetnum_sp(sp, "cols");
    printf("MARKER tigetnum-cols %d\n", cols);
    if (cols <= 0) {
        printf("FAIL: tigetnum_sp(cols) did not report a positive width\n");
        return 1;
    }

    char *clear = tigetstr_sp(sp, "clear");
    printf("MARKER tigetstr-clear %s\n",
           (clear == NULL) ? "null" :
           (clear == (char *)(-1)) ? "cancelled" : "string");
    if (clear == NULL || clear == (char *)(-1)) {
        printf("FAIL: tigetstr_sp(clear) is not a string capability\n");
        return 1;
    }

    if (endwin() != OK) {
        printf("FAIL: endwin did not return OK\n");
        return 1;
    }
    printf("DONE\n");
    return 0;
}

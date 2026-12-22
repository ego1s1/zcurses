/*
 * Terminfo/termcap query smoke test for the zcurses C ABI shim.
 *
 * Exercises setupterm, termname, tgetnum, tgetstr and tputs on a real
 * terminal entry. Run it under a pty with TERM=xterm-256color: the runner
 * checks the MARKER lines and that DONE is printed after endwin.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include tinfoquery.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o tinfoquery
 *   TERM=xterm-256color ./tinfoquery   (under a pty, not a pipe)
 */
#include <curses.h>
#include <term.h>
#include <stdio.h>

/* The installed term.h keeps the termcap emulation out of this build. */
extern int tgetnum(const char *);
extern char *tgetstr(const char *, char **);
extern int tputs(const char *, int, int (*)(int));

int main(void)
{
    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    int errret = -99;
    if (setupterm("xterm-256color", 1, &errret) != OK) {
        printf("FAIL: setupterm returned ERR (errret=%d)\n", errret);
        return 1;
    }
    printf("MARKER setupterm errret=%d\n", errret);

    char *name = termname();
    printf("MARKER termname %s\n", name ? name : "(null)");

    int cols = tgetnum("co");
    printf("MARKER tgetnum-co %d\n", cols);

    char area[1024];
    char *ap = area;
    char *cup = tgetstr("cm", &ap);
    printf("MARKER tgetstr-cup %s\n", cup ? "string" : "null");

    char *clear = tigetstr("clear");
    if (clear == NULL || clear == (char *)(-1)) {
        printf("FAIL: tigetstr(clear) is not a string capability\n");
        return 1;
    }
    if (tputs(clear, 1, putchar) != OK) {
        printf("FAIL: tputs did not return OK\n");
        return 1;
    }
    fflush(stdout);

    if (endwin() != OK) {
        printf("FAIL: endwin did not return OK\n");
        return 1;
    }
    printf("DONE\n");
    return 0;
}

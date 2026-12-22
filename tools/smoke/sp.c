/*
 * Screened-function smoke test for the zcurses C ABI shim.
 *
 * Two SCREENs share the pty input. The first writes to stdout (the pty) and
 * the second to a capture file named on the command line. With the first
 * screen current, the _sp entry points must act on the second one:
 * mvcur_sp emits cursor motion to its output, newwin_sp creates a window
 * there, and doupdate_sp flushes a marker written into that window. The pty
 * runner asserts MAIN-MARKER and DONE on the pty, and SP-MARKER only in the
 * capture file.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include sp.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o sp
 *   TERM=xterm-256color ./sp /path/to/capture   (under a pty, not a pipe)
 */
#include <curses.h>
#include <stdio.h>

int main(int argc, char **argv)
{
    if (argc < 2) {
        printf("FAIL: missing capture path\n");
        return 1;
    }
    FILE *capture = fopen(argv[1], "w");
    if (capture == NULL) {
        printf("FAIL: cannot open capture file\n");
        return 1;
    }

    SCREEN *first = newterm(NULL, stdout, stdin);
    if (first == NULL) {
        printf("FAIL: first newterm returned NULL\n");
        return 1;
    }
    SCREEN *second = newterm(NULL, capture, stdin);
    if (second == NULL) {
        printf("FAIL: second newterm returned NULL\n");
        return 1;
    }

    /* The first screen is current; every _sp call below names the second. */
    if (mvcur_sp(second, 0, 0, 3, 4) != OK) {
        printf("FAIL: mvcur_sp\n");
        return 1;
    }

    WINDOW *marker = newwin_sp(second, 2, 10, 0, 0);
    if (marker == NULL) {
        printf("FAIL: newwin_sp\n");
        return 1;
    }
    if (waddstr(marker, "SP-MARKER") == ERR) {
        printf("FAIL: waddstr\n");
        return 1;
    }

    /* Queue the marker on the second screen, then flush it from _sp. */
    if (set_term(second) != first) {
        printf("FAIL: set_term did not return the first screen\n");
        return 1;
    }
    if (wnoutrefresh(marker) == ERR) {
        printf("FAIL: wnoutrefresh\n");
        return 1;
    }
    set_term(first);

    if (doupdate_sp(second) == ERR) {
        printf("FAIL: doupdate_sp\n");
        return 1;
    }

    printf("MAIN-MARKER\n");
    fflush(stdout);

    if (endwin_sp(second) == ERR) {
        printf("FAIL: endwin_sp(second)\n");
        return 1;
    }
    if (endwin_sp(first) == ERR) {
        printf("FAIL: endwin_sp(first)\n");
        return 1;
    }
    delscreen(second);
    delscreen(first);
    fclose(capture);

    printf("DONE\n");
    return 0;
}

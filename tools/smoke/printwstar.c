/*
 * Star width and precision smoke test for the printw family.
 *
 * Formats with %*s, %-*.*s, %0*d, a negative star width and a star
 * precision, reads every cell back with mvinch, prints the read-back rows
 * and MARKER. The runner starts it under a pty and checks the padded rows
 * and MARKER in the captured output.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include printwstar.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o printwstar
 *   TERM=xterm-256color ./printwstar   (under a pty, not a pipe)
 */
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <stdio.h>
#include <string.h>

#define ROWS 5

static int failed(const char *what)
{
    printf("FAIL: %s\n", what);
    fflush(stdout);
    return 1;
}

int main(void)
{
    static const char *const expected[ROWS] = {
        "[    ab]",   /* %*s, width 6 */
        "[hel     ]", /* %-*.*s, width 8, precision 3 */
        "[00042]",    /* %0*d, width 5 */
        "[7    ]",    /* %*d, negative width left-justifies */
        "[xy]",       /* %.*s, precision 2 */
    };
    char actual[ROWS][32];
    int failures = 0;
    int row;
    size_t col;

    WINDOW *std = initscr();
    if (std == NULL)
        return failed("initscr returned NULL");

    mvprintw(0, 0, "[%*s]", 6, "ab");
    mvprintw(1, 0, "[%-*.*s]", 8, 3, "hello");
    mvprintw(2, 0, "[%0*d]", 5, 42);
    mvprintw(3, 0, "[%*d]", -5, 7);
    mvprintw(4, 0, "[%.*s]", 2, "xyz");
    if (refresh() == ERR)
        return failed("refresh returned ERR");

    /* Read the rendered cells back, so the check covers what curses drew. */
    for (row = 0; row < ROWS; ++row) {
        size_t len = strlen(expected[row]);
        for (col = 0; col < len; ++col) {
            actual[row][col] = (char) ((mvinch)(row, (int) col) & A_CHARTEXT);
        }
        actual[row][len] = '\0';
        if (strcmp(actual[row], expected[row]) != 0)
            ++failures;
    }

    endwin();

    for (row = 0; row < ROWS; ++row) {
        printf("ROW %d: |%s| %s\n", row, actual[row],
               strcmp(actual[row], expected[row]) == 0 ? "OK" : "MISMATCH");
    }
    if (failures != 0) {
        fflush(stdout);
        return 1;
    }
    printf("MARKER: printwstar smoke ok\n");
    fflush(stdout);
    return 0;
}

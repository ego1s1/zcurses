/*
 * Link-and-run smoke test for the zcurses C ABI shim.
 *
 * Every call below must reach a stub and report failure: ERR for integer
 * returns, NULL for pointer returns, FALSE for predicates. The program exits
 * 0 only when every check saw the stub's failure value.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include smoke.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o smoke
 *   TERM=xterm-256color ./smoke
 */
#include <curses.h>
#include <stdio.h>

static int checks;
static int failures;

#define EXPECT_ERR(expr)                                                   \
    do {                                                                   \
        ++checks;                                                          \
        if ((expr) != ERR) {                                               \
            ++failures;                                                    \
            printf("FAIL: %s did not return ERR\n", #expr);                \
        }                                                                  \
    } while (0)

#define EXPECT_NULL(expr)                                                  \
    do {                                                                   \
        ++checks;                                                          \
        if ((expr) != NULL) {                                              \
            ++failures;                                                    \
            printf("FAIL: %s did not return NULL\n", #expr);               \
        }                                                                  \
    } while (0)

#define EXPECT_FALSE(expr)                                                 \
    do {                                                                   \
        ++checks;                                                          \
        if ((expr) != FALSE) {                                             \
            ++failures;                                                    \
            printf("FAIL: %s did not return FALSE\n", #expr);              \
        }                                                                  \
    } while (0)

int main(void)
{
    WINDOW *win = initscr();
    ++checks;
    if (win != NULL) {
        ++failures;
        printf("FAIL: initscr did not return NULL\n");
    }

    EXPECT_NULL(newwin(10, 40, 0, 0));
    EXPECT_NULL(newterm("xterm", stdout, stdin));
    EXPECT_NULL(derwin(win, 5, 5, 0, 0));

    EXPECT_ERR(wmove(win, 0, 0));
    EXPECT_ERR(waddch(win, 'x'));
    EXPECT_ERR(waddstr(win, "hi"));
    EXPECT_ERR(wrefresh(win));
    EXPECT_ERR(wnoutrefresh(win));
    EXPECT_ERR(doupdate());
    EXPECT_ERR(keypad(win, TRUE));
    EXPECT_ERR(wgetch(win));
    /* Use the w-forms: the refresh()/printw() macros reference stdscr, a data
     * symbol that this function-only shim does not export yet. */
    EXPECT_ERR(wprintw(win, "stub"));
    EXPECT_ERR(curs_set(1));
    EXPECT_ERR(start_color());
    EXPECT_ERR(init_pair(1, COLOR_RED, COLOR_BLACK));
    EXPECT_ERR(napms(10));
    EXPECT_FALSE(isendwin());
    EXPECT_ERR(endwin());
    EXPECT_ERR(delwin(win));

    printf("stub smoke: %d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}

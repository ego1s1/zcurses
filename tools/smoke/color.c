/*
 * Color and attribute smoke test for the zcurses C ABI shim.
 *
 * Unlike smoke.c, this program expects the color and attribute exports to be
 * real: initscr must install a screen, start_color must succeed, and
 * init_pair/pair_content must round trip the requested colors. Run it under a
 * pty with a color terminal; the runner checks the PAIR lines against the
 * requested values and DONE at the end.
 *
 * The stdscr macros are undefined before the attr_* calls because stdscr is a
 * data symbol this function-only shim does not export yet; the functions
 * themselves resolve stdscr internally.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include color.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o color
 *   TERM=xterm-256color ./color   (under a pty, not a pipe)
 */
#include <curses.h>
#include <stdio.h>

static int failures;

static void check_pair(short pair, short fg, short bg)
{
    short got_fg = -1;
    short got_bg = -1;

    if (init_pair(pair, fg, bg) != OK) {
        printf("FAIL: init_pair(%d, %d, %d) did not return OK\n",
               (int) pair, (int) fg, (int) bg);
        ++failures;
        return;
    }
    if (pair_content(pair, &got_fg, &got_bg) != OK) {
        printf("FAIL: pair_content(%d) did not return OK\n", (int) pair);
        ++failures;
        return;
    }
    printf("PAIR %d FG %d BG %d\n", (int) pair, (int) got_fg, (int) got_bg);
    if (got_fg != fg || got_bg != bg) {
        printf("FAIL: pair %d requested FG %d BG %d\n",
               (int) pair, (int) fg, (int) bg);
        ++failures;
    }
}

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

    check_pair(7, COLOR_RED, COLOR_BLUE);
    check_pair(9, COLOR_CYAN, COLOR_YELLOW);

    int allocated = alloc_pair(COLOR_GREEN, COLOR_MAGENTA);
    int found = find_pair(COLOR_GREEN, COLOR_MAGENTA);
    printf("ALLOC_PAIR %d FIND_PAIR %d\n", allocated, found);
    if (allocated == ERR || allocated != found || free_pair(allocated) != OK) {
        printf("FAIL: alloc_pair/find_pair/free_pair did not agree\n");
        ++failures;
    }

    /* Exercise the function symbols behind the COLOR_PAIR/PAIR_NUMBER
     * macros, and the window attribute round trip. */
#undef COLOR_PAIR
#undef PAIR_NUMBER
    int packed = COLOR_PAIR(7);
    printf("COLOR_PAIR 7 %d PAIR_NUMBER %d\n", packed, PAIR_NUMBER(packed));
    if (PAIR_NUMBER(packed) != 7) {
        printf("FAIL: PAIR_NUMBER(COLOR_PAIR(7)) was not 7\n");
        ++failures;
    }

    attr_t at = 0;
    short pair = 0;
    if (wattr_on(win, A_BOLD, NULL) != OK ||
        wattr_get(win, &at, &pair, NULL) != OK ||
        at != A_BOLD) {
        printf("FAIL: wattr_on/wattr_get did not round trip A_BOLD\n");
        ++failures;
    }

    /* The stdscr forms resolve the current screen inside the shim. */
#undef attr_on
#undef attr_get
    if (attr_on(A_UNDERLINE, NULL) != OK ||
        attr_get(&at, &pair, NULL) != OK ||
        at != (A_BOLD | A_UNDERLINE)) {
        printf("FAIL: attr_on/attr_get did not round trip on stdscr\n");
        ++failures;
    }

    if (endwin() != OK) {
        printf("FAIL: endwin did not return OK\n");
        return 1;
    }
    printf("DONE %d\n", failures);
    return failures == 0 ? 0 : 1;
}

/* Behaviour checks for test/differential/run_differential.py.
 * Prints KEY=VALUE lines after endwin; the runner compares them between
 * zcurses and system ncurses. Modes: main (default), slkpre.
 */
#include <curses.h>
#include <stdio.h>
#include <string.h>

static void kv(const char *k, long v) { printf("%s=%ld\n", k, v); }

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "slkpre") == 0) {
        int r = slk_init(1);
        WINDOW *w = initscr();
        int y, x;
        getbegyx(w, y, x);
        endwin();
        kv("slk_init_ret", r);
        kv("lines", LINES);
        kv("stdscr_y", y);
        return 0;
    }
    initscr();
    start_color();
    int rows, cols;
    getmaxyx(stdscr, rows, cols);
    printf("size=%dx%d\n", rows, cols);
    kv("colors", COLORS);
    kv("pairs", COLOR_PAIRS);

    /* dupwin/subwin inherit rendition */
    WINDOW *src = newwin(3, 10, 2, 2);
    wattrset(src, A_BOLD | COLOR_PAIR(1));
    WINDOW *dup = dupwin(src);
    attr_t at; short pr;
    wattr_get(dup, &at, &pr, NULL);
    kv("dupwin_bold", (at & A_BOLD) != 0);
    WINDOW *sub = derwin(src, 2, 5, 0, 0);
    wattr_get(sub, &at, &pr, NULL);
    kv("subwin_bold", (at & A_BOLD) != 0);
    wattron(src, COLOR_PAIR(2));
    wattr_get(src, &at, &pr, NULL);
    kv("attron_pair", pr);

    /* default colours reach the narrow pair table (pair 0) */
    assume_default_colors(-1, -1);
    short f = 99, b = 99;
    pair_content(0, &f, &b);
    kv("pair0_fg", f);
    kv("pair0_bg", b);

    /* reset_color_pairs resets the narrow table too */
    init_pair(1, COLOR_YELLOW, COLOR_MAGENTA);
    reset_color_pairs();
    pair_content(1, &f, &b);
    kv("reset_pair1_fg", f);

    /* background fill: werase fills with the bkgd cell */
    wbkgd(src, '.' | A_REVERSE);
    werase(src);
    chtype cell = winch(src);
    kv("erase_char", (int)(cell & A_CHARTEXT));
    kv("erase_rev", (cell & A_REVERSE) != 0);

    /* lower-right corner cell reaches the terminal */
    mvaddch(rows - 1, cols - 1, 'X');
    refresh();
    endwin();
    printf("done=1\n");
    return 0;
}

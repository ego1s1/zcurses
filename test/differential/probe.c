/* Differential probe for test/differential/run_differential.py.
 * Behaviour under test: coloured header, reverse-video selection that
 * moves with j/k and both arrow-key encodings, no tty echo, clean exit
 * on q / Ctrl-C / Ctrl-D.
 * Keys: Up/Down or j/k move, Enter select, q/Ctrl-C/Ctrl-D quit.
 */
#include <curses.h>
#include <stdlib.h>

static const char *items[] = {"alpha", "beta", "gamma", "delta"};
#define NITEMS ((int)(sizeof items / sizeof items[0]))

int main(void) {
    initscr();
    if (has_colors()) {
        start_color();
        init_pair(1, COLOR_WHITE, COLOR_BLUE);
        init_pair(2, COLOR_YELLOW, COLOR_BLACK);
    }
    noecho();
    raw();
    keypad(stdscr, TRUE);
    curs_set(0);

    int sel = 0, ch = 0;
    while (ch != 'q' && ch != 'Q' && ch != 3 && ch != 4) { /* 3=Ctrl-C, 4=Ctrl-D */
        erase();
        if (has_colors()) attron(COLOR_PAIR(1));
        mvprintw(0, 0, "PROBE-HEADER");
        if (has_colors()) attroff(COLOR_PAIR(1));
        if (has_colors()) attron(COLOR_PAIR(2));
        mvprintw(1, 0, "SEL:%s", items[sel]);
        if (has_colors()) attroff(COLOR_PAIR(2));
        refresh();

        WINDOW *win = newwin(NITEMS + 2, 24, 3, 0);
        box(win, 0, 0);
        for (int i = 0; i < NITEMS; i++) {
            if (i == sel) wattron(win, A_REVERSE);
            mvwprintw(win, 1 + i, 2, "%s", items[i]);
            if (i == sel) wattroff(win, A_REVERSE);
        }
        wrefresh(win);
        delwin(win);

        ch = getch();
        switch (ch) {
            case KEY_UP: case 'k': if (sel > 0) sel--; break;
            case KEY_DOWN: case 'j': if (sel < NITEMS - 1) sel++; break;
            default: break;
        }
    }
    endwin();
    printf("PROBE-EXIT\n");
    return 0;
}

/*
 * wgetch refresh smoke test for the zcurses C ABI shim.
 *
 * printw writes BEFORE-GETCH into stdscr WITHOUT a refresh. Upstream
 * ncurses' wgetch calls recur_wrefresh before it blocks, so the text reaches
 * the terminal while the program waits for a key. The key the pty runner
 * sends is then echoed with addch and flushed by refresh.
 *
 * The runner sends one key after a short delay and asserts BEFORE-GETCH was
 * captured before the key was sent (and therefore before the echoed key)
 * and that the program exits 0.
 *
 * The shim exports functions, not the stdscr data symbol, so the header
 * macros are turned off.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include wgetchrefresh.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o wgetchrefresh
 *   TERM=xterm-256color ./wgetchrefresh   (under a pty, not a pipe)
 */
#define NCURSES_NOMACROS 1
#include <curses.h>

int main(void)
{
    int ch;

    initscr();
    printw("BEFORE-GETCH");
    ch = getch();               /* must flush BEFORE-GETCH before blocking */
    addch('[');
    addch(ch);
    addch(']');
    refresh();
    endwin();
    return 0;
}

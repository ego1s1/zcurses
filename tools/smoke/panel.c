/*
 * Panel smoke test for the zcurses C ABI shim.
 *
 * Expects the panel exports to be real: new_panel must stack a PANEL over a
 * WINDOW from libncursesw, update_panels must refresh the stacked windows,
 * and del_panel must unlink and free them. Run it under a pty: the runner
 * checks that both panel texts and MARKER reach the terminal and that the
 * exit status is 0.
 *
 * Build against a staged install (the repo does not ship panel.h, so the
 * header comes from the ncurses source or an installed ncurses):
 *   cc -I<prefix>/include -I/opt/homebrew/opt/ncurses/include panel.c \
 *      -L<prefix>/lib -lpanelw -lncursesw -Wl,-rpath,<prefix>/lib -o panel
 *   TERM=xterm-256color ./panel   (under a pty, not a pipe)
 */
#include <curses.h>
#include <panel.h>
#include <stdio.h>

int main(void)
{
    if (initscr() == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    WINDOW *lower = newwin(5, 20, 0, 0);
    WINDOW *upper = newwin(5, 20, 2, 10);
    if (lower == NULL || upper == NULL) {
        printf("FAIL: newwin returned NULL\n");
        endwin();
        return 1;
    }

    if (mvwaddstr(lower, 0, 0, "PANEL-ONE") == ERR ||
        mvwaddstr(upper, 0, 0, "PANEL-TWO") == ERR) {
        printf("FAIL: mvwaddstr returned ERR\n");
        endwin();
        return 1;
    }

    PANEL *bottom = new_panel(lower);
    PANEL *top = new_panel(upper);
    if (bottom == NULL || top == NULL) {
        printf("FAIL: new_panel returned NULL\n");
        endwin();
        return 1;
    }
    if (panel_window(top) != upper) {
        printf("FAIL: panel_window did not return the stacked window\n");
        endwin();
        return 1;
    }
    if (panel_above(bottom) != top || panel_below(top) != bottom) {
        printf("FAIL: panel stack links are wrong\n");
        endwin();
        return 1;
    }

    update_panels();
    doupdate();

    printf("MARKER: panels stacked and refreshed\n");
    fflush(stdout);

    if (del_panel(top) == ERR || del_panel(bottom) == ERR) {
        printf("FAIL: del_panel returned ERR\n");
        endwin();
        return 1;
    }
    endwin();

    delwin(upper);
    delwin(lower);
    return 0;
}

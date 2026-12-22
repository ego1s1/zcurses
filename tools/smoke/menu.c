/*
 * Menu smoke test for the zcurses C ABI shim (libmenuw).
 *
 * Expects the menu exports to be real: new_item and new_menu connect three
 * items, post_menu draws them into stdscr, and menu_driver moves and toggles
 * programmatically with no input. Run it under a pty: the runner checks that
 * the item text and MARKER reach the terminal and that the exit status is 0.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include menu.c -L<prefix>/lib -lmenuw -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o menu
 *   TERM=xterm-256color ./menu   (under a pty, not a pipe)
 */
/* The shim exports functions, not the stdscr data symbol, so the header
 * macros (refresh -> wrefresh(stdscr), ...) are turned off. */
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <menu.h>
#include <stdio.h>

#define CHECK(cond, what) \
    do { \
        if (!(cond)) { \
            printf("FAIL: %s\n", what); \
            return 1; \
        } \
    } while (0)

int main(void)
{
    WINDOW *std = initscr();
    if (std == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    ITEM *items[4];
    items[0] = new_item("alpha", "first");
    items[1] = new_item("beta", "second");
    items[2] = new_item("gamma", "third");
    items[3] = NULL;
    CHECK(items[0] && items[1] && items[2], "new_item returned NULL");

    MENU *menu = new_menu(items);
    CHECK(menu != NULL, "new_menu returned NULL");
    CHECK(item_count(menu) == 3, "item_count is not 3");
    CHECK(current_item(menu) == items[0], "current_item is not the first item");

    int rows = 0, cols = 0, sdesc = 0, srows = 0, scols = 0;
    CHECK(scale_menu(menu, &rows, &cols) == E_OK, "scale_menu failed");
    printf("SCALE: %dx%d\n", rows, cols);
    menu_format(menu, &rows, &cols);
    CHECK(menu_spacing(menu, &sdesc, &srows, &scols) == E_OK, "menu_spacing failed");
    printf("FORMAT: %dx%d SPACING: %d/%d/%d\n", rows, cols, sdesc, srows, scols);

    /* O_ONEVALUE forbids REQ_TOGGLE_ITEM; clear it before posting. */
    CHECK(set_menu_opts(menu, menu_opts(menu) & ~O_ONEVALUE) == E_OK, "set_menu_opts failed");
    CHECK(post_menu(menu) == E_OK, "post_menu failed");
    CHECK(menu_driver(menu, REQ_DOWN_ITEM) == E_OK, "REQ_DOWN_ITEM failed");
    CHECK(current_item(menu) == items[1], "REQ_DOWN_ITEM did not move to beta");
    CHECK(menu_driver(menu, REQ_TOGGLE_ITEM) == E_OK, "REQ_TOGGLE_ITEM failed");
    CHECK(pos_menu_cursor(menu) == E_OK, "pos_menu_cursor failed");
    wrefresh(std);

    printf("ITEM: %s - %s\n", item_name(items[1]), item_description(items[1]));
    printf("MARKER: menu posted and driven\n");
    fflush(stdout);

    CHECK(unpost_menu(menu) == E_OK, "unpost_menu failed");
    CHECK(free_menu(menu) == E_OK, "free_menu failed");
    for (int i = 0; i < 3; i++) {
        CHECK(free_item(items[i]) == E_OK, "free_item failed");
    }
    endwin();
    return 0;
}

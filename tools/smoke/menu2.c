/*
 * Menu smoke test 2 for the zcurses C ABI shim (libmenuw).
 *
 * Exercises the attributes, mark, pad, hooks, user pointers, window and
 * request-name entry points added by the second menu slice. The pty runner
 * checks the stable MENU2_* markers below and that the program exits 0.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include menu2.c -L<prefix>/lib -lmenuw -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o menu2
 *   TERM=xterm-256color ./menu2   (under a pty, not a pipe)
 */
/* The shim exports functions, not the stdscr data symbol, so the header
 * macros (refresh -> wrefresh(stdscr), ...) are turned off. */
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <menu.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond, what) \
    do { \
        if (!(cond)) { \
            printf("FAIL: %s\n", what); \
            endwin(); \
            return 1; \
        } \
    } while (0)

static int payload = 42;

static void menu_hook(MENU *menu)
{
    (void)menu;
}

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

    CHECK(set_item_userptr(items[1], &payload) == E_OK, "set_item_userptr failed");
    CHECK(item_userptr(items[1]) == &payload, "item_userptr did not read back");

    CHECK(set_menu_win(menu, std) == E_OK, "set_menu_win failed");
    CHECK(menu_win(menu) == std, "menu_win did not read back");
    CHECK(menu_sub(menu) == std, "menu_sub did not fall back to the window");

    CHECK(set_menu_fore(menu, A_REVERSE | A_BOLD) == E_OK, "set_menu_fore failed");
    CHECK(menu_fore(menu) == (A_REVERSE | A_BOLD), "menu_fore did not read back");

    CHECK(set_menu_mark(menu, ">>") == E_OK, "set_menu_mark failed");
    CHECK(strcmp(menu_mark(menu), ">>") == 0, "menu_mark did not read back");

    CHECK(set_menu_pad(menu, '|') == E_OK, "set_menu_pad failed");
    CHECK(menu_pad(menu) == '|', "menu_pad did not read back");

    CHECK(set_menu_init(menu, menu_hook) == E_OK, "set_menu_init failed");
    CHECK(menu_init(menu) == menu_hook, "menu_init did not read back");
    CHECK(set_menu_userptr(menu, &payload) == E_OK, "set_menu_userptr failed");
    CHECK(menu_userptr(menu) == &payload, "menu_userptr did not read back");

    CHECK(post_menu(menu) == E_OK, "post_menu failed");
    CHECK(item_visible(items[0]), "first item is not visible");
    CHECK(top_row(menu) == 0, "top_row is not 0");

    int request = menu_request_by_name("next_item");
    CHECK(request == REQ_NEXT_ITEM, "menu_request_by_name did not find NEXT_ITEM");
    CHECK(strcmp(menu_request_name(request), "NEXT_ITEM") == 0, "menu_request_name mismatch");
    CHECK(menu_driver(menu, request) == E_OK, "menu_driver(REQ_NEXT_ITEM) failed");
    CHECK(current_item(menu) == items[1], "REQ_NEXT_ITEM did not move to beta");

    printf("MENU2_FORE=%lu\n", (unsigned long)menu_fore(menu));
    printf("MENU2_MARK=%s\n", menu_mark(menu));
    printf("MENU2_USERPTR=%d\n", *(int *)item_userptr(items[1]));
    printf("MENU2_REQUEST=%d\n", request);
    printf("MENU2_CURRENT=%s\n", item_name(current_item(menu)));
    printf("MENU2_PAD=%d\n", menu_pad(menu));
    fflush(stdout);

    CHECK(unpost_menu(menu) == E_OK, "unpost_menu failed");
    CHECK(free_menu(menu) == E_OK, "free_menu failed");
    for (int i = 0; i < 3; i++) {
        CHECK(free_item(items[i]) == E_OK, "free_item failed");
    }
    endwin();
    return 0;
}

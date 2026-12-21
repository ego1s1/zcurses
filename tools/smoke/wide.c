/*
 * Wide-character smoke test for the zcurses C ABI shim.
 *
 * Unlike smoke.c, this program expects the wide add and wide input exports
 * to be real: addwstr must store a CJK string and a combining sequence,
 * refresh must paint their UTF-8 bytes, get_wch must decode the UTF-8 bytes
 * the pty runner sends back, and unget_wch must push a wide character that
 * the next get_wch reads without touching the terminal.
 *
 * The runner waits for the painted CJK bytes, sends the UTF-8 bytes of one
 * wide character and asserts the markers, the combining bytes and exit 0.
 *
 * The shim exports functions, not the stdscr data symbol, so the header
 * macros that name stdscr (refresh, ...) are turned off.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include wide.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o wide
 *   TERM=xterm-256color ./wide   (under a pty, not a pipe)
 */
#define _XOPEN_SOURCE_EXTENDED 1
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <locale.h>
#include <stdio.h>

int main(void)
{
    setlocale(LC_ALL, "");

    WINDOW *win = initscr();
    if (win == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }
    cbreak();
    noecho();

    /* A wide CJK string and a base plus combining mark. */
    if (addwstr(L"\u6f22\u5b57") == ERR) {
        printf("FAIL: addwstr CJK\n");
        return 1;
    }
    if (addwstr(L" e\u0301") == ERR) {
        printf("FAIL: addwstr combining\n");
        return 1;
    }
    wrefresh(win);

    /* Read the first painted cell back through the wide read path. */
    cchar_t wcell;
    if (wmove(win, 0, 0) == ERR || win_wch(win, &wcell) == ERR) {
        printf("FAIL: win_wch\n");
        return 1;
    }
    printf("\r\nMARKER0 base=%04x\r\n", (unsigned) wcell.chars[0]);
    fflush(stdout);

    wint_t wc = 0;
    int code = get_wch(&wc);
    printf("\r\nMARKER code=%d wc=%04x\r\n", code, (unsigned) wc);
    fflush(stdout);

    int status = 0;
    if (code != OK || wc != 0x6f22) {
        status = 1;
    }

    /* A pushed-back wide character is read before the terminal. */
    if (unget_wch(L'\u5b57') == ERR) {
        printf("FAIL: unget_wch\n");
        status = 1;
    }
    wc = 0;
    code = get_wch(&wc);
    printf("MARKER2 code=%d wc=%04x\r\n", code, (unsigned) wc);
    fflush(stdout);
    if (code != OK || wc != 0x5b57) {
        status = 1;
    }

    endwin();
    printf(status == 0 ? "DONE\n" : "FAILED\n");
    fflush(stdout);
    return status;
}

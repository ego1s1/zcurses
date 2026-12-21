/*
 * Misc smoke test for the zcurses C ABI shim.
 *
 * Exercises the border and line family, pads and prefresh, putwin/getwin,
 * the scr_* screen files, resizing, window options, backgrounds and the
 * overlay copies. The runner starts it under a pty and checks that the box
 * characters, the pad text and MARKER reach the terminal and that it exits 0.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include misc.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o misc
 *   TERM=xterm-256color ./misc   (under a pty, not a pipe)
 */
/* The installed header only declares the wide-character API when a wide
 * application asks for it; the shim is built with wide support. */
#define NCURSES_WIDECHAR 1

/*
 * NCURSES_NOMACROS: the installed header otherwise expands border/refresh and
 * the get* accessors into macros that poke at ncurses' struct _win_st layout,
 * which this shim does not share. The macros would bypass the exported
 * functions this test is meant to prove.
 */
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <stdio.h>

static int failed(const char *what)
{
    printf("FAIL: %s\n", what);
    fflush(stdout);
    return 1;
}

int main(void)
{
    WINDOW *std = initscr();
    if (std == NULL)
        return failed("initscr returned NULL");

    /* Draw a border on stdscr and paint it. */
    if (wborder(std, '|', '|', '-', '-', '+', '+', '+', '+') == ERR)
        return failed("wborder returned ERR");
    if (wrefresh(std) == ERR)
        return failed("wrefresh of stdscr returned ERR");

    /* Box and text on an ordinary window. */
    WINDOW *win = newwin(5, 20, 7, 5);
    if (win == NULL)
        return failed("newwin returned NULL");
    if (box(win, 0, 0) == ERR)
        return failed("box returned ERR");
    if (mvwaddstr(win, 2, 2, "BOXTEXT") == ERR)
        return failed("mvwaddstr returned ERR");
    if (wrefresh(win) == ERR)
        return failed("wrefresh returned ERR");

    /* Pad: write text into it and show a viewport with prefresh. */
    WINDOW *pad = newpad(10, 30);
    if (pad == NULL)
        return failed("newpad returned NULL");
    if (mvwaddstr(pad, 0, 0, "PADTEXT") == ERR)
        return failed("mvwaddstr on pad returned ERR");
    if (prefresh(pad, 0, 0, 3, 30, 6, 50) == ERR)
        return failed("prefresh returned ERR");

    /* putwin/getwin round trip through a FILE. */
    FILE *out = fopen("misc.dump", "w");
    if (out == NULL)
        return failed("fopen for putwin");
    if (putwin(win, out) == ERR)
        return failed("putwin returned ERR");
    fclose(out);

    FILE *in = fopen("misc.dump", "r");
    if (in == NULL)
        return failed("fopen for getwin");
    WINDOW *back = getwin(in);
    fclose(in);
    if (back == NULL)
        return failed("getwin returned NULL");
    if ((getmaxy)(back) != 5 || (getmaxx)(back) != 20)
        return failed("getwin geometry mismatch");
    if ((getbegy)(back) != 7 || (getbegx)(back) != 5)
        return failed("getwin origin mismatch");
    if (delwin(back) == ERR)
        return failed("delwin of getwin window");

    /* scr_dump/scr_restore round trip. */
    if (scr_dump("misc.scr") == ERR)
        return failed("scr_dump returned ERR");
    if (scr_restore("misc.scr") == ERR)
        return failed("scr_restore returned ERR");

    /* Resize and window options. */
    if (wresize(win, 6, 22) == ERR)
        return failed("wresize returned ERR");
    if ((getmaxy)(win) != 6 || (getmaxx)(win) != 22)
        return failed("wresize geometry mismatch");
    if (idlok(win, TRUE) == ERR)
        return failed("idlok returned ERR");
    if (!(is_idlok)(win))
        return failed("is_idlok did not report the set flag");
    idcok(win, FALSE);
    if ((is_idcok)(win))
        return failed("is_idcok did not report the cleared flag");

    /* Backgrounds: set one and read both views back. */
    if (wbkgd(win, ' ' | A_REVERSE) == ERR)
        return failed("wbkgd returned ERR");
    if ((getbkgd)(win) != (' ' | A_REVERSE))
        return failed("getbkgd mismatch");
    cchar_t background;
    if ((wgetbkgrnd)(win, &background) == ERR)
        return failed("wgetbkgrnd returned ERR");

    /* Attribute shims: getattrs and wcolor_set go through them. */
    if ((wattrset)(win, A_BOLD) == ERR)
        return failed("wattrset returned ERR");
    if ((getattrs)(win) != A_BOLD)
        return failed("getattrs mismatch");
    if (wcolor_set(win, 2, NULL) == ERR)
        return failed("wcolor_set returned ERR");
    attr_t at = 0;
    short pair = 0;
    if ((wattr_get)(win, &at, &pair, NULL) == ERR)
        return failed("wattr_get returned ERR");
    if (at != A_BOLD || pair != 2)
        return failed("wcolor_set did not set the pair");
    if ((wattrset)(win, A_NORMAL) == ERR)
        return failed("wattrset reset returned ERR");

    /* Overlay copies between windows. */
    WINDOW *copy = dupwin(win);
    if (copy == NULL)
        return failed("dupwin returned NULL");
    if (overwrite(win, copy) == ERR)
        return failed("overwrite returned ERR");
    if (overlay(win, copy) == ERR)
        return failed("overlay returned ERR");
    if (copywin(win, copy, 0, 0, 0, 0, 2, 3, FALSE) == ERR)
        return failed("copywin returned ERR");
    if (delwin(copy) == ERR)
        return failed("delwin of copy");

    if (delwin(win) == ERR)
        return failed("delwin of win");
    if (delwin(pad) == ERR)
        return failed("delwin of pad");

    printf("MARKER: misc smoke ok\n");
    fflush(stdout);
    endwin();
    return 0;
}

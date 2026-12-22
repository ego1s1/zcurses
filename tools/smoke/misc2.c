/*
 * Second misc smoke test for the zcurses C ABI shim.
 *
 * Exercises the line/scroll/redraw/tab exports that this slice implements:
 * three lines are written, the cursor is put on line 2, deleteln moves the
 * lines below it up, insertln opens the gap again, redrawwin repaints, and
 * set_tabsize(4) makes a tab land on column 4. The rows are read back with
 * winchnstr and printed as ROWn:[text] so the pty runner can assert the final
 * arrangement, then MARKER is printed and endwin must restore the terminal.
 *
 * NCURSES_NOMACROS keeps the header from expanding deleteln/insertln/redrawwin
 * into winsdelln/wredrawln calls that would bypass the exported functions.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include misc2.c -L<prefix>/lib -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o misc2
 *   TERM=xterm-256color ./misc2   (under a pty, not a pipe)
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

/* Print one stdscr row, trailing blanks trimmed, as ROWn:[text]. */
static int dump_row(WINDOW *win, int row, int width)
{
    /* winchnstr terminates after the copied cells, like C, so the buffer
     * holds one more cell than the count. */
    chtype buf[81];
    int i, last = -1;

    if (width > (int)(sizeof(buf) / sizeof(buf[0])) - 1)
        width = (int)(sizeof(buf) / sizeof(buf[0])) - 1;
    if (wmove(win, row, 0) == ERR)
        return failed("wmove for the dump");
    if (winchnstr(win, buf, width) == ERR)
        return failed("winchnstr");

    for (i = 0; i < width; i++) {
        unsigned ch = (unsigned)(buf[i] & A_CHARTEXT);
        if (ch != ' ' && ch != 0)
            last = i;
    }
    printf("ROW%d:[", row);
    for (i = 0; i <= last; i++) {
        unsigned ch = (unsigned)(buf[i] & A_CHARTEXT);
        putchar(ch == 0 ? ' ' : (int)ch);
    }
    printf("]\n");
    return 0;
}

int main(void)
{
    WINDOW *std = initscr();
    int row;

    if (std == NULL)
        return failed("initscr returned NULL");

    if (waddstr(std, "line one") == ERR)
        return failed("waddstr line one");
    if (waddstr(std, "\nline two") == ERR)
        return failed("waddstr line two");
    if (waddstr(std, "\nline three") == ERR)
        return failed("waddstr line three");

    /* Delete line 2, then open the gap again: rows become
     * "line one", blank, "line three". */
    if (wmove(std, 1, 0) == ERR)
        return failed("wmove to line 2");
    if (deleteln() == ERR)
        return failed("deleteln");
    if (insertln() == ERR)
        return failed("insertln");
    if (redrawwin(std) == ERR)
        return failed("redrawwin");

    /* A tab after set_tabsize(4) reaches column 4, not the default 8. */
    if (set_tabsize(4) == ERR)
        return failed("set_tabsize");
    if (wmove(std, 4, 0) == ERR)
        return failed("wmove to tab row");
    if (waddstr(std, "A\tB") == ERR)
        return failed("waddstr tab");

    if (wrefresh(std) == ERR)
        return failed("wrefresh");

    for (row = 0; row <= 4; row++) {
        if (dump_row(std, row, 80) != 0)
            return 1;
    }

    printf("MARKER: lines shifted, redrawn and tab expanded\n");
    fflush(stdout);
    endwin();
    return 0;
}

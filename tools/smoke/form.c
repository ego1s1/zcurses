/*
 * Form smoke test for the zcurses C ABI shim (libformw).
 *
 * Expects the form exports to be real: two fields with buffers are connected
 * by new_form, post_form draws them into stdscr, and form_driver moves to the
 * second field and edits it (REQ_INS_CHAR then a data character). Run it under
 * a pty: the runner checks that the MARKER line with the read-back field
 * contents reaches the terminal and that the exit status is 0.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include form.c -L<prefix>/lib -lformw -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o form
 *   TERM=xterm-256color ./form   (under a pty, not a pipe)
 */
#include <curses.h>
#include <form.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond, what) \
    do { \
        if (!(cond)) { \
            printf("FAIL: %s\n", what); \
            return 1; \
        } \
    } while (0)

static void trim(char *text)
{
    size_t len = strlen(text);

    while (len > 0 && text[len - 1] == ' ')
        text[--len] = '\0';
}

int main(void)
{
    WINDOW *std = initscr();
    if (std == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    FIELD *first = new_field(1, 10, 0, 0, 0, 0);
    FIELD *second = new_field(1, 10, 2, 0, 0, 0);
    CHECK(first != NULL && second != NULL, "new_field returned NULL");

    CHECK(set_field_buffer(first, 0, "hello") == E_OK, "set_field_buffer(first) failed");
    CHECK(set_field_buffer(second, 0, "world") == E_OK, "set_field_buffer(second) failed");

    FIELD *items[3];
    items[0] = first;
    items[1] = second;
    items[2] = NULL;

    FORM *form = new_form(items);
    CHECK(form != NULL, "new_form returned NULL");
    CHECK(field_count(form) == 2, "field_count is not 2");
    CHECK(current_field(form) == first, "current_field is not the first field");

    int rows = 0, cols = 0;
    CHECK(scale_form(form, &rows, &cols) == E_OK, "scale_form failed");
    printf("SCALE: %dx%d\n", rows, cols);

    CHECK(post_form(form) == E_OK, "post_form failed");
    CHECK(form_driver(form, REQ_NEXT_FIELD) == E_OK, "REQ_NEXT_FIELD failed");
    CHECK(current_field(form) == second, "REQ_NEXT_FIELD did not move to the second field");
    CHECK(form_driver(form, REQ_INS_CHAR) == E_OK, "REQ_INS_CHAR failed");
    CHECK(form_driver(form, 'X') == E_OK, "'X' data entry failed");

    char first_text[11];
    char second_text[11];
    strncpy(first_text, field_buffer(first, 0), 10);
    first_text[10] = '\0';
    strncpy(second_text, field_buffer(second, 0), 10);
    second_text[10] = '\0';
    trim(first_text);
    trim(second_text);
    printf("MARKER: first=%s second=%s\n", first_text, second_text);
    fflush(stdout);

    CHECK(unpost_form(form) == E_OK, "unpost_form failed");
    CHECK(free_form(form) == E_OK, "free_form failed");
    CHECK(free_field(first) == E_OK, "free_field(first) failed");
    CHECK(free_field(second) == E_OK, "free_field(second) failed");
    endwin();
    return 0;
}

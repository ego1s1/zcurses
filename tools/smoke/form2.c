/*
 * Form smoke test 2 for the zcurses C ABI shim (libformw).
 *
 * Exercises the second form slice: field attributes, justification, pad,
 * status, user pointers, pages, growable/linked fields, form options, hooks,
 * user pointer, field array access, data_ahead/data_behind, the request-name
 * table and custom fieldtypes. The pty runner checks the stable FORM2_*
 * markers below and that the program exits 0.
 *
 * Build against a staged install:
 *   cc -I<prefix>/include form2.c -L<prefix>/lib -lformw -lncursesw \
 *      -Wl,-rpath,<prefix>/lib -o form2
 *   TERM=xterm-256color ./form2   (under a pty, not a pipe)
 */
/* The shim exports functions, not the stdscr data symbol, so the header
 * macros (refresh -> wrefresh(stdscr), ...) are turned off. */
#define NCURSES_NOMACROS 1
#include <curses.h>
#include <form.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond, what) \
    do { \
        if (!(cond)) { \
            printf("FAIL: %s\n", what); \
            fflush(stdout); \
            endwin(); \
            return 1; \
        } \
    } while (0)

static int payload = 42;

static void form_hook(FORM *form)
{
    (void)form;
}

static bool custom_check(FIELD *field, const void *arg)
{
    const char *text = field_buffer(field, 0);
    const char *prefix = arg;

    return strncmp(text, prefix, strlen(prefix)) == 0;
}

static bool custom_char(int ch, const void *arg)
{
    (void)arg;
    return ch >= '0' && ch <= '9';
}

static void *make_arg(va_list *ap)
{
    return va_arg(*ap, void *);
}

static void free_arg(void *arg)
{
    (void)arg;
}

static bool next_choice(FIELD *field, const void *arg)
{
    (void)field;
    (void)arg;
    return FALSE;
}

static bool prev_choice(FIELD *field, const void *arg)
{
    (void)field;
    (void)arg;
    return FALSE;
}

int main(void)
{
    WINDOW *std = initscr();
    if (std == NULL) {
        printf("FAIL: initscr returned NULL\n");
        return 1;
    }

    FIELD *first = new_field(1, 10, 0, 0, 1, 0);
    FIELD *second = new_field(1, 10, 2, 0, 0, 0);
    CHECK(first != NULL && second != NULL, "new_field returned NULL");

    CHECK(set_field_buffer(first, 0, "hello") == E_OK, "set_field_buffer(first) failed");
    CHECK(set_field_buffer(second, 0, "world") == E_OK, "set_field_buffer(second) failed");

    CHECK(set_field_fore(first, A_REVERSE | A_BOLD) == E_OK, "set_field_fore failed");
    CHECK(field_fore(first) == (A_REVERSE | A_BOLD), "field_fore did not read back");
    CHECK(set_field_back(first, A_UNDERLINE) == E_OK, "set_field_back failed");
    CHECK(field_back(first) == A_UNDERLINE, "field_back did not read back");
    CHECK(set_field_just(first, JUSTIFY_RIGHT) == E_OK, "set_field_just failed");
    CHECK(field_just(first) == JUSTIFY_RIGHT, "field_just did not read back");
    CHECK(set_field_just(first, 99) == E_BAD_ARGUMENT, "set_field_just accepted 99");
    CHECK(set_field_pad(second, '|') == E_OK, "set_field_pad failed");
    CHECK(field_pad(second) == '|', "field_pad did not read back");
    CHECK(set_field_userptr(first, &payload) == E_OK, "set_field_userptr failed");
    CHECK(field_userptr(first) == &payload, "field_userptr did not read back");
    CHECK(set_field_status(first, TRUE) == E_OK, "set_field_status failed");
    CHECK(field_status(first), "field_status did not read back");

    CHECK(set_max_field(first, 0) == E_OK, "set_max_field failed");
    {
        int maxgrow = -1;
        CHECK(dynamic_field_info(first, NULL, NULL, &maxgrow) == E_OK, "dynamic_field_info failed");
        CHECK(maxgrow == 0, "dynamic_field_info maxgrow is not 0");
    }

    CHECK(set_new_page(second, TRUE) == E_OK, "set_new_page failed");
    CHECK(new_page(second), "new_page did not read back");

    FIELD *items[3];
    items[0] = first;
    items[1] = second;
    items[2] = NULL;
    FORM *form = new_form(items);
    CHECK(form != NULL, "new_form returned NULL");

    CHECK(form_fields(form) == items, "form_fields did not return the array");
    CHECK(field_count(form) == 2, "field_count is not 2");
    CHECK(form_page(form) == 0, "form_page is not 0");
    CHECK(form_opts(form) == (O_NL_OVERLOAD | O_BS_OVERLOAD), "unexpected default form_opts");
    CHECK(set_form_opts(form, O_NL_OVERLOAD) == E_OK, "set_form_opts failed");
    CHECK(form_opts(form) == O_NL_OVERLOAD, "form_opts did not read back");
    CHECK(form_opts_on(form, O_BS_OVERLOAD) == E_OK, "form_opts_on failed");
    CHECK(form_opts(form) == (O_NL_OVERLOAD | O_BS_OVERLOAD), "form_opts_on did not set the bit");
    CHECK(form_opts_off(form, O_BS_OVERLOAD) == E_OK, "form_opts_off failed");
    CHECK(form_opts(form) == O_NL_OVERLOAD, "form_opts_off did not clear the bit");
    CHECK(set_form_opts(form, O_NL_OVERLOAD | O_BS_OVERLOAD) == E_OK, "set_form_opts restore failed");

    CHECK(set_form_init(form, form_hook) == E_OK, "set_form_init failed");
    CHECK(form_init(form) == form_hook, "form_init did not read back");
    CHECK(set_field_term(form, form_hook) == E_OK, "set_field_term failed");
    CHECK(field_term(form) == form_hook, "field_term did not read back");
    CHECK(set_form_userptr(form, &payload) == E_OK, "set_form_userptr failed");
    CHECK(form_userptr(form) == &payload, "form_userptr did not read back");

    FIELDTYPE *custom = new_fieldtype(custom_check, custom_char);
    CHECK(custom != NULL, "new_fieldtype returned NULL");
    CHECK(new_fieldtype(NULL, NULL) == NULL, "new_fieldtype(NULL, NULL) is not NULL");
    CHECK(set_fieldtype_arg(custom, make_arg, NULL, free_arg) == E_OK, "set_fieldtype_arg failed");
    CHECK(set_fieldtype_arg(custom, NULL, NULL, NULL) == E_BAD_ARGUMENT, "set_fieldtype_arg accepted no make_arg");
    CHECK(set_fieldtype_choice(custom, next_choice, prev_choice) == E_OK, "set_fieldtype_choice failed");
    CHECK(set_fieldtype_choice(custom, NULL, prev_choice) == E_BAD_ARGUMENT, "set_fieldtype_choice accepted no next");
    CHECK(set_field_type(first, custom, "he") == E_OK, "set_field_type(custom) failed");
    CHECK(field_type(first) == custom, "field_type did not read back");
    CHECK(field_arg(first) != NULL, "field_arg is NULL");

    FIELDTYPE *linked_type = link_fieldtype(custom, TYPE_INTEGER);
    CHECK(linked_type != NULL, "link_fieldtype returned NULL");
    CHECK(link_fieldtype(NULL, custom) == NULL, "link_fieldtype(NULL, ...) is not NULL");
    CHECK(free_fieldtype(custom) == E_CONNECTED, "free_fieldtype(custom) while referenced");

    FIELD *linked_field = link_field(second, 3, 0);
    CHECK(linked_field != NULL, "link_field returned NULL");
    CHECK(field_buffer(linked_field, 0) == field_buffer(second, 0), "link_field did not share buffers");

    CHECK(form_request_by_name("next_field") == REQ_NEXT_FIELD, "form_request_by_name next_field");
    CHECK(form_request_by_name("VALIDATION") == REQ_VALIDATION, "form_request_by_name VALIDATION");
    CHECK(form_request_by_name("no_such") == E_NO_MATCH, "form_request_by_name no match");
    CHECK(form_request_name(REQ_NEXT_FIELD) != NULL, "form_request_name NEXT_FIELD");
    CHECK(strcmp(form_request_name(REQ_NEXT_FIELD), "NEXT_FIELD") == 0, "form_request_name mismatch");
    CHECK(form_request_name(-1) == NULL, "form_request_name(-1) is not NULL");

    CHECK(post_form(form) == E_OK, "post_form failed");

    /* The first field has one off-screen row, which starts blank. */
    CHECK(data_ahead(form) == FALSE, "data_ahead with a blank off-screen row");
    CHECK(data_behind(form) == FALSE, "data_behind at the field origin");
    CHECK(set_field_buffer(first, 0, "0123456789abcdefghij") == E_OK, "set_field_buffer(first) long failed");
    CHECK(data_ahead(form) == TRUE, "data_ahead with a filled off-screen row");

    CHECK(set_form_page(form, 1) == E_OK, "set_form_page(1) failed");
    CHECK(form_page(form) == 1, "form_page is not 1");
    CHECK(current_field(form) == second, "page 1 did not make the second field current");
    CHECK(set_form_page(form, 0) == E_OK, "set_form_page(0) failed");
    CHECK(current_field(form) == first, "page 0 did not make the first field current");

    printf("FORM2_FORE=%lu\n", (unsigned long)field_fore(first));
    printf("FORM2_BACK=%lu\n", (unsigned long)field_back(first));
    printf("FORM2_JUST=%d\n", field_just(first));
    printf("FORM2_PAD=%d\n", field_pad(second));
    printf("FORM2_STATUS=%d\n", field_status(first));
    printf("FORM2_USERPTR=%d\n", *(int *)field_userptr(first));
    printf("FORM2_FIELDS=%d\n", form_fields(form) == items);
    printf("FORM2_PAGE=%d\n", form_page(form));
    printf("FORM2_OPTS=%d\n", form_opts(form));
    printf("FORM2_AHEAD=%d\n", data_ahead(form));
    printf("FORM2_BEHIND=%d\n", data_behind(form));
    printf("FORM2_REQUEST=%s\n", form_request_name(REQ_NEXT_FIELD));
    printf("FORM2_REQUEST_CODE=%d\n", form_request_by_name("validation"));
    printf("FORM2_HOOK=%d\n", form_init(form) == form_hook);
    printf("FORM2_FORM_USERPTR=%d\n", *(int *)form_userptr(form));
    printf("FORM2_ARG=%d\n", field_arg(first) != NULL);
    fflush(stdout);

    CHECK(unpost_form(form) == E_OK, "unpost_form failed");
    CHECK(free_form(form) == E_OK, "free_form failed");
    CHECK(free_field(linked_field) == E_OK, "free_field(linked) failed");
    CHECK(free_field(first) == E_OK, "free_field(first) failed");
    CHECK(free_field(second) == E_OK, "free_field(second) failed");
    CHECK(free_fieldtype(linked_type) == E_OK, "free_fieldtype(linked) failed");
    CHECK(free_fieldtype(custom) == E_OK, "free_fieldtype(custom) failed");
    endwin();
    return 0;
}

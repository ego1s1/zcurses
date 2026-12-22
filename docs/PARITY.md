# Upstream ncurses test parity audit

Measured on 2026-12-23 against `main` at `2629ada` (branch `audit/parity-upstream`).
Toolchain: Zig 0.17.1, Apple `cc` (clang), macOS arm64.

The goal is measurement, not repair: every gap below is recorded with the
command that produces it. No library bug found here is fixed in this branch.

## Method

- Upstream tree: `/Users/priyanshu/git/ncurses` at `87c2c84` ("ncurses 6.4 -
  patch 20230311"), wide build configured in `build-wide/`. Test headers are
  the upstream ones: `build-wide/include` (`ncurses_cfg.h`, `config.h`,
  `ncurses_def.h`) and the ncurses source `include/` and `test/` directories,
  with zcurses' staged headers first.
- Staged install: `zig build --prefix <scratch>/stage` in the worktree; the
  four dynamic libraries plus headers land in `<scratch>/stage/{lib,include}`.
- Program selection: 25 entries from `test/programs` (18 assert-style
  `test_*` plus 7 demo programs). Module dependencies were read from
  `test/modules`: `popup_msg.c`, `edit_field.c` where listed; `linedata.h`
  is header-only in this tree (there is no `linedata.c`). Link profiles mirror
  the upstream `test/Makefile.in`: CURSES = `-lncursesw`, DEFAULT =
  `-lformw -lmenuw -lpanelw -lncursesw`, TINFO = `-lncursesw`; `-lutil` is
  added as upstream does.
- Compile template (one object per source, then link):
  `cc -O1 -g -DHAVE_CONFIG_H -D_DARWIN_C_SOURCE -DNDEBUG -DDATA_DIR=... \
   -I<stage>/include -I<build-wide>/include -I<ncurses>/include -I<ncurses>/test \
   -c <program>.c [<module>.c]`
  `cc <objs> -L<stage>/lib -Wl,-rpath,<stage>/lib <profile libs> -lutil -o <bin>`
- Run harness: `ptyrun.py`, a Python pty runner with a 24x80 winsize,
  `TERM=xterm-256color`, per-program timeout (10 s, 15 s for `test_delwin`) and
  hex-encoded input chunks fed 0.25 s apart. Inputs: `abc\n` then ESC for line
  editors, ESC for `test_unget_wch`, newline for `test_delwin`, `q` for
  programs that read one key, none for non-interactive tests. The full input
  per program is the `input` column of the table below.
- Every selected program builds in the upstream tree (`build-wide/test/<name>`
  exists), so a compile or link failure below is against zcurses, not against
  the test's own assumptions.

## Function-symbol completeness

`python3 tools/symbol_diff.py --lib <staged lib> [--baseline tools/baseline/<lib>-...txt --no-stubs] --list all`

| library | baseline | exported | missing | public | _sp | data | _nc_* internal | unexpected |
|---------|---------:|---------:|--------:|-------:|----:|-----:|---------------:|-----------:|
| ncursesw | 780 | 432 | 348 | 18 | 127 | 0 | 203 | 0 |
| panelw | 18 | 18 | 0 | 0 | 0 | 0 | 0 | 0 |
| menuw | 76 | 65 | 11 | 0 | 0 | 0 | 11 | 0 |
| formw | 102 | 76 | 26 | 0 | 0 | 0 | 26 | 0 |

Notes:

- `libncursesw`: 0 stub symbols remain and 0 unexpected symbols are exported.
- The `data` column is 0 for every library because all four baseline files
  contain function (`T`) symbols only: the baseline set intersects the known
  ncurses data names in an empty set. Data symbols are measured separately
  below.
- `_nc_* internal` for ncursesw includes 30 names that are also
  `_sp` variants (e.g. `_nc_do_color_sp`). They are counted as internal here.
- Public functions missing from libncursesw (18):
  `del_curterm`, `exit_terminfo`, `is_cbreak`, `is_echo`, `is_nl`, `is_raw`, `restartterm`, `set_curterm`, `setupterm`, `tgetent`, `tgetflag`, `tgetnum`, `tgetstr`, `tgoto`, `tiparm_s`, `tiscan_s`, `tputs`, `unctrl`.
- menuw missing (all internal): `_nc_Calculate_Item_Length_and_Width`, `_nc_Calculate_Text_Width`, `_nc_Connect_Items`, `_nc_Disconnect_Items`, `_nc_Draw_Menu`, `_nc_Link_Items`, `_nc_Match_Next_Character_In_Item_Name`, `_nc_New_TopRow_and_CurrentItem`, `_nc_Post_Item`, `_nc_Show_Menu`, `_nc_menu_cursor_pos`.
- formw missing (all internal): `_nc_Copy_Argument`, `_nc_Copy_Type`, `_nc_First_Active_Field`, `_nc_Free_Argument`, `_nc_Free_Type`, `_nc_Internal_Validation`, `_nc_Make_Argument`, `_nc_Position_Form_Cursor`, `_nc_Refresh_Current_Field`, `_nc_Set_Current_Field`, `_nc_Set_Form_Page`, `_nc_Synchronize_Attributes`, `_nc_Synchronize_Options`, `_nc_TYPE_ALNUM`, `_nc_TYPE_ALPHA`, `_nc_TYPE_ENUM`, `_nc_TYPE_INTEGER`, `_nc_TYPE_IPV4`, `_nc_TYPE_NUMERIC`, `_nc_TYPE_REGEXP`, `_nc_Unset_Current_Field`, `_nc_Widen_String`, `_nc_form_cursor`, `_nc_generic_fieldtype`, `_nc_get_fieldbuffer`, `_nc_set_generic_fieldtype`.
- panelw has no missing symbols.

## Data-symbol completeness (supplementary)

`symbol_diff.py` compares `T` symbols only, so the following is a direct
`nm -g` comparison of non-text global symbols between the Homebrew libraries
and the staged ones (Mach-O leading underscore stripped, `__dso_handle` and
`_mh_dylib_header` excluded as Mach-O bookkeeping):

| library | system data | zcurses data | missing public | missing _nc_* internal |
|---------|------------:|-------------:|---------------:|----------------------:|
| ncursesw | 50 | 0 | 26 | 24 |
| panelw | 0 | 0 | 0 | 0 |
| menuw | 2 | 0 | 0 | 2 |
| formw | 10 | 7 | 0 | 3 |

Public data symbols missing from libncursesw (26):
`BC`, `COLORS`, `COLOR_PAIRS`, `COLS`, `ESCDELAY`, `LINES`, `PC`, `SP`, `TABSIZE`, `UP`, `acs_map`, `boolcodes`, `boolfnames`, `boolnames`, `cur_term`, `curscr`, `newscr`, `numcodes`, `numfnames`, `numnames`, `ospeed`, `stdscr`, `strcodes`, `strfnames`, `strnames`, `ttytype`.

Internal data symbols missing from libncursesw (24):
`_nc_check_termtype2`, `_nc_comment_end`, `_nc_comment_start`, `_nc_curr_col`, `_nc_curr_file_pos`, `_nc_curr_line`, `_nc_curr_token`, `_nc_disable_period`, `_nc_globals`, `_nc_head`, `_nc_nulls_sent`, `_nc_oldnums`, `_nc_prescreen`, `_nc_screen_chain`, `_nc_start_line`, `_nc_strict_bsd`, `_nc_suppress_warnings`, `_nc_syntax`, `_nc_tail`, `_nc_tinfo_fkeys`, `_nc_tparm_err`, `_nc_tracing`, `_nc_user_definable`, `_nc_wacs`.

Internal data symbols missing from menuw: `_nc_Default_Item`, `_nc_Default_Menu`.
Internal data symbols missing from formw: `_nc_Default_Field`, `_nc_Default_FieldType`, `_nc_Default_Form`.
The link failures below confirm the public part: `stdscr`, `curscr`,
`COLS`, `LINES` and `acs_map` are referenced by the upstream tests and are
not exported.

## Upstream test programs

Modules, libraries and the input fed per program are in the table; link
profiles mirror the upstream Makefile.
`compile`/`link`/`run` are OK/exit-status; `-` means the stage was not reached.

| program | modules | libs | input | compile | link | run | category | named cause |
|---------|---------|------|-------|---------|------|-----|----------|-------------|
| test_addchstr | - | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: COLS, LINES, _nc_doalloc, acs_map, stdscr, unctrl |
| test_addstr | - | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: COLS, LINES, acs_map, stdscr |
| test_addwstr | - | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: COLS, LINES, acs_map, stdscr |
| test_add_wchstr | - | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: COLS, LINES, _nc_doalloc, acs_map, stdscr, unctrl |
| test_delwin | - | ncursesw | \n x10 | OK | FAIL | - | link error | undefined: COLS, LINES, stdscr |
| test_instr | - | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: COLS, LINES, stdscr |
| test_inwstr | - | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: COLS, LINES, stdscr |
| test_opaque | - | ncursesw | q | OK | OK | 1 | runtime | exit 1 (reference: same) |
| test_termattrs | - | ncursesw | - | OK | FAIL | - | link error | undefined: setupterm |
| test_getstr | popup_msg.c | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: COLS, LINES, curscr, stdscr |
| test_get_wstr | popup_msg.c | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: COLS, LINES, curscr, stdscr |
| test_unget_wch | - | ncursesw | a, b, ESC | OK | FAIL | - | link error | undefined: stdscr |
| test_arrays | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: boolfnames, exit_terminfo, numfnames, strfnames |
| test_sgr | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: exit_terminfo |
| test_tparm | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: exit_terminfo, tputs |
| test_vid_puts | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: cursor_normal, exit_attribute_mode, exit_terminfo, orig_colors, orig_pair, tputs |
| test_vidputs | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: cursor_normal, exit_attribute_mode, exit_terminfo, orig_colors, orig_pair, tputs |
| test_mouse | - | ncursesw | q | FAIL | - | - | compile error | undeclared: BRKINT, CSIZE, ECHO, ECHONL, ICANON, ICRNL, IEXTEN, IGNBRK, IGNCR, INLCR, ISIG, ISTRIP, IXON, OPOST, PARENB, PARMRK, struct termios, tcgetattr |
| color_set | - | ncursesw | - | OK | FAIL | - | link error | undefined: stdscr |
| firstlast | - | formw, menuw, panelw, ncursesw | q | OK | FAIL | - | link error | undefined: stdscr |
| demo_menus | - | formw, menuw, panelw, ncursesw | q | OK | FAIL | - | link error | undefined: COLS, LINES, stdscr |
| demo_panels | - | formw, menuw, panelw, ncursesw | q | OK | FAIL | - | link error | undefined: COLS, LINES, curscr, stdscr |
| demo_forms | edit_field.c, popup_msg.c | formw, menuw, panelw, ncursesw | q | OK | FAIL | - | link error | undefined: COLS, _nc_doalloc, curscr, stdscr |
| chgat | popup_msg.c | ncursesw | q | OK | FAIL | - | link error | undefined: curscr, stdscr |
| movewindow | popup_msg.c | ncursesw | q | OK | FAIL | - | link error | undefined: COLS, LINES, _nc_doalloc, acs_map, curscr, stdscr |

Totals: 25 selected, 0 pass, 6 compile errors, 18 link errors, 1 runtime
exit (identical to the upstream reference), 0 timeouts.

### Compile errors (6)

All are missing declarations in zcurses' installed headers.

| program | missing names | first upstream error |
|---------|---------------|----------------------|
| test_arrays | `boolfnames`, `numfnames`, `strfnames`, `exit_terminfo` | `test_arrays.c:79:27: error: use of undeclared identifier 'boolfnames'` |
| test_sgr | `exit_terminfo` | `test_sgr.c:327:5: error: call to undeclared function 'exit_terminfo'` |
| test_tparm | `tputs`, `exit_terminfo` | `test_tparm.c:50:5: error: call to undeclared function 'exit_terminfo'` |
| test_vid_puts | `tputs`, `exit_terminfo`, `cursor_normal`, `exit_attribute_mode`, `orig_colors`, `orig_pair` | `test_vid_puts.c:57:2: error: call to undeclared function 'tputs'` |
| test_vidputs | `tputs`, `exit_terminfo`, `cursor_normal`, `exit_attribute_mode`, `orig_colors`, `orig_pair` | `test_vidputs.c:57:2: error: call to undeclared function 'tputs'` |
| test_mouse | `struct termios` and its macros (`BRKINT`, `CSIZE`, `ECHO`, `ECHONL`, `ICANON`, `ICRNL`, `IEXTEN`, `IGNBRK`, `IGNCR`, `INLCR`, `ISIG`, `ISTRIP`, `IXON`, `OPOST`, `PARENB`, `PARMRK`, `tcgetattr`) | `test_mouse.c:41:20: error: variable has incomplete type 'struct termios'` |

`test_mouse` fails because zcurses' generated `term.h` does not include
`<termios.h>`; upstream `term.h` does when `HAVE_TERMIOS_H` is set (it is 1 in
the upstream `ncurses_cfg.h` used here).

### Link errors (18)

Undefined symbols, by number of programs that reference them:

| undefined symbol | kind | programs |
|------------------|------|---------:|
| `stdscr` | data | 17 |
| `COLS` | data | 13 |
| `LINES` | data | 12 |
| `curscr` | data | 6 |
| `acs_map` | data | 5 |
| `_nc_doalloc` | function | 4 |
| `unctrl` | function | 2 |
| `setupterm` | function | 1 |

Example: `test_delwin` links with
`ld: Undefined symbols for architecture arm64: "_COLS", referenced from: _main ... "_LINES" ... "_stdscr" ...`.
`test_termattrs` fails only on `setupterm`; `test_unget_wch`, `color_set` and
`firstlast` fail only on `stdscr`.

### Runtime (1)

`test_opaque` exits 1 with:

```
This program requires the ncurses library
```

The same program built in the upstream tree (`build-wide/test/test_opaque`)
exits 1 with the same output under the same pty settings. Its `#if` guard
requires `NCURSES_OPAQUE`, which is 0 in both the upstream and zcurses
`curses.h`, so both compile the fallback `main`. This is not a zcurses parity
gap; it is recorded as a runtime exit because the program ran.

### Timeouts

None.

## Smoke controls (`tools/smoke`)

All 19 programs compile and link against the staged libraries (DEFAULT
profile). Inputs: `input.c` gets the `xterm` up-arrow sequence (`1b5b41`),
`wide.c` gets UTF-8 for U+6F22 (`e6bca2`), `smoke.c` gets `q`; the rest get no
input. Exit statuses: color=0, extcolor=0, form=0, form2=0, input=0, lifecycle=0, menu=0, menu2=0, misc=0, misc2=0, panel=0, ripoff=0, slk=0, smoke=1, terminfoqc=0, termstate=0, wide=0, wideins=0, windows=0.

18 exit 0. The one non-zero exit is `smoke.c`: it asserts that
every call reaches a stub, which was true when it was written; libncursesw now
exports 432 implemented symbols and 0 stubs, so 18 of its 20 checks "fail" by
construction:

```
stub smoke: 20 checks, 18 failures
```

This is a stale control, not a library regression.

## Non-fatal environment notes

- The linker prints a deployment-target warning for every link, e.g.
  `ld: warning: building for macOS-27.3, but linking with dylib '@rpath/libncursesw.6.dylib' which was built for newer version 27.4`.
  These are warnings; every recorded link failure is due to undefined
  symbols.
- Runs used `TERM=xterm-256color` and a 24x80 pty.

## Reproducing

```sh
# 1. stage
zig build --prefix <scratch>/stage
# 2. symbol completeness
python3 tools/symbol_diff.py --lib <scratch>/stage/lib/libncursesw.6.4.0.dylib --list all
python3 tools/symbol_diff.py --lib <scratch>/stage/lib/libpanelw.6.4.0.dylib \
    --baseline tools/baseline/libpanelw6-homebrew-macos-arm64.txt --no-stubs --list all
# (same for menuw and formw with their baselines)
# 3. compile/link/run one program (example: test_addstr)
cc -O1 -g -DHAVE_CONFIG_H -D_DARWIN_C_SOURCE -DNDEBUG \
   -I<scratch>/stage/include -I/Users/priyanshu/git/ncurses/build-wide/include \
   -I/Users/priyanshu/git/ncurses/include -I/Users/priyanshu/git/ncurses/test \
   -c /Users/priyanshu/git/ncurses/test/test_addstr.c -o test_addstr.o
cc test_addstr.o -L<scratch>/stage/lib -Wl,-rpath,<scratch>/stage/lib \
   -lncursesw -lutil -o test_addstr
python3 ptyrun.py --timeout 10 --log test_addstr.log \
   --input-hex 6162630a,1b -- ./test_addstr
```

## Appendix: full function-symbol missing list for libncursesw

<details>
<summary>348 names (18 public, 127 _sp, 203 _nc_* internal)</summary>

```
_nc_access
_nc_add_to_try
_nc_align_termtype
_nc_basename
_nc_baudrate
_nc_build_wch
_nc_capcmp
_nc_captoinfo
_nc_change_pair
_nc_copy_entry
_nc_copy_pairs
_nc_copy_termtype
_nc_copy_termtype2
_nc_curscr_of
_nc_do_color
_nc_do_color_sp
_nc_doalloc
_nc_entry_match
_nc_env_access
_nc_err_abort
_nc_expand_try
_nc_expanded
_nc_export_termtype2
_nc_fallback
_nc_fallback2
_nc_find_entry
_nc_find_type_entry
_nc_find_user_entry
_nc_first_db
_nc_first_name
_nc_flush
_nc_flush_sp
_nc_format_slks
_nc_free_and_exit
_nc_free_and_exit_sp
_nc_free_entries
_nc_free_entry
_nc_free_ordered_pairs
_nc_free_termtype
_nc_free_termtype1
_nc_free_termtype2
_nc_free_tparm
_nc_freeall
_nc_freewin
_nc_get_alias_table
_nc_get_hash_info
_nc_get_hash_table
_nc_get_hash_user
_nc_get_locale
_nc_get_screensize
_nc_get_source
_nc_get_table
_nc_get_token
_nc_get_tty_mode
_nc_get_tty_mode_sp
_nc_get_type
_nc_get_userdefs_table
_nc_getenv_num
_nc_handle_sigwinch
_nc_has_mouse
_nc_hash_map
_nc_hash_map_sp
_nc_hashed_db
_nc_home_terminfo
_nc_infotocap
_nc_init_acs
_nc_init_acs_sp
_nc_init_color
_nc_init_entry
_nc_init_keytry
_nc_init_pair
_nc_init_termtype
_nc_init_wacs
_nc_insert_ch
_nc_insert_wch
_nc_is_abs_path
_nc_is_charable
_nc_is_dir_path
_nc_is_file_path
_nc_is_path_found
_nc_keep_tic_dir
_nc_keypad
_nc_last_db
_nc_leaks_tinfo
_nc_locale_breaks_acs
_nc_make_oldhash
_nc_make_oldhash_sp
_nc_makenew_sp
_nc_merge_entry
_nc_msec_cost
_nc_msec_cost_sp
_nc_mvcur
_nc_mvcur_init
_nc_mvcur_init_sp
_nc_mvcur_resume
_nc_mvcur_resume_sp
_nc_mvcur_sp
_nc_mvcur_wrap
_nc_mvcur_wrap_sp
_nc_name_match
_nc_newscr_of
_nc_next_db
_nc_ospeed
_nc_outc_wrapper
_nc_outch
_nc_outch_sp
_nc_pair_content
_nc_panelhook
_nc_panelhook_sp
_nc_panic_mode
_nc_parse_entry
_nc_pathlast
_nc_printf_string
_nc_printf_string_sp
_nc_push_token
_nc_putchar
_nc_putchar_sp
_nc_putp
_nc_putp_flush_sp
_nc_putp_sp
_nc_read_entry
_nc_read_entry2
_nc_read_entry_source
_nc_read_file_entry
_nc_read_termcap
_nc_read_termtype
_nc_remove_key
_nc_remove_string
_nc_render
_nc_reserve_pairs
_nc_reset_color_pair
_nc_reset_colors
_nc_reset_colors_sp
_nc_reset_input
_nc_reset_tparm
_nc_resolve_uses2
_nc_ripoffline
_nc_ripoffline_sp
_nc_rootname
_nc_safe_strcat
_nc_safe_strcpy
_nc_save_str
_nc_screen_init
_nc_screen_init_sp
_nc_screen_of
_nc_screen_resume
_nc_screen_resume_sp
_nc_screen_wrap
_nc_screen_wrap_sp
_nc_scroll_oldhash
_nc_scroll_oldhash_sp
_nc_scroll_optimize
_nc_scroll_optimize_sp
_nc_scroll_window
_nc_scrolln
_nc_scrolln_sp
_nc_set_buffer
_nc_set_buffer_sp
_nc_set_color_pair
_nc_set_no_padding
_nc_set_source
_nc_set_tty_mode
_nc_set_tty_mode_sp
_nc_set_type
_nc_set_writedir
_nc_setenv_num
_nc_setup_tinfo
_nc_setupscreen
_nc_setupscreen_sp
_nc_setupterm
_nc_signal_handler
_nc_slk_initialize
_nc_stdscr_of
_nc_str_copy
_nc_str_init
_nc_str_null
_nc_synchook
_nc_syserr_abort
_nc_tic_dir
_nc_tic_expand
_nc_tic_written
_nc_timed_wait
_nc_tinfo_cmdch
_nc_tiparm
_nc_to_char
_nc_to_widechar
_nc_tparm_analyze
_nc_trans_string
_nc_trim_sgr0
_nc_unicode_locale
_nc_update_screensize
_nc_varargs
_nc_visbuf2
_nc_visbufn
_nc_vsscanf
_nc_waddch_nosync
_nc_warning
_nc_wchstrlen
_nc_wcrtomb
_nc_wgetch
_nc_wrap_entry
_nc_write_entry
_nc_write_object
alloc_pair_sp
assume_default_colors_sp
baudrate_sp
beep_sp
can_change_color_sp
cbreak_sp
color_content_sp
curs_set_sp
def_prog_mode_sp
def_shell_mode_sp
define_key_sp
del_curterm
del_curterm_sp
delay_output_sp
doupdate_sp
echo_sp
endwin_sp
erasechar_sp
erasewchar_sp
exit_terminfo
extended_color_content_sp
extended_pair_content_sp
extended_slk_color_sp
filter_sp
find_pair_sp
flash_sp
flushinp_sp
free_pair_sp
get_escdelay_sp
getmouse_sp
getwin_sp
halfdelay_sp
has_colors_sp
has_ic_sp
has_il_sp
has_key_sp
has_mouse_sp
init_color_sp
init_extended_color_sp
init_extended_pair_sp
init_pair_sp
intrflush_sp
is_cbreak
is_cbreak_sp
is_echo
is_echo_sp
is_nl
is_nl_sp
is_raw
is_raw_sp
is_term_resized_sp
isendwin_sp
key_defined_sp
keybound_sp
keyname_sp
keyok_sp
killchar_sp
killwchar_sp
longname_sp
mcprint_sp
mouseinterval_sp
mousemask_sp
mvcur_sp
napms_sp
newpad_sp
newterm_sp
newwin_sp
nl_sp
nocbreak_sp
noecho_sp
nofilter_sp
nonl_sp
noqiflush_sp
noraw_sp
pair_content_sp
putp_sp
qiflush_sp
raw_sp
reset_color_pairs_sp
reset_prog_mode_sp
reset_shell_mode_sp
resetty_sp
resize_term_sp
resizeterm_sp
restartterm
restartterm_sp
ripoffline_sp
savetty_sp
scr_init_sp
scr_restore_sp
scr_set_sp
set_curterm
set_curterm_sp
set_escdelay_sp
set_tabsize_sp
setupterm
slk_attr_set_sp
slk_attr_sp
slk_attroff_sp
slk_attron_sp
slk_attrset_sp
slk_clear_sp
slk_color_sp
slk_init_sp
slk_label_sp
slk_noutrefresh_sp
slk_refresh_sp
slk_restore_sp
slk_set_sp
slk_touch_sp
start_color_sp
term_attrs_sp
termattrs_sp
termname_sp
tgetent
tgetent_sp
tgetflag
tgetflag_sp
tgetnum
tgetnum_sp
tgetstr
tgetstr_sp
tgoto
tigetflag_sp
tigetnum_sp
tigetstr_sp
tiparm_s
tiscan_s
tputs
tputs_sp
typeahead_sp
unctrl
unctrl_sp
unget_wch_sp
ungetch_sp
ungetmouse_sp
use_default_colors_sp
use_env_sp
use_legacy_coding_sp
use_tioctl_sp
vid_attr_sp
vid_puts_sp
vidattr_sp
vidputs_sp
wunctrl_sp
```

</details>

---

# Second measurement: 2026-12-23, base `8e6ab6b`

Measured on 2026-12-23 against `main` at `8e6ab6b` (branch `audit/parity-rerun`,
worktree `zcurses-wtaudit2`). Toolchain: Zig 0.17.1, Apple `cc` (clang), macOS
arm64. The goal is measurement, not repair: no library bug found here is fixed
in this branch.

## Method

Identical to the first audit above: the same upstream tree
(`/Users/priyanshu/git/ncurses` at `87c2c84`, wide build in `build-wide/`), the
same 25 programs, the same compile template and link profiles, and the same
`ptyrun.py` harness (24x80 winsize, `TERM=xterm-256color`, 10 s timeout, 15 s
for `test_delwin`, hex input chunks fed 0.25 s apart). The staged prefix is
built from this worktree at `8e6ab6b` with `zig build --prefix <scratch>/stage`.

Two additions, neither changing the zcurses build or its inputs:

- The upstream reference binaries (`build-wide/test/<name>`) were run under
  the same harness with the same inputs and timeouts, so run-stage outcomes can
  be attributed (the first audit did this for `test_opaque` only). The
  reference build was configured with `TERMINFO` pointing at a database without
  `xterm-256color`, so its runs used `TERMINFO=/usr/share/terminfo`; the
  zcurses binaries resolved the terminal database without an override.
- A pass is a program that ran under the harness and exited 0. Exits and
  timeouts identical to the reference are recorded as such, not as parity gaps.

## Function-symbol completeness (8e6ab6b)

`python3 tools/symbol_diff.py --lib <staged lib> --baseline tools/baseline/<lib>-... --no-stubs --list all`
(without `--no-stubs` for ncursesw, to count stubs; all four baselines are the
same Homebrew files as the first audit).

| library | baseline | exported | missing | public | _sp | data | _nc_* internal | unexpected |
|---------|---------:|---------:|--------:|-------:|----:|-----:|---------------:|-----------:|
| ncursesw | 780 | 560 | 220 | 0 | 17 | 0 | 203 | 0 |
| panelw | 18 | 18 | 0 | 0 | 0 | 0 | 0 | 0 |
| menuw | 76 | 65 | 11 | 0 | 0 | 0 | 11 | 0 |
| formw | 102 | 76 | 26 | 0 | 0 | 0 | 26 | 0 |

Notes:

- `libncursesw`: 560 implemented symbols, 0 stubs, 0 unexpected exports
  (`result: PASS (0 stubs, 560 implemented, 0 unexpected symbols)`).
- The `data` column is 0 for every library for the same reason as the first
  audit: the baseline files contain function (`T`) symbols only. Data symbols
  are measured separately below.
- `_nc_* internal` for ncursesw still includes 30 names that are also `_sp`
  variants; they are counted as internal, as before.
- The 17 remaining `_sp` names: `del_curterm_sp`, `is_cbreak_sp`,
  `is_echo_sp`, `is_nl_sp`, `is_raw_sp`, `putp_sp`, `restartterm_sp`,
  `set_curterm_sp`, `tgetent_sp`, `tgetflag_sp`, `tgetnum_sp`, `tgetstr_sp`,
  `tigetflag_sp`, `tigetnum_sp`, `tigetstr_sp`, `tputs_sp`, `unctrl_sp`.
- No public (non-`_sp`) function is missing any more.
- menuw missing (all internal, same names as the first audit):
  `_nc_Calculate_Item_Length_and_Width`, `_nc_Calculate_Text_Width`,
  `_nc_Connect_Items`, `_nc_Disconnect_Items`, `_nc_Draw_Menu`,
  `_nc_Link_Items`, `_nc_Match_Next_Character_In_Item_Name`,
  `_nc_New_TopRow_and_CurrentItem`, `_nc_Post_Item`, `_nc_Show_Menu`,
  `_nc_menu_cursor_pos`.
- formw missing (all internal, same names as the first audit):
  `_nc_Copy_Argument`, `_nc_Copy_Type`, `_nc_First_Active_Field`,
  `_nc_Free_Argument`, `_nc_Free_Type`, `_nc_Internal_Validation`,
  `_nc_Make_Argument`, `_nc_Position_Form_Cursor`,
  `_nc_Refresh_Current_Field`, `_nc_Set_Current_Field`, `_nc_Set_Form_Page`,
  `_nc_Synchronize_Attributes`, `_nc_Synchronize_Options`, `_nc_TYPE_ALNUM`,
  `_nc_TYPE_ALPHA`, `_nc_TYPE_ENUM`, `_nc_TYPE_INTEGER`, `_nc_TYPE_IPV4`,
  `_nc_TYPE_NUMERIC`, `_nc_TYPE_REGEXP`, `_nc_Unset_Current_Field`,
  `_nc_Widen_String`, `_nc_form_cursor`, `_nc_generic_fieldtype`,
  `_nc_get_fieldbuffer`, `_nc_set_generic_fieldtype`.
- panelw has no missing symbols.

## Data-symbol completeness (supplementary, 8e6ab6b)

Same direct `nm -g` comparison of non-text global symbols as the first audit
(Mach-O leading underscore stripped, `__dso_handle` and `_mh_dylib_header`
excluded), system libraries from `/opt/homebrew/opt/ncurses/lib`:

| library | system data | zcurses data | missing public | missing _nc_* internal |
|---------|------------:|-------------:|---------------:|----------------------:|
| ncursesw | 50 | 12 | 14 | 24 |
| panelw | 0 | 0 | 0 | 0 |
| menuw | 2 | 0 | 0 | 2 |
| formw | 10 | 7 | 0 | 3 |

Newly exported data symbols from libncursesw (12): `COLORS`, `COLOR_PAIRS`,
`COLS`, `ESCDELAY`, `LINES`, `TABSIZE`, `acs_map`, `cur_term`, `curscr`,
`newscr`, `stdscr`, `ttytype`. `stdscr`, `COLS`, `LINES`, `curscr` and
`acs_map` are exactly the five blockers named in the first audit's link errors.

Public data symbols still missing from libncursesw (14): `BC`, `PC`, `SP`,
`UP`, `boolcodes`, `boolfnames`, `boolnames`, `numcodes`, `numfnames`,
`numnames`, `ospeed`, `strcodes`, `strfnames`, `strnames`.

Internal data symbols still missing from libncursesw (24, unchanged):
`_nc_check_termtype2`, `_nc_comment_end`, `_nc_comment_start`, `_nc_curr_col`,
`_nc_curr_file_pos`, `_nc_curr_line`, `_nc_curr_token`, `_nc_disable_period`,
`_nc_globals`, `_nc_head`, `_nc_nulls_sent`, `_nc_oldnums`, `_nc_prescreen`,
`_nc_screen_chain`, `_nc_start_line`, `_nc_strict_bsd`,
`_nc_suppress_warnings`, `_nc_syntax`, `_nc_tail`, `_nc_tinfo_fkeys`,
`_nc_tparm_err`, `_nc_tracing`, `_nc_user_definable`, `_nc_wacs`.

Internal data symbols missing from menuw: `_nc_Default_Item`, `_nc_Default_Menu`.
Internal data symbols missing from formw: `_nc_Default_Field`, `_nc_Default_FieldType`, `_nc_Default_Form`.

## Upstream test programs (8e6ab6b)

Modules, libraries and the input fed per program are in the table; link
profiles mirror the upstream Makefile. `compile`/`link`/`run` are OK/exit-status;
`-` means the stage was not reached. Reference outcomes use the same harness.

| program | modules | libs | input | compile | link | run | category | named cause |
|---------|---------|------|-------|---------|------|-----|----------|-------------|
| test_addchstr | - | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: _nc_doalloc |
| test_addstr | - | ncursesw | abc\n, ESC | OK | OK | 0 | pass | - |
| test_addwstr | - | ncursesw | abc\n, ESC | OK | OK | 0 | pass | - |
| test_add_wchstr | - | ncursesw | abc\n, ESC | OK | FAIL | - | link error | undefined: _nc_doalloc |
| test_delwin | - | ncursesw | \n x10 | OK | OK | 0 | pass | - |
| test_instr | - | ncursesw | abc\n, ESC | OK | OK | 1 | runtime | exit 1 (usage; reference: same) |
| test_inwstr | - | ncursesw | abc\n, ESC | OK | OK | 1 | runtime | exit 1 (usage; reference: same) |
| test_opaque | - | ncursesw | q | OK | OK | 1 | runtime | exit 1 (reference: same) |
| test_termattrs | - | ncursesw | - | OK | OK | 0 | pass | - |
| test_getstr | popup_msg.c | ncursesw | abc\n, ESC | OK | OK | 1 | runtime | exit 1 (usage; reference: same) |
| test_get_wstr | popup_msg.c | ncursesw | abc\n, ESC | OK | OK | 1 | runtime | exit 1 (usage; reference: same) |
| test_unget_wch | - | ncursesw | a, b, ESC | OK | OK | 0 | pass | - |
| test_arrays | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: boolfnames, exit_terminfo, numfnames, strfnames |
| test_sgr | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: exit_terminfo |
| test_tparm | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: exit_terminfo, tputs |
| test_vid_puts | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: cursor_normal, exit_attribute_mode, exit_terminfo, orig_colors, orig_pair, tputs |
| test_vidputs | - | ncursesw (tinfo) | - | FAIL | - | - | compile error | undeclared: cursor_normal, exit_attribute_mode, exit_terminfo, orig_colors, orig_pair, tputs |
| test_mouse | - | ncursesw | q | FAIL | - | - | compile error | incomplete: struct termios; undeclared: tcgetattr and termios macros |
| color_set | - | ncursesw | - | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| firstlast | - | formw, menuw, panelw, ncursesw | q | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| demo_menus | - | formw, menuw, panelw, ncursesw | q | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| demo_panels | - | formw, menuw, panelw, ncursesw | q | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| demo_forms | edit_field.c, popup_msg.c | formw, menuw, panelw, ncursesw | q | OK | FAIL | - | link error | undefined: _nc_doalloc |
| chgat | popup_msg.c | ncursesw | q | OK | OK | 0 | pass | - |
| movewindow | popup_msg.c | ncursesw | q | OK | FAIL | - | link error | undefined: _nc_doalloc |

Totals: 25 selected, 6 pass, 6 compile errors, 4 link errors, 5 runtime exits
(all identical to the upstream reference), 4 timeouts (all identical to the
upstream reference).

### Compile errors (6)

Still missing declarations in zcurses' installed headers.

| program | missing names | first upstream error |
|---------|---------------|----------------------|
| test_arrays | `boolfnames`, `numfnames`, `strfnames`, `exit_terminfo` | `test_arrays.c:79:27: error: use of undeclared identifier 'boolfnames'` |
| test_sgr | `exit_terminfo` | `test_sgr.c:327:5: error: call to undeclared function 'exit_terminfo'` |
| test_tparm | `exit_terminfo`, `tputs` | `test_tparm.c:50:5: error: call to undeclared function 'exit_terminfo'` |
| test_vid_puts | `cursor_normal`, `exit_attribute_mode`, `exit_terminfo`, `orig_colors`, `orig_pair`, `tputs` | `test_vid_puts.c:57:2: error: call to undeclared function 'tputs'` |
| test_vidputs | `cursor_normal`, `exit_attribute_mode`, `exit_terminfo`, `orig_colors`, `orig_pair`, `tputs` | `test_vidputs.c:57:2: error: call to undeclared function 'tputs'` |
| test_mouse | `struct termios` and its macros (`BRKINT`, `CSIZE`, `ECHO`, `ECHONL`, `ICANON`, `ICRNL`, `IEXTEN`, `IGNBRK`, `IGNCR`, `INLCR`, `ISIG`, `ISTRIP`, `IXON`, `OPOST`, `PARENB`, `PARMRK`), `tcgetattr` | `test_mouse.c:41:20: error: variable has incomplete type 'struct termios'` |

`exit_terminfo` is now exported by the library (see the function table) but is
still not declared in the installed headers, so the five terminfo tests above
still fail to compile. `test_mouse` still fails because zcurses' generated
`term.h` does not include `<termios.h>`.

### Link errors (4)

| undefined symbol | kind | programs |
|------------------|------|---------:|
| `_nc_doalloc` | function | 4 |

Programs: `test_addchstr`, `test_add_wchstr`, `demo_forms`, `movewindow`.
`_nc_doalloc` is still absent from the staged libncursesw, as expected until a
parallel slice lands. No other symbol is undefined in any link: `stdscr`,
`COLS`, `LINES`, `curscr`, `acs_map`, `unctrl` and `setupterm` no longer appear
in any link line.

### Runtime exits (5)

| program | run | reference | output |
|---------|----:|----------:|--------|
| test_instr | 1 | 1 | usage text (`Usage: test_instr [options] [file1 [...]]`) |
| test_inwstr | 1 | 1 | usage text |
| test_opaque | 1 | 1 | `This program requires the ncurses library` |
| test_getstr | 1 | 1 | usage text |
| test_get_wstr | 1 | 1 | usage text |

Every exit matches the upstream reference under the same harness. The four
usage exits happen because these programs expect a file argument, not the pty
input; `test_opaque` exits 1 in both builds because `NCURSES_OPAQUE` is 0 in
each `curses.h`, so both compile the fallback `main` (same finding as the first
audit).

### Timeouts (4)

| program | timeout | reference | cause |
|---------|--------:|----------:|-------|
| color_set | 10 s | TIMEOUT | waits for a key; no input configured |
| firstlast | 10 s | TIMEOUT | form demo keeps waiting after `q` |
| demo_menus | 10 s | TIMEOUT | menu demo keeps waiting after `q` |
| demo_panels | 10 s | TIMEOUT | panel demo keeps waiting after `q` |

All four also time out in the upstream reference binaries with the same inputs,
so these are interactive waits, not zcurses-specific hangs.

### Delta versus the first audit (2629ada → 8e6ab6b)

| measure | 2629ada (first) | 8e6ab6b (this) | delta |
|---------|----------------:|---------------:|------:|
| ncursesw exported functions | 432 | 560 | +128 |
| ncursesw missing functions | 348 | 220 | -128 |
| ... missing public (non-`_sp`) | 18 | 0 | -18 |
| ... missing `_sp` | 127 | 17 | -110 |
| ... missing `_nc_* internal` | 203 | 203 | 0 |
| ncursesw unexpected exports | 0 | 0 | 0 |
| ncursesw exported data symbols | 0 | 12 | +12 |
| ncursesw missing public data | 26 | 14 | -12 |
| ncursesw missing internal data | 24 | 24 | 0 |
| panelw / menuw / formw missing functions | 0 / 11 / 26 | 0 / 11 / 26 | 0 |
| pass (run exit 0) | 0 | 6 | +6 |
| compile errors | 6 | 6 | 0 |
| link errors | 18 | 4 | -14 |
| runtime exits | 1 | 5 | +4 |
| timeouts | 0 | 4 | +4 |

The 128 fixed function symbols are exactly the 18 public and 110 `_sp` names;
no `_nc_*` internal name was added, and the current missing set is a strict
subset of the first audit's (0 newly missing). The 14 programs that moved from
link error to run: `test_addstr`, `test_addwstr`, `test_delwin`, `test_instr`,
`test_inwstr`, `test_termattrs`, `test_getstr`, `test_get_wstr`,
`test_unget_wch`, `color_set`, `firstlast`, `demo_menus`, `demo_panels`,
`chgat`.

## Reproducing (8e6ab6b)

Same commands as the first audit, with the stage built from this worktree:

```sh
# 1. stage
zig build --prefix <scratch>/stage
# 2. symbol completeness
python3 tools/symbol_diff.py --lib <scratch>/stage/lib/libncursesw.6.4.0.dylib \
    --baseline tools/baseline/libncursesw6-homebrew-macos-arm64.txt --no-stubs --list all
# (panelw, menuw and formw with their baselines and --no-stubs, as above)
# 3. compile/link/run one program (example: test_addstr)
cc -O1 -g -DHAVE_CONFIG_H -D_DARWIN_C_SOURCE -DNDEBUG -DDATA_DIR="/usr/share/terminfo" \
   -I<scratch>/stage/include -I/Users/priyanshu/git/ncurses/build-wide/include \
   -I/Users/priyanshu/git/ncurses/include -I/Users/priyanshu/git/ncurses/test \
   -c /Users/priyanshu/git/ncurses/test/test_addstr.c -o test_addstr.o
cc test_addstr.o -L<scratch>/stage/lib -Wl,-rpath,<scratch>/stage/lib \
   -lncursesw -lutil -o test_addstr
python3 ptyrun.py --timeout 10 --log test_addstr.log \
   --input-hex 6162630a,1b -- ./test_addstr
```

---

# Third measurement: 2026-12-23, base `091fe55`

Measured on 2026-12-23 against `main` at `091fe55` (branch `audit/parity-rerun3`,
worktree `zcurses-wtaudit3`). Toolchain: Zig 0.17.1, Apple `cc` (clang), macOS
arm64. The goal is measurement, not repair: no library bug found here is fixed
in this branch.

## Method

Identical to the second audit above: the same upstream tree
(`/Users/priyanshu/git/ncurses` at `87c2c84`, wide build in `build-wide/`), the
same 25 programs, the same compile template, link profiles, per-program inputs
and timeouts, and the same `ptyrun.py` harness (24x80 winsize,
`TERM=xterm-256color`, 10 s timeout, 15 s for `test_delwin`, hex input chunks
fed 0.25 s apart). The staged prefix is built from this worktree at `091fe55`
with `zig build --prefix <scratch>/stage`.

Reference attribution is the second audit's method, extended to all 25
programs because all 25 now produce a binary: the upstream-built
`build-wide/test/<name>` was run under the same harness with the same inputs
and timeouts, with `TERMINFO=/usr/share/terminfo` as before. A pass is a
program that ran under the harness and exited 0; exits and timeouts identical
to the reference are recorded as such, not as parity gaps.

## Function-symbol completeness (091fe55)

`python3 tools/symbol_diff.py --lib <staged lib> --baseline tools/baseline/<lib>-...txt --list all`
(with `--no-stubs` for panelw, menuw and formw; ncursesw keeps stub counting).

| library | baseline | exported | missing | public | _sp | data | _nc_* internal | unexpected |
|---------|---------:|---------:|--------:|-------:|----:|-----:|---------------:|-----------:|
| ncursesw | 780 | 578 | 202 | 0 | 0 | 0 | 202 | 0 |
| panelw | 18 | 18 | 0 | 0 | 0 | 0 | 0 | 0 |
| menuw | 76 | 65 | 11 | 0 | 0 | 0 | 11 | 0 |
| formw | 102 | 76 | 26 | 0 | 0 | 0 | 26 | 0 |

Notes:

- `libncursesw`: 578 implemented symbols, 0 stubs, 0 unexpected exports
  (`result: PASS (0 stubs, 578 implemented, 0 unexpected symbols)`).
- No public (non-`_sp`) function and no `_sp` function is missing any more.
  All 202 missing names are `_nc_*` internals. `_nc_doalloc`, the only
  remaining link blocker in the second audit, is now exported and is no
  longer in the missing list.
- The `data` column is 0 for every library for the same reason as the earlier
  audits: the baseline files contain function (`T`) symbols only. Data symbols
  are measured separately below.
- `_nc_* internal` for ncursesw still counts `_sp`-named internals (e.g.
  `_nc_do_color_sp`) as internal, as before.
- menuw and formw still miss the same all-internal names as the earlier
  audits (11 and 26); panelw has no missing symbols.

## Data-symbol completeness (supplementary, 091fe55)

Same direct `nm -g` comparison of non-text global symbols as the earlier
audits (Mach-O leading underscore stripped, `__dso_handle` and
`_mh_dylib_header` excluded), system libraries from `/opt/homebrew/opt/ncurses/lib`:

| library | system data | zcurses data | missing public | missing _nc_* internal |
|---------|------------:|-------------:|---------------:|----------------------:|
| ncursesw | 50 | 523 | 0 | 24 |
| panelw | 0 | 0 | 0 | 0 |
| menuw | 2 | 0 | 0 | 2 |
| formw | 10 | 7 | 0 | 3 |

Public data symbols missing from libncursesw: none. The 14 names missed in
the second audit (`BC`, `PC`, `SP`, `UP`, `boolcodes`, `boolfnames`,
`boolnames`, `numcodes`, `numfnames`, `numnames`, `ospeed`, `strcodes`,
`strfnames`, `strnames`) are now exported, along with the terminfo capability
variables and name tables. `zcurses data` (523) counts every defined non-text
global in the staged dylib, so it is much larger than the system library's 50.

Internal data symbols still missing from libncursesw (24, unchanged):
`_nc_check_termtype2`, `_nc_comment_end`, `_nc_comment_start`, `_nc_curr_col`,
`_nc_curr_file_pos`, `_nc_curr_line`, `_nc_curr_token`, `_nc_disable_period`,
`_nc_globals`, `_nc_head`, `_nc_nulls_sent`, `_nc_oldnums`, `_nc_prescreen`,
`_nc_screen_chain`, `_nc_start_line`, `_nc_strict_bsd`,
`_nc_suppress_warnings`, `_nc_syntax`, `_nc_tail`, `_nc_tinfo_fkeys`,
`_nc_tparm_err`, `_nc_tracing`, `_nc_user_definable`, `_nc_wacs`.

Internal data symbols missing from menuw: `_nc_Default_Item`, `_nc_Default_Menu`.
Internal data symbols missing from formw: `_nc_Default_Field`, `_nc_Default_FieldType`, `_nc_Default_Form`.

## Upstream test programs (091fe55)

Modules, libraries and the input fed per program are in the table; link
profiles mirror the upstream Makefile. `compile`/`link`/`run` are OK/exit-status;
`-` means the stage was not reached. Reference outcomes use the same harness.

| program | modules | libs | input | compile | link | run | category | named cause |
|---------|---------|------|-------|---------|------|-----|----------|-------------|
| test_addchstr | - | ncursesw | abc\n, ESC | OK | OK | 0 | pass | - |
| test_addstr | - | ncursesw | abc\n, ESC | OK | OK | 0 | pass | - |
| test_addwstr | - | ncursesw | abc\n, ESC | OK | OK | 0 | pass | - |
| test_add_wchstr | - | ncursesw | abc\n, ESC | OK | OK | 0 | pass | - |
| test_delwin | - | ncursesw | \n x10 | OK | OK | 0 | pass | - |
| test_instr | - | ncursesw | abc\n, ESC | OK | OK | 1 | runtime | exit 1 (usage; reference: same) |
| test_inwstr | - | ncursesw | abc\n, ESC | OK | OK | 1 | runtime | exit 1 (usage; reference: same) |
| test_opaque | - | ncursesw | q | OK | OK | 1 | runtime | exit 1 (reference: same) |
| test_termattrs | - | ncursesw | - | OK | OK | 0 | pass | - |
| test_getstr | popup_msg.c | ncursesw | abc\n, ESC | OK | OK | 1 | runtime | exit 1 (usage; reference: same) |
| test_get_wstr | popup_msg.c | ncursesw | abc\n, ESC | OK | OK | 1 | runtime | exit 1 (usage; reference: same) |
| test_unget_wch | - | ncursesw | a, b, ESC | OK | OK | 0 | pass | - |
| test_arrays | - | ncursesw (tinfo) | - | OK | OK | 0 | pass | - |
| test_sgr | - | ncursesw (tinfo) | - | OK | OK | 0 | pass | - |
| test_tparm | - | ncursesw (tinfo) | - | OK | OK | 0 | pass | - |
| test_vid_puts | - | ncursesw (tinfo) | - | OK | OK | 0 | pass | - |
| test_vidputs | - | ncursesw (tinfo) | - | OK | OK | 0 | pass | - |
| test_mouse | - | ncursesw | q | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| color_set | - | ncursesw | - | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| firstlast | - | formw, menuw, panelw, ncursesw | q | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| demo_menus | - | formw, menuw, panelw, ncursesw | q | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| demo_panels | - | formw, menuw, panelw, ncursesw | q | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| demo_forms | edit_field.c, popup_msg.c | formw, menuw, panelw, ncursesw | q | OK | OK | TIMEOUT | timeout | interactive wait (reference: same) |
| chgat | popup_msg.c | ncursesw | q | OK | OK | 0 | pass | - |
| movewindow | popup_msg.c | ncursesw | q | OK | OK | 0 | pass | - |

Totals: 25 selected, 14 pass, 0 compile errors, 0 link errors, 5 runtime exits
(all identical to the upstream reference), 6 timeouts (all identical to the
upstream reference). Every program's outcome matches its reference binary.

### Runtime exits (5)

| program | run | reference | output |
|---------|----:|----------:|--------|
| test_instr | 1 | 1 | usage text (`Usage: test_instr [options] [file1 [...]]`) |
| test_inwstr | 1 | 1 | usage text |
| test_opaque | 1 | 1 | `This program requires the ncurses library` |
| test_getstr | 1 | 1 | usage text |
| test_get_wstr | 1 | 1 | usage text |

Every exit matches the upstream reference under the same harness. The four
usage exits happen because these programs expect a file argument, not the pty
input; `test_opaque` exits 1 in both builds because `NCURSES_OPAQUE` is 0 in
each `curses.h` (same finding as the earlier audits).

### Timeouts (6)

| program | timeout | reference | cause |
|---------|--------:|----------:|-------|
| test_mouse | 10 s | TIMEOUT | waits for input the `q` chunk does not satisfy; no mouse events on the pty |
| color_set | 10 s | TIMEOUT | waits for a key; no input configured |
| firstlast | 10 s | TIMEOUT | form demo keeps waiting after `q` |
| demo_menus | 10 s | TIMEOUT | menu demo keeps waiting after `q` |
| demo_panels | 10 s | TIMEOUT | panel demo keeps waiting after `q` |
| demo_forms | 10 s | TIMEOUT | form demo keeps waiting after `q` |

All six also time out in the upstream reference binaries with the same inputs,
so these are interactive waits, not zcurses-specific hangs. `test_mouse` and
`demo_forms` are newly runnable and newly observed to time out like their
references.

### Delta versus the second audit (8e6ab6b → 091fe55)

| measure | 8e6ab6b (second) | 091fe55 (this) | delta |
|---------|----------------:|---------------:|------:|
| ncursesw exported functions | 560 | 578 | +18 |
| ncursesw missing functions | 220 | 202 | -18 |
| ... missing public (non-`_sp`) | 0 | 0 | 0 |
| ... missing `_sp` | 17 | 0 | -17 |
| ... missing `_nc_* internal` | 203 | 202 | -1 |
| ncursesw unexpected exports | 0 | 0 | 0 |
| ncursesw exported data symbols | 12 | 523 | +511 |
| ncursesw missing public data | 14 | 0 | -14 |
| ncursesw missing internal data | 24 | 24 | 0 |
| panelw / menuw / formw missing functions | 0 / 11 / 26 | 0 / 11 / 26 | 0 |
| pass (run exit 0) | 6 | 14 | +8 |
| compile errors | 6 | 0 | -6 |
| link errors | 4 | 0 | -4 |
| runtime exits | 5 | 5 | 0 |
| timeouts | 4 | 6 | +2 |

The 18 fixed function symbols are the 17 `_sp` names and `_nc_doalloc`; no
public name was missing at either measurement. The 8 new passes are
`test_addchstr`, `test_add_wchstr`, `test_arrays`, `test_sgr`, `test_tparm`,
`test_vid_puts`, `test_vidputs` and `movewindow`. The 6 former compile errors
all build now that `term.h` declares the terminfo API and capability variables
and includes `<termios.h>`; the 4 former link errors all resolve now that
`_nc_doalloc` is exported. The two extra timeouts are `test_mouse` and
`demo_forms`, which previously stopped at compile/link and now reach the run
stage with the same interactive wait as their reference binaries.

## Reproducing (091fe55)

Same commands as the earlier audits, with the stage and scratch in a third
directory:

```sh
# 1. stage
zig build --prefix <scratch>/stage
# 2. symbol completeness
python3 tools/symbol_diff.py --lib <scratch>/stage/lib/libncursesw.6.4.0.dylib \
    --baseline tools/baseline/libncursesw6-homebrew-macos-arm64.txt --list all
# (panelw, menuw and formw with their baselines and --no-stubs, as above)
# 3. compile/link/run one program (example: test_addstr)
cc -O1 -g -DHAVE_CONFIG_H -D_DARWIN_C_SOURCE -DNDEBUG -DDATA_DIR="/usr/share/terminfo" \
   -I<scratch>/stage/include -I/Users/priyanshu/git/ncurses/build-wide/include \
   -I/Users/priyanshu/git/ncurses/include -I/Users/priyanshu/git/ncurses/test \
   -c /Users/priyanshu/git/ncurses/test/test_addstr.c -o test_addstr.o
cc test_addstr.o -L<scratch>/stage/lib -Wl,-rpath,<scratch>/stage/lib \
   -lncursesw -lutil -o test_addstr
python3 ptyrun.py --timeout 10 --log test_addstr.log \
   --input-hex 6162630a,1b -- ./test_addstr
```

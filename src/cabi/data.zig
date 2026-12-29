//! C ABI data symbols: the public variables include/curses.h declares.
//!
//! The staged header is the non-reentrant flavor (`NCURSES_REENTRANT` is 0),
//! so it declares plain data symbols (`extern NCURSES_EXPORT_VAR(WINDOW *)
//! stdscr;`, `extern NCURSES_EXPORT_VAR(int) LINES;`, ...) instead of the
//! wrapped `_nc_*` accessor functions a reentrant build would use. The
//! `NCURSES_SP_FUNCS` declarations are visible, but the header resets
//! `NCURSES_SP_FUNCS` to 0 before any macro reads it, so nothing compiled
//! against it references `_nc_stdscr`-style accessors. This module exports
//! the variables themselves.
//!
//! `publish` refreshes the exports from the current SCREEN: the stdscr,
//! curscr and newscr window pointers, LINES and COLS, TABSIZE, COLORS and
//! COLOR_PAIRS, ttytype and cur_term, then calls `publishTerm` for the
//! terminfo capability variables and termcap globals. src/cabi/lifecycle.zig
//! calls it from initscr, newterm, set_term and delscreen. resizeterm() lives
//! in src/cabi/misc.zig, outside this change, so LINES and COLS are not
//! republished after a resize yet.
//!
//! Data symbols are outside the function stub generator: tools/gen_cabi.py
//! only scans `NCURSES_EXPORT(...) name(` declarations. tools/cabi_implemented.txt
//! is therefore unchanged. tools/symbol_diff.py counts an implemented name
//! only when the manifest entry is also a `T` symbol of the built library,
//! and a data symbol never is. These exports link because
//! src/cabi/lifecycle.zig, already listed in tools/cabi_modules.txt, imports
//! this module.
//!
//! Known gaps against C, all from state that lives outside this module:
//! - ESCDELAY has no per-screen storage in the merged tree, so `publish`
//!   leaves it alone. set_escdelay() keeps a separate private value in
//!   src/cabi/terminfo.zig; direct assignments to the exported ESCDELAY still
//!   work as in C.
//! - TABSIZE mirrors stdscr's per-window tab width, the value addch actually
//!   expands, rather than the global set_tabsize() writes in C.
//! - COLORS and COLOR_PAIRS come from the terminfo entry at screen selection;
//!   C fills them in start_color().
//! - acs_map holds the portable ASCII fallback. The terminfo acs_chars
//!   capability is not consumed because the core has no ACS initialization
//!   yet. _nc_wacs is the static Unicode table instead of C's lazily
//!   allocated, locale-dependent one.
//! - The capability variables mirror the current TERMTYPE at publish time
//!   (setupterm, set_curterm, restartterm and screen selection). They are
//!   snapshots, not aliases: C's macros read cur_term live, so a program that
//!   edits the entry directly sees the change only after the next publish.

const std = @import("std");
const cabi = @import("../cabi.zig");
const fallback = @import("../gen/fallback.zig");
const capnames = @import("../progs/capnames.zig");
const parse = @import("../tinfo/parse.zig");
const termtype = @import("../tinfo/termtype.zig");
const tries = @import("../input/tries.zig");
const cell = @import("../core/cell.zig");
const screen = @import("../core/screen.zig");
const window = @import("../core/window.zig");

const Termtype = termtype.Termtype;

const WINDOW = cabi.WINDOW;
const Screen = screen.Screen;
const Window = window.Window;
const chtype = cabi.chtype;

/// C `stdscr`: the default window of the current screen.
export var stdscr: ?*WINDOW = null;

/// C `curscr`: the window holding what the terminal shows.
export var curscr: ?*WINDOW = null;

/// C `newscr`: the window doupdate builds before writing.
export var newscr: ?*WINDOW = null;

/// C `ttytype`: the terminal's name list, NUL terminated (NAMESIZE bytes).
export var ttytype: [256]u8 = @splat(0);

/// C `COLORS`: the number of colors the terminal supports.
export var COLORS: c_int = 0;

/// C `COLOR_PAIRS`: the number of color pairs the terminal supports.
export var COLOR_PAIRS: c_int = 0;

/// C `COLS`: the current screen's width.
export var COLS: c_int = 0;

/// C `LINES`: the current screen's height.
export var LINES: c_int = 0;

/// C `ESCDELAY`: milliseconds wgetch waits after an ESC.
pub export var ESCDELAY: c_int = 1000;

/// C `TABSIZE`: the tab stop width addch expands.
export var TABSIZE: c_int = 8;

/// C `cur_term`: term.h's TERMINAL pointer. The merged tree has no TERMINAL
/// type, so this is the current SCREEN cast, enough for the non-null checks
/// C code performs through the opaque header type.
export var cur_term: ?*anyopaque = null;

/// C `acs_map`: the alternate character set table, 128 entries indexed by the
/// ACS_* macros.
export var acs_map: [128]chtype = initAcsMap();

/// Identity table with the portable ASCII glyphs for the ACS_* entries, the
/// same stand-in src/core/box.zig uses before a terminal exists.
fn initAcsMap() [128]chtype {
    var map: [128]chtype = undefined;
    for (&map, 0..) |*entry, index| entry.* = @intCast(index);
    map['l'] = '+'; // ACS_ULCORNER
    map['m'] = '+'; // ACS_LLCORNER
    map['k'] = '+'; // ACS_URCORNER
    map['j'] = '+'; // ACS_LRCORNER
    map['t'] = '+'; // ACS_LTEE
    map['u'] = '+'; // ACS_RTEE
    map['v'] = '+'; // ACS_BTEE
    map['w'] = '+'; // ACS_TTEE
    map['q'] = '-'; // ACS_HLINE
    map['x'] = '|'; // ACS_VLINE
    map['n'] = '+'; // ACS_PLUS
    map['o'] = '-'; // ACS_S1
    map['s'] = '_'; // ACS_S9
    map['`'] = '+'; // ACS_DIAMOND
    map['a'] = ':'; // ACS_CKBOARD
    map['f'] = '\''; // ACS_DEGREE
    map['g'] = '#'; // ACS_PLMINUS
    map['~'] = 'o'; // ACS_BULLET
    map['0'] = '#'; // ACS_BLOCK
    map['h'] = '#'; // ACS_BOARD
    map['i'] = '#'; // ACS_LANTERN
    map[','] = '<'; // ACS_LARROW
    map['+'] = '>'; // ACS_RARROW
    map['.'] = 'v'; // ACS_DARROW
    map['-'] = '^'; // ACS_UARROW
    return map;
}

/// C `_nc_wacs`: the wide alternative character set, a `cchar_t *` indexed by
/// the ACS_* codes. C zeroes the pointer and fills it in `_nc_init_wacs()`
/// when a screen is set up. The merged core has no ACS initialization, so the
/// pointer starts at a static table and is never replaced.
export var _nc_wacs: ?*cell.cchar_t = &wacs_map[0];

/// Wide-ACS table with the contents `_nc_init_wacs()` writes in a UTF-8
/// locale: the Unicode equivalent of each code, A_NORMAL, pair 0. Codes the C
/// table does not name stay zero, as its typeCalloc array leaves them.
var wacs_map: [128]cell.cchar_t = initWacsMap();

fn initWacsMap() [128]cell.cchar_t {
    const Entry = struct { code: u8, value: cell.wchar_t };
    const entries = [_]Entry{
        // VT100 symbols
        .{ .code = 'l', .value = 0x250c }, // upper left corner
        .{ .code = 'm', .value = 0x2514 }, // lower left corner
        .{ .code = 'k', .value = 0x2510 }, // upper right corner
        .{ .code = 'j', .value = 0x2518 }, // lower right corner
        .{ .code = 't', .value = 0x251c }, // tee pointing left
        .{ .code = 'u', .value = 0x2524 }, // tee pointing right
        .{ .code = 'v', .value = 0x2534 }, // tee pointing up
        .{ .code = 'w', .value = 0x252c }, // tee pointing down
        .{ .code = 'q', .value = 0x2500 }, // horizontal line
        .{ .code = 'x', .value = 0x2502 }, // vertical line
        .{ .code = 'n', .value = 0x253c }, // large plus or crossover
        .{ .code = 'o', .value = 0x23ba }, // scan line 1
        .{ .code = 's', .value = 0x23bd }, // scan line 9
        .{ .code = '`', .value = 0x25c6 }, // diamond
        .{ .code = 'a', .value = 0x2592 }, // checker board (stipple)
        .{ .code = 'f', .value = 0x00b0 }, // degree symbol
        .{ .code = 'g', .value = 0x00b1 }, // plus/minus
        .{ .code = '~', .value = 0x00b7 }, // bullet
        // Teletype 5410v1 symbols
        .{ .code = ',', .value = 0x2190 }, // arrow pointing left
        .{ .code = '+', .value = 0x2192 }, // arrow pointing right
        .{ .code = '.', .value = 0x2193 }, // arrow pointing down
        .{ .code = '-', .value = 0x2191 }, // arrow pointing up
        .{ .code = 'h', .value = 0x2592 }, // board of squares
        .{ .code = 'i', .value = 0x2603 }, // lantern symbol
        .{ .code = '0', .value = 0x25ae }, // solid square block
        // these defaults were invented for ncurses
        .{ .code = 'p', .value = 0x23bb }, // scan line 3
        .{ .code = 'r', .value = 0x23bc }, // scan line 7
        .{ .code = 'y', .value = 0x2264 }, // less-than-or-equal-to
        .{ .code = 'z', .value = 0x2265 }, // greater-than-or-equal-to
        .{ .code = '{', .value = 0x03c0 }, // greek pi
        .{ .code = '|', .value = 0x2260 }, // not-equal
        .{ .code = '}', .value = 0x00a3 }, // pound-sterling symbol
        // thick-line-drawing
        .{ .code = 'L', .value = 0x250f }, // upper left corner
        .{ .code = 'M', .value = 0x2517 }, // lower left corner
        .{ .code = 'K', .value = 0x2513 }, // upper right corner
        .{ .code = 'J', .value = 0x251b }, // lower right corner
        .{ .code = 'T', .value = 0x2523 }, // tee pointing left
        .{ .code = 'U', .value = 0x252b }, // tee pointing right
        .{ .code = 'V', .value = 0x253b }, // tee pointing up
        .{ .code = 'W', .value = 0x2533 }, // tee pointing down
        .{ .code = 'Q', .value = 0x2501 }, // horizontal line
        .{ .code = 'X', .value = 0x2503 }, // vertical line
        .{ .code = 'N', .value = 0x254b }, // large plus or crossover
        // double-line-drawing
        .{ .code = 'C', .value = 0x2554 }, // upper left corner
        .{ .code = 'D', .value = 0x255a }, // lower left corner
        .{ .code = 'B', .value = 0x2557 }, // upper right corner
        .{ .code = 'A', .value = 0x255d }, // lower right corner
        .{ .code = 'G', .value = 0x2563 }, // tee pointing left
        .{ .code = 'F', .value = 0x2560 }, // tee pointing right
        .{ .code = 'H', .value = 0x2569 }, // tee pointing up
        .{ .code = 'I', .value = 0x2566 }, // tee pointing down
        .{ .code = 'R', .value = 0x2550 }, // horizontal line
        .{ .code = 'Y', .value = 0x2551 }, // vertical line
        .{ .code = 'E', .value = 0x256c }, // large plus or crossover
    };

    var map: [128]cell.cchar_t = @splat(std.mem.zeroes(cell.cchar_t));
    for (entries) |entry| map[entry.code].chars[0] = entry.value;
    return map;
}

/// C `struct tinfo_fkeys` from tic.h: a terminfo string index and its key code.
const TinfoFkeys = extern struct {
    offset: c_uint,
    code: chtype,
};

/// C `_nc_tinfo_fkeys`: the terminfo keys in capability order, terminated by
/// a zero entry. src/input/tries.zig keeps the same table for key decoding.
export const _nc_tinfo_fkeys = initTinfoFkeys();

fn initTinfoFkeys() [tries.terminfo_keys.len + 1]TinfoFkeys {
    var table: [tries.terminfo_keys.len + 1]TinfoFkeys = undefined;
    for (tries.terminfo_keys, 0..) |entry, index| {
        table[index] = .{
            .offset = @intCast(entry.index),
            .code = @intCast(entry.keycode),
        };
    }
    table[tries.terminfo_keys.len] = .{ .offset = 0, .code = 0 };
    return table;
}

fn windowHandle(win: ?*Window) ?*WINDOW {
    const handle = win orelse return null;
    return @ptrCast(handle);
}

/// A terminfo numeric capability, clamped to non-negative, or 0.
fn capNumber(sp: *Screen, index: usize) c_int {
    const term = if (sp.termtype) |*value| value else return 0;
    const value = term.numbers[index];
    return if (value > 0) value else 0;
}

/// Copy the screen's terminal name list into ttytype, NUL terminated.
fn setTtytype(sp: *Screen) void {
    const term = if (sp.termtype) |*value| value else {
        ttytype[0] = 0;
        return;
    };
    const length = @min(term.names.len, ttytype.len - 1);
    @memcpy(ttytype[0..length], term.names[0..length]);
    ttytype[length] = 0;
}

/// Refresh the exported variables from `sp`, or clear the screen-owned ones
/// when no screen is current. TABSIZE and ESCDELAY are process globals in C
/// and survive delscreen, so they keep their values.
pub fn publish(sp: ?*Screen) void {
    publishTerm(sp);
    if (sp) |current| {
        stdscr = windowHandle(current.stdscr);
        curscr = windowHandle(current.curscr);
        newscr = windowHandle(current.newscr);
        // C's LINES tracks stdscr's height, so lines stolen by ripoffline
        // (which shrink stdscr but not the physical screen) drop out of it.
        LINES = if (current.stdscr) |win| @intCast(win.height()) else @intCast(current.lines);
        COLS = @intCast(current.columns);
        if (current.stdscr) |win| TABSIZE = @intCast(win.tabsize);
        COLORS = capNumber(current, fallback.caps.numbers.colors);
        // C computes COLOR_PAIRS as COLORS*COLORS (every fg/bg combination
        // is addressable), not the entry's pairs# cap (32767 for 256-colour
        // entries, against the 65536 the C library reports).
        COLOR_PAIRS = if (COLORS > 0)
            @intCast(@as(i64, COLORS) * @as(i64, COLORS))
        else
            capNumber(current, fallback.caps.numbers.pairs);
        setTtytype(current);
        cur_term = @ptrCast(current);
        return;
    }
    stdscr = null;
    curscr = null;
    newscr = null;
    LINES = 0;
    COLS = 0;
    COLORS = 0;
    COLOR_PAIRS = 0;
    ttytype[0] = 0;
    cur_term = null;
}

// zig fmt: off
// ---------------------------------------------------------------------------
// Terminfo capability variables, name/code tables and termcap globals
// ---------------------------------------------------------------------------
//
// Generated section. The rows come from the ncurses Caps files with the same
// selection rule as src/gen/caps_gen.zig and include/MKterm.h.awk.in:
//
//     awk '!/^#/ && NF >= 3 && $1 != "used_by" && $1 != "userdef" &&
//          ($3 == "bool" || $3 == "num" || $3 == "str")' \
//         src/gen/caps/Caps src/gen/caps/Caps-ncurses
//
// Columns are kind, long name (the C variable), short terminfo name and
// termcap code. 44 bool, 39 num and 414 str rows match termtype.BOOLCOUNT,
// NUMCOUNT and STRCOUNT. The declarations, the long-name/code tables and the
// sync tables below are emitted in that order; the short-name tables read
// src/progs/capnames.zig, whose arrays are in the same per-kind order.

/// C `NCURSES_SBOOL`: the signed char element type of TERMTYPE.Booleans.
const NCURSES_SBOOL = i8;

// Boolean capabilities (44).
export var auto_left_margin: NCURSES_SBOOL = 0;
export var auto_right_margin: NCURSES_SBOOL = 0;
export var no_esc_ctlc: NCURSES_SBOOL = 0;
export var ceol_standout_glitch: NCURSES_SBOOL = 0;
export var eat_newline_glitch: NCURSES_SBOOL = 0;
export var erase_overstrike: NCURSES_SBOOL = 0;
export var generic_type: NCURSES_SBOOL = 0;
export var hard_copy: NCURSES_SBOOL = 0;
export var has_meta_key: NCURSES_SBOOL = 0;
export var has_status_line: NCURSES_SBOOL = 0;
export var insert_null_glitch: NCURSES_SBOOL = 0;
export var memory_above: NCURSES_SBOOL = 0;
export var memory_below: NCURSES_SBOOL = 0;
export var move_insert_mode: NCURSES_SBOOL = 0;
export var move_standout_mode: NCURSES_SBOOL = 0;
export var over_strike: NCURSES_SBOOL = 0;
export var status_line_esc_ok: NCURSES_SBOOL = 0;
export var dest_tabs_magic_smso: NCURSES_SBOOL = 0;
export var tilde_glitch: NCURSES_SBOOL = 0;
export var transparent_underline: NCURSES_SBOOL = 0;
export var xon_xoff: NCURSES_SBOOL = 0;
export var needs_xon_xoff: NCURSES_SBOOL = 0;
export var prtr_silent: NCURSES_SBOOL = 0;
export var hard_cursor: NCURSES_SBOOL = 0;
export var non_rev_rmcup: NCURSES_SBOOL = 0;
export var no_pad_char: NCURSES_SBOOL = 0;
export var non_dest_scroll_region: NCURSES_SBOOL = 0;
export var can_change: NCURSES_SBOOL = 0;
export var back_color_erase: NCURSES_SBOOL = 0;
export var hue_lightness_saturation: NCURSES_SBOOL = 0;
export var col_addr_glitch: NCURSES_SBOOL = 0;
export var cr_cancels_micro_mode: NCURSES_SBOOL = 0;
export var has_print_wheel: NCURSES_SBOOL = 0;
export var row_addr_glitch: NCURSES_SBOOL = 0;
export var semi_auto_right_margin: NCURSES_SBOOL = 0;
export var cpi_changes_res: NCURSES_SBOOL = 0;
export var lpi_changes_res: NCURSES_SBOOL = 0;
export var backspaces_with_bs: NCURSES_SBOOL = 0;
export var crt_no_scrolling: NCURSES_SBOOL = 0;
export var no_correctly_working_cr: NCURSES_SBOOL = 0;
export var gnu_has_meta_key: NCURSES_SBOOL = 0;
export var linefeed_is_newline: NCURSES_SBOOL = 0;
export var has_hardware_tabs: NCURSES_SBOOL = 0;
export var return_does_clr_eol: NCURSES_SBOOL = 0;

// Numeric capabilities (39).
export var columns: c_short = -1;
export var init_tabs: c_short = -1;
export var lines: c_short = -1;
export var lines_of_memory: c_short = -1;
export var magic_cookie_glitch: c_short = -1;
export var padding_baud_rate: c_short = -1;
export var virtual_terminal: c_short = -1;
export var width_status_line: c_short = -1;
export var num_labels: c_short = -1;
export var label_height: c_short = -1;
export var label_width: c_short = -1;
export var max_attributes: c_short = -1;
export var maximum_windows: c_short = -1;
export var max_colors: c_short = -1;
export var max_pairs: c_short = -1;
export var no_color_video: c_short = -1;
export var buffer_capacity: c_short = -1;
export var dot_vert_spacing: c_short = -1;
export var dot_horz_spacing: c_short = -1;
export var max_micro_address: c_short = -1;
export var max_micro_jump: c_short = -1;
export var micro_col_size: c_short = -1;
export var micro_line_size: c_short = -1;
export var number_of_pins: c_short = -1;
export var output_res_char: c_short = -1;
export var output_res_line: c_short = -1;
export var output_res_horz_inch: c_short = -1;
export var output_res_vert_inch: c_short = -1;
export var print_rate: c_short = -1;
export var wide_char_size: c_short = -1;
export var buttons: c_short = -1;
export var bit_image_entwining: c_short = -1;
export var bit_image_type: c_short = -1;
export var magic_cookie_glitch_ul: c_short = -1;
export var carriage_return_delay: c_short = -1;
export var new_line_delay: c_short = -1;
export var backspace_delay: c_short = -1;
export var horizontal_tab_delay: c_short = -1;
export var number_of_function_keys: c_short = -1;

// String capabilities (414).
export var back_tab: ?[*:0]u8 = null;
export var bell: ?[*:0]u8 = null;
export var carriage_return: ?[*:0]u8 = null;
export var change_scroll_region: ?[*:0]u8 = null;
export var clear_all_tabs: ?[*:0]u8 = null;
export var clear_screen: ?[*:0]u8 = null;
export var clr_eol: ?[*:0]u8 = null;
export var clr_eos: ?[*:0]u8 = null;
export var column_address: ?[*:0]u8 = null;
export var command_character: ?[*:0]u8 = null;
export var cursor_address: ?[*:0]u8 = null;
export var cursor_down: ?[*:0]u8 = null;
export var cursor_home: ?[*:0]u8 = null;
export var cursor_invisible: ?[*:0]u8 = null;
export var cursor_left: ?[*:0]u8 = null;
export var cursor_mem_address: ?[*:0]u8 = null;
export var cursor_normal: ?[*:0]u8 = null;
export var cursor_right: ?[*:0]u8 = null;
export var cursor_to_ll: ?[*:0]u8 = null;
export var cursor_up: ?[*:0]u8 = null;
export var cursor_visible: ?[*:0]u8 = null;
export var delete_character: ?[*:0]u8 = null;
export var delete_line: ?[*:0]u8 = null;
export var dis_status_line: ?[*:0]u8 = null;
export var down_half_line: ?[*:0]u8 = null;
export var enter_alt_charset_mode: ?[*:0]u8 = null;
export var enter_blink_mode: ?[*:0]u8 = null;
export var enter_bold_mode: ?[*:0]u8 = null;
export var enter_ca_mode: ?[*:0]u8 = null;
export var enter_delete_mode: ?[*:0]u8 = null;
export var enter_dim_mode: ?[*:0]u8 = null;
export var enter_insert_mode: ?[*:0]u8 = null;
export var enter_secure_mode: ?[*:0]u8 = null;
export var enter_protected_mode: ?[*:0]u8 = null;
export var enter_reverse_mode: ?[*:0]u8 = null;
export var enter_standout_mode: ?[*:0]u8 = null;
export var enter_underline_mode: ?[*:0]u8 = null;
export var erase_chars: ?[*:0]u8 = null;
export var exit_alt_charset_mode: ?[*:0]u8 = null;
export var exit_attribute_mode: ?[*:0]u8 = null;
export var exit_ca_mode: ?[*:0]u8 = null;
export var exit_delete_mode: ?[*:0]u8 = null;
export var exit_insert_mode: ?[*:0]u8 = null;
export var exit_standout_mode: ?[*:0]u8 = null;
export var exit_underline_mode: ?[*:0]u8 = null;
export var flash_screen: ?[*:0]u8 = null;
export var form_feed: ?[*:0]u8 = null;
export var from_status_line: ?[*:0]u8 = null;
export var init_1string: ?[*:0]u8 = null;
export var init_2string: ?[*:0]u8 = null;
export var init_3string: ?[*:0]u8 = null;
export var init_file: ?[*:0]u8 = null;
export var insert_character: ?[*:0]u8 = null;
export var insert_line: ?[*:0]u8 = null;
export var insert_padding: ?[*:0]u8 = null;
export var key_backspace: ?[*:0]u8 = null;
export var key_catab: ?[*:0]u8 = null;
export var key_clear: ?[*:0]u8 = null;
export var key_ctab: ?[*:0]u8 = null;
export var key_dc: ?[*:0]u8 = null;
export var key_dl: ?[*:0]u8 = null;
export var key_down: ?[*:0]u8 = null;
export var key_eic: ?[*:0]u8 = null;
export var key_eol: ?[*:0]u8 = null;
export var key_eos: ?[*:0]u8 = null;
export var key_f0: ?[*:0]u8 = null;
export var key_f1: ?[*:0]u8 = null;
export var key_f10: ?[*:0]u8 = null;
export var key_f2: ?[*:0]u8 = null;
export var key_f3: ?[*:0]u8 = null;
export var key_f4: ?[*:0]u8 = null;
export var key_f5: ?[*:0]u8 = null;
export var key_f6: ?[*:0]u8 = null;
export var key_f7: ?[*:0]u8 = null;
export var key_f8: ?[*:0]u8 = null;
export var key_f9: ?[*:0]u8 = null;
export var key_home: ?[*:0]u8 = null;
export var key_ic: ?[*:0]u8 = null;
export var key_il: ?[*:0]u8 = null;
export var key_left: ?[*:0]u8 = null;
export var key_ll: ?[*:0]u8 = null;
export var key_npage: ?[*:0]u8 = null;
export var key_ppage: ?[*:0]u8 = null;
export var key_right: ?[*:0]u8 = null;
export var key_sf: ?[*:0]u8 = null;
export var key_sr: ?[*:0]u8 = null;
export var key_stab: ?[*:0]u8 = null;
export var key_up: ?[*:0]u8 = null;
export var keypad_local: ?[*:0]u8 = null;
export var keypad_xmit: ?[*:0]u8 = null;
export var lab_f0: ?[*:0]u8 = null;
export var lab_f1: ?[*:0]u8 = null;
export var lab_f10: ?[*:0]u8 = null;
export var lab_f2: ?[*:0]u8 = null;
export var lab_f3: ?[*:0]u8 = null;
export var lab_f4: ?[*:0]u8 = null;
export var lab_f5: ?[*:0]u8 = null;
export var lab_f6: ?[*:0]u8 = null;
export var lab_f7: ?[*:0]u8 = null;
export var lab_f8: ?[*:0]u8 = null;
export var lab_f9: ?[*:0]u8 = null;
export var meta_off: ?[*:0]u8 = null;
export var meta_on: ?[*:0]u8 = null;
export var newline: ?[*:0]u8 = null;
export var pad_char: ?[*:0]u8 = null;
export var parm_dch: ?[*:0]u8 = null;
export var parm_delete_line: ?[*:0]u8 = null;
export var parm_down_cursor: ?[*:0]u8 = null;
export var parm_ich: ?[*:0]u8 = null;
export var parm_index: ?[*:0]u8 = null;
export var parm_insert_line: ?[*:0]u8 = null;
export var parm_left_cursor: ?[*:0]u8 = null;
export var parm_right_cursor: ?[*:0]u8 = null;
export var parm_rindex: ?[*:0]u8 = null;
export var parm_up_cursor: ?[*:0]u8 = null;
export var pkey_key: ?[*:0]u8 = null;
export var pkey_local: ?[*:0]u8 = null;
export var pkey_xmit: ?[*:0]u8 = null;
export var print_screen: ?[*:0]u8 = null;
export var prtr_off: ?[*:0]u8 = null;
export var prtr_on: ?[*:0]u8 = null;
export var repeat_char: ?[*:0]u8 = null;
export var reset_1string: ?[*:0]u8 = null;
export var reset_2string: ?[*:0]u8 = null;
export var reset_3string: ?[*:0]u8 = null;
export var reset_file: ?[*:0]u8 = null;
export var restore_cursor: ?[*:0]u8 = null;
export var row_address: ?[*:0]u8 = null;
export var save_cursor: ?[*:0]u8 = null;
export var scroll_forward: ?[*:0]u8 = null;
export var scroll_reverse: ?[*:0]u8 = null;
export var set_attributes: ?[*:0]u8 = null;
export var set_tab: ?[*:0]u8 = null;
export var set_window: ?[*:0]u8 = null;
export var tab: ?[*:0]u8 = null;
export var to_status_line: ?[*:0]u8 = null;
export var underline_char: ?[*:0]u8 = null;
export var up_half_line: ?[*:0]u8 = null;
export var init_prog: ?[*:0]u8 = null;
export var key_a1: ?[*:0]u8 = null;
export var key_a3: ?[*:0]u8 = null;
export var key_b2: ?[*:0]u8 = null;
export var key_c1: ?[*:0]u8 = null;
export var key_c3: ?[*:0]u8 = null;
export var prtr_non: ?[*:0]u8 = null;
export var char_padding: ?[*:0]u8 = null;
export var acs_chars: ?[*:0]u8 = null;
export var plab_norm: ?[*:0]u8 = null;
export var key_btab: ?[*:0]u8 = null;
export var enter_xon_mode: ?[*:0]u8 = null;
export var exit_xon_mode: ?[*:0]u8 = null;
export var enter_am_mode: ?[*:0]u8 = null;
export var exit_am_mode: ?[*:0]u8 = null;
export var xon_character: ?[*:0]u8 = null;
export var xoff_character: ?[*:0]u8 = null;
export var ena_acs: ?[*:0]u8 = null;
export var label_on: ?[*:0]u8 = null;
export var label_off: ?[*:0]u8 = null;
export var key_beg: ?[*:0]u8 = null;
export var key_cancel: ?[*:0]u8 = null;
export var key_close: ?[*:0]u8 = null;
export var key_command: ?[*:0]u8 = null;
export var key_copy: ?[*:0]u8 = null;
export var key_create: ?[*:0]u8 = null;
export var key_end: ?[*:0]u8 = null;
export var key_enter: ?[*:0]u8 = null;
export var key_exit: ?[*:0]u8 = null;
export var key_find: ?[*:0]u8 = null;
export var key_help: ?[*:0]u8 = null;
export var key_mark: ?[*:0]u8 = null;
export var key_message: ?[*:0]u8 = null;
export var key_move: ?[*:0]u8 = null;
export var key_next: ?[*:0]u8 = null;
export var key_open: ?[*:0]u8 = null;
export var key_options: ?[*:0]u8 = null;
export var key_previous: ?[*:0]u8 = null;
export var key_print: ?[*:0]u8 = null;
export var key_redo: ?[*:0]u8 = null;
export var key_reference: ?[*:0]u8 = null;
export var key_refresh: ?[*:0]u8 = null;
export var key_replace: ?[*:0]u8 = null;
export var key_restart: ?[*:0]u8 = null;
export var key_resume: ?[*:0]u8 = null;
export var key_save: ?[*:0]u8 = null;
export var key_suspend: ?[*:0]u8 = null;
export var key_undo: ?[*:0]u8 = null;
export var key_sbeg: ?[*:0]u8 = null;
export var key_scancel: ?[*:0]u8 = null;
export var key_scommand: ?[*:0]u8 = null;
export var key_scopy: ?[*:0]u8 = null;
export var key_screate: ?[*:0]u8 = null;
export var key_sdc: ?[*:0]u8 = null;
export var key_sdl: ?[*:0]u8 = null;
export var key_select: ?[*:0]u8 = null;
export var key_send: ?[*:0]u8 = null;
export var key_seol: ?[*:0]u8 = null;
export var key_sexit: ?[*:0]u8 = null;
export var key_sfind: ?[*:0]u8 = null;
export var key_shelp: ?[*:0]u8 = null;
export var key_shome: ?[*:0]u8 = null;
export var key_sic: ?[*:0]u8 = null;
export var key_sleft: ?[*:0]u8 = null;
export var key_smessage: ?[*:0]u8 = null;
export var key_smove: ?[*:0]u8 = null;
export var key_snext: ?[*:0]u8 = null;
export var key_soptions: ?[*:0]u8 = null;
export var key_sprevious: ?[*:0]u8 = null;
export var key_sprint: ?[*:0]u8 = null;
export var key_sredo: ?[*:0]u8 = null;
export var key_sreplace: ?[*:0]u8 = null;
export var key_sright: ?[*:0]u8 = null;
export var key_srsume: ?[*:0]u8 = null;
export var key_ssave: ?[*:0]u8 = null;
export var key_ssuspend: ?[*:0]u8 = null;
export var key_sundo: ?[*:0]u8 = null;
export var req_for_input: ?[*:0]u8 = null;
export var key_f11: ?[*:0]u8 = null;
export var key_f12: ?[*:0]u8 = null;
export var key_f13: ?[*:0]u8 = null;
export var key_f14: ?[*:0]u8 = null;
export var key_f15: ?[*:0]u8 = null;
export var key_f16: ?[*:0]u8 = null;
export var key_f17: ?[*:0]u8 = null;
export var key_f18: ?[*:0]u8 = null;
export var key_f19: ?[*:0]u8 = null;
export var key_f20: ?[*:0]u8 = null;
export var key_f21: ?[*:0]u8 = null;
export var key_f22: ?[*:0]u8 = null;
export var key_f23: ?[*:0]u8 = null;
export var key_f24: ?[*:0]u8 = null;
export var key_f25: ?[*:0]u8 = null;
export var key_f26: ?[*:0]u8 = null;
export var key_f27: ?[*:0]u8 = null;
export var key_f28: ?[*:0]u8 = null;
export var key_f29: ?[*:0]u8 = null;
export var key_f30: ?[*:0]u8 = null;
export var key_f31: ?[*:0]u8 = null;
export var key_f32: ?[*:0]u8 = null;
export var key_f33: ?[*:0]u8 = null;
export var key_f34: ?[*:0]u8 = null;
export var key_f35: ?[*:0]u8 = null;
export var key_f36: ?[*:0]u8 = null;
export var key_f37: ?[*:0]u8 = null;
export var key_f38: ?[*:0]u8 = null;
export var key_f39: ?[*:0]u8 = null;
export var key_f40: ?[*:0]u8 = null;
export var key_f41: ?[*:0]u8 = null;
export var key_f42: ?[*:0]u8 = null;
export var key_f43: ?[*:0]u8 = null;
export var key_f44: ?[*:0]u8 = null;
export var key_f45: ?[*:0]u8 = null;
export var key_f46: ?[*:0]u8 = null;
export var key_f47: ?[*:0]u8 = null;
export var key_f48: ?[*:0]u8 = null;
export var key_f49: ?[*:0]u8 = null;
export var key_f50: ?[*:0]u8 = null;
export var key_f51: ?[*:0]u8 = null;
export var key_f52: ?[*:0]u8 = null;
export var key_f53: ?[*:0]u8 = null;
export var key_f54: ?[*:0]u8 = null;
export var key_f55: ?[*:0]u8 = null;
export var key_f56: ?[*:0]u8 = null;
export var key_f57: ?[*:0]u8 = null;
export var key_f58: ?[*:0]u8 = null;
export var key_f59: ?[*:0]u8 = null;
export var key_f60: ?[*:0]u8 = null;
export var key_f61: ?[*:0]u8 = null;
export var key_f62: ?[*:0]u8 = null;
export var key_f63: ?[*:0]u8 = null;
export var clr_bol: ?[*:0]u8 = null;
export var clear_margins: ?[*:0]u8 = null;
export var set_left_margin: ?[*:0]u8 = null;
export var set_right_margin: ?[*:0]u8 = null;
export var label_format: ?[*:0]u8 = null;
export var set_clock: ?[*:0]u8 = null;
export var display_clock: ?[*:0]u8 = null;
export var remove_clock: ?[*:0]u8 = null;
export var create_window: ?[*:0]u8 = null;
export var goto_window: ?[*:0]u8 = null;
export var hangup: ?[*:0]u8 = null;
export var dial_phone: ?[*:0]u8 = null;
export var quick_dial: ?[*:0]u8 = null;
export var tone: ?[*:0]u8 = null;
export var pulse: ?[*:0]u8 = null;
export var flash_hook: ?[*:0]u8 = null;
export var fixed_pause: ?[*:0]u8 = null;
export var wait_tone: ?[*:0]u8 = null;
export var user0: ?[*:0]u8 = null;
export var user1: ?[*:0]u8 = null;
export var user2: ?[*:0]u8 = null;
export var user3: ?[*:0]u8 = null;
export var user4: ?[*:0]u8 = null;
export var user5: ?[*:0]u8 = null;
export var user6: ?[*:0]u8 = null;
export var user7: ?[*:0]u8 = null;
export var user8: ?[*:0]u8 = null;
export var user9: ?[*:0]u8 = null;
export var orig_pair: ?[*:0]u8 = null;
export var orig_colors: ?[*:0]u8 = null;
export var initialize_color: ?[*:0]u8 = null;
export var initialize_pair: ?[*:0]u8 = null;
export var set_color_pair: ?[*:0]u8 = null;
export var set_foreground: ?[*:0]u8 = null;
export var set_background: ?[*:0]u8 = null;
export var change_char_pitch: ?[*:0]u8 = null;
export var change_line_pitch: ?[*:0]u8 = null;
export var change_res_horz: ?[*:0]u8 = null;
export var change_res_vert: ?[*:0]u8 = null;
export var define_char: ?[*:0]u8 = null;
export var enter_doublewide_mode: ?[*:0]u8 = null;
export var enter_draft_quality: ?[*:0]u8 = null;
export var enter_italics_mode: ?[*:0]u8 = null;
export var enter_leftward_mode: ?[*:0]u8 = null;
export var enter_micro_mode: ?[*:0]u8 = null;
export var enter_near_letter_quality: ?[*:0]u8 = null;
export var enter_normal_quality: ?[*:0]u8 = null;
export var enter_shadow_mode: ?[*:0]u8 = null;
export var enter_subscript_mode: ?[*:0]u8 = null;
export var enter_superscript_mode: ?[*:0]u8 = null;
export var enter_upward_mode: ?[*:0]u8 = null;
export var exit_doublewide_mode: ?[*:0]u8 = null;
export var exit_italics_mode: ?[*:0]u8 = null;
export var exit_leftward_mode: ?[*:0]u8 = null;
export var exit_micro_mode: ?[*:0]u8 = null;
export var exit_shadow_mode: ?[*:0]u8 = null;
export var exit_subscript_mode: ?[*:0]u8 = null;
export var exit_superscript_mode: ?[*:0]u8 = null;
export var exit_upward_mode: ?[*:0]u8 = null;
export var micro_column_address: ?[*:0]u8 = null;
export var micro_down: ?[*:0]u8 = null;
export var micro_left: ?[*:0]u8 = null;
export var micro_right: ?[*:0]u8 = null;
export var micro_row_address: ?[*:0]u8 = null;
export var micro_up: ?[*:0]u8 = null;
export var order_of_pins: ?[*:0]u8 = null;
export var parm_down_micro: ?[*:0]u8 = null;
export var parm_left_micro: ?[*:0]u8 = null;
export var parm_right_micro: ?[*:0]u8 = null;
export var parm_up_micro: ?[*:0]u8 = null;
export var select_char_set: ?[*:0]u8 = null;
export var set_bottom_margin: ?[*:0]u8 = null;
export var set_bottom_margin_parm: ?[*:0]u8 = null;
export var set_left_margin_parm: ?[*:0]u8 = null;
export var set_right_margin_parm: ?[*:0]u8 = null;
export var set_top_margin: ?[*:0]u8 = null;
export var set_top_margin_parm: ?[*:0]u8 = null;
export var start_bit_image: ?[*:0]u8 = null;
export var start_char_set_def: ?[*:0]u8 = null;
export var stop_bit_image: ?[*:0]u8 = null;
export var stop_char_set_def: ?[*:0]u8 = null;
export var subscript_characters: ?[*:0]u8 = null;
export var superscript_characters: ?[*:0]u8 = null;
export var these_cause_cr: ?[*:0]u8 = null;
export var zero_motion: ?[*:0]u8 = null;
export var char_set_names: ?[*:0]u8 = null;
export var key_mouse: ?[*:0]u8 = null;
export var mouse_info: ?[*:0]u8 = null;
export var req_mouse_pos: ?[*:0]u8 = null;
export var get_mouse: ?[*:0]u8 = null;
export var set_a_foreground: ?[*:0]u8 = null;
export var set_a_background: ?[*:0]u8 = null;
export var pkey_plab: ?[*:0]u8 = null;
export var device_type: ?[*:0]u8 = null;
export var code_set_init: ?[*:0]u8 = null;
export var set0_des_seq: ?[*:0]u8 = null;
export var set1_des_seq: ?[*:0]u8 = null;
export var set2_des_seq: ?[*:0]u8 = null;
export var set3_des_seq: ?[*:0]u8 = null;
export var set_lr_margin: ?[*:0]u8 = null;
export var set_tb_margin: ?[*:0]u8 = null;
export var bit_image_repeat: ?[*:0]u8 = null;
export var bit_image_newline: ?[*:0]u8 = null;
export var bit_image_carriage_return: ?[*:0]u8 = null;
export var color_names: ?[*:0]u8 = null;
export var define_bit_image_region: ?[*:0]u8 = null;
export var end_bit_image_region: ?[*:0]u8 = null;
export var set_color_band: ?[*:0]u8 = null;
export var set_page_length: ?[*:0]u8 = null;
export var display_pc_char: ?[*:0]u8 = null;
export var enter_pc_charset_mode: ?[*:0]u8 = null;
export var exit_pc_charset_mode: ?[*:0]u8 = null;
export var enter_scancode_mode: ?[*:0]u8 = null;
export var exit_scancode_mode: ?[*:0]u8 = null;
export var pc_term_options: ?[*:0]u8 = null;
export var scancode_escape: ?[*:0]u8 = null;
export var alt_scancode_esc: ?[*:0]u8 = null;
export var enter_horizontal_hl_mode: ?[*:0]u8 = null;
export var enter_left_hl_mode: ?[*:0]u8 = null;
export var enter_low_hl_mode: ?[*:0]u8 = null;
export var enter_right_hl_mode: ?[*:0]u8 = null;
export var enter_top_hl_mode: ?[*:0]u8 = null;
export var enter_vertical_hl_mode: ?[*:0]u8 = null;
export var set_a_attributes: ?[*:0]u8 = null;
export var set_pglen_inch: ?[*:0]u8 = null;
export var termcap_init2: ?[*:0]u8 = null;
export var termcap_reset: ?[*:0]u8 = null;
export var linefeed_if_not_lf: ?[*:0]u8 = null;
export var backspace_if_not_bs: ?[*:0]u8 = null;
export var other_non_function_keys: ?[*:0]u8 = null;
export var arrow_key_map: ?[*:0]u8 = null;
export var acs_ulcorner: ?[*:0]u8 = null;
export var acs_llcorner: ?[*:0]u8 = null;
export var acs_urcorner: ?[*:0]u8 = null;
export var acs_lrcorner: ?[*:0]u8 = null;
export var acs_ltee: ?[*:0]u8 = null;
export var acs_rtee: ?[*:0]u8 = null;
export var acs_btee: ?[*:0]u8 = null;
export var acs_ttee: ?[*:0]u8 = null;
export var acs_hline: ?[*:0]u8 = null;
export var acs_vline: ?[*:0]u8 = null;
export var acs_plus: ?[*:0]u8 = null;
export var memory_lock: ?[*:0]u8 = null;
export var memory_unlock: ?[*:0]u8 = null;
export var box_chars_1: ?[*:0]u8 = null;

// ---------------------------------------------------------------------------
// Name and code tables (term.h)
// ---------------------------------------------------------------------------

/// Turn a capnames table (slices without a sentinel) into the C shape: an
/// array of NUL-terminated pointers with a trailing null.
fn capNameTable(comptime names: []const []const u8) [names.len + 1]?[*:0]const u8 {
    var table: [names.len + 1]?[*:0]const u8 = @splat(null);
    for (names, 0..) |name, index| table[index] = @ptrCast(name.ptr);
    return table;
}

export const boolnames = capNameTable(&capnames.bool_names);
export const numnames = capNameTable(&capnames.num_names);
export const strnames = capNameTable(&capnames.str_names);

export const boolfnames = [_]?[*:0]const u8{
    "auto_left_margin", "auto_right_margin", "no_esc_ctlc", "ceol_standout_glitch", "eat_newline_glitch", "erase_overstrike", "generic_type", "hard_copy",
    "has_meta_key", "has_status_line", "insert_null_glitch", "memory_above", "memory_below", "move_insert_mode", "move_standout_mode", "over_strike",
    "status_line_esc_ok", "dest_tabs_magic_smso", "tilde_glitch", "transparent_underline", "xon_xoff", "needs_xon_xoff", "prtr_silent", "hard_cursor",
    "non_rev_rmcup", "no_pad_char", "non_dest_scroll_region", "can_change", "back_color_erase", "hue_lightness_saturation", "col_addr_glitch", "cr_cancels_micro_mode",
    "has_print_wheel", "row_addr_glitch", "semi_auto_right_margin", "cpi_changes_res", "lpi_changes_res", "backspaces_with_bs", "crt_no_scrolling", "no_correctly_working_cr",
    "gnu_has_meta_key", "linefeed_is_newline", "has_hardware_tabs", "return_does_clr_eol",
    null,
};

export const boolcodes = [_]?[*:0]const u8{
    "bw", "am", "xb", "xs", "xn", "eo", "gn", "hc",
    "km", "hs", "in", "da", "db", "mi", "ms", "os",
    "es", "xt", "hz", "ul", "xo", "nx", "5i", "HC",
    "NR", "NP", "ND", "cc", "ut", "hl", "YA", "YB",
    "YC", "YD", "YE", "YF", "YG", "bs", "ns", "nc",
    "MT", "NL", "pt", "xr",
    null,
};

export const numfnames = [_]?[*:0]const u8{
    "columns", "init_tabs", "lines", "lines_of_memory", "magic_cookie_glitch", "padding_baud_rate", "virtual_terminal", "width_status_line",
    "num_labels", "label_height", "label_width", "max_attributes", "maximum_windows", "max_colors", "max_pairs", "no_color_video",
    "buffer_capacity", "dot_vert_spacing", "dot_horz_spacing", "max_micro_address", "max_micro_jump", "micro_col_size", "micro_line_size", "number_of_pins",
    "output_res_char", "output_res_line", "output_res_horz_inch", "output_res_vert_inch", "print_rate", "wide_char_size", "buttons", "bit_image_entwining",
    "bit_image_type", "magic_cookie_glitch_ul", "carriage_return_delay", "new_line_delay", "backspace_delay", "horizontal_tab_delay", "number_of_function_keys",
    null,
};

export const numcodes = [_]?[*:0]const u8{
    "co", "it", "li", "lm", "sg", "pb", "vt", "ws",
    "Nl", "lh", "lw", "ma", "MW", "Co", "pa", "NC",
    "Ya", "Yb", "Yc", "Yd", "Ye", "Yf", "Yg", "Yh",
    "Yi", "Yj", "Yk", "Yl", "Ym", "Yn", "BT", "Yo",
    "Yp", "ug", "dC", "dN", "dB", "dT", "kn",
    null,
};

export const strfnames = [_]?[*:0]const u8{
    "back_tab", "bell", "carriage_return", "change_scroll_region", "clear_all_tabs", "clear_screen", "clr_eol", "clr_eos",
    "column_address", "command_character", "cursor_address", "cursor_down", "cursor_home", "cursor_invisible", "cursor_left", "cursor_mem_address",
    "cursor_normal", "cursor_right", "cursor_to_ll", "cursor_up", "cursor_visible", "delete_character", "delete_line", "dis_status_line",
    "down_half_line", "enter_alt_charset_mode", "enter_blink_mode", "enter_bold_mode", "enter_ca_mode", "enter_delete_mode", "enter_dim_mode", "enter_insert_mode",
    "enter_secure_mode", "enter_protected_mode", "enter_reverse_mode", "enter_standout_mode", "enter_underline_mode", "erase_chars", "exit_alt_charset_mode", "exit_attribute_mode",
    "exit_ca_mode", "exit_delete_mode", "exit_insert_mode", "exit_standout_mode", "exit_underline_mode", "flash_screen", "form_feed", "from_status_line",
    "init_1string", "init_2string", "init_3string", "init_file", "insert_character", "insert_line", "insert_padding", "key_backspace",
    "key_catab", "key_clear", "key_ctab", "key_dc", "key_dl", "key_down", "key_eic", "key_eol",
    "key_eos", "key_f0", "key_f1", "key_f10", "key_f2", "key_f3", "key_f4", "key_f5",
    "key_f6", "key_f7", "key_f8", "key_f9", "key_home", "key_ic", "key_il", "key_left",
    "key_ll", "key_npage", "key_ppage", "key_right", "key_sf", "key_sr", "key_stab", "key_up",
    "keypad_local", "keypad_xmit", "lab_f0", "lab_f1", "lab_f10", "lab_f2", "lab_f3", "lab_f4",
    "lab_f5", "lab_f6", "lab_f7", "lab_f8", "lab_f9", "meta_off", "meta_on", "newline",
    "pad_char", "parm_dch", "parm_delete_line", "parm_down_cursor", "parm_ich", "parm_index", "parm_insert_line", "parm_left_cursor",
    "parm_right_cursor", "parm_rindex", "parm_up_cursor", "pkey_key", "pkey_local", "pkey_xmit", "print_screen", "prtr_off",
    "prtr_on", "repeat_char", "reset_1string", "reset_2string", "reset_3string", "reset_file", "restore_cursor", "row_address",
    "save_cursor", "scroll_forward", "scroll_reverse", "set_attributes", "set_tab", "set_window", "tab", "to_status_line",
    "underline_char", "up_half_line", "init_prog", "key_a1", "key_a3", "key_b2", "key_c1", "key_c3",
    "prtr_non", "char_padding", "acs_chars", "plab_norm", "key_btab", "enter_xon_mode", "exit_xon_mode", "enter_am_mode",
    "exit_am_mode", "xon_character", "xoff_character", "ena_acs", "label_on", "label_off", "key_beg", "key_cancel",
    "key_close", "key_command", "key_copy", "key_create", "key_end", "key_enter", "key_exit", "key_find",
    "key_help", "key_mark", "key_message", "key_move", "key_next", "key_open", "key_options", "key_previous",
    "key_print", "key_redo", "key_reference", "key_refresh", "key_replace", "key_restart", "key_resume", "key_save",
    "key_suspend", "key_undo", "key_sbeg", "key_scancel", "key_scommand", "key_scopy", "key_screate", "key_sdc",
    "key_sdl", "key_select", "key_send", "key_seol", "key_sexit", "key_sfind", "key_shelp", "key_shome",
    "key_sic", "key_sleft", "key_smessage", "key_smove", "key_snext", "key_soptions", "key_sprevious", "key_sprint",
    "key_sredo", "key_sreplace", "key_sright", "key_srsume", "key_ssave", "key_ssuspend", "key_sundo", "req_for_input",
    "key_f11", "key_f12", "key_f13", "key_f14", "key_f15", "key_f16", "key_f17", "key_f18",
    "key_f19", "key_f20", "key_f21", "key_f22", "key_f23", "key_f24", "key_f25", "key_f26",
    "key_f27", "key_f28", "key_f29", "key_f30", "key_f31", "key_f32", "key_f33", "key_f34",
    "key_f35", "key_f36", "key_f37", "key_f38", "key_f39", "key_f40", "key_f41", "key_f42",
    "key_f43", "key_f44", "key_f45", "key_f46", "key_f47", "key_f48", "key_f49", "key_f50",
    "key_f51", "key_f52", "key_f53", "key_f54", "key_f55", "key_f56", "key_f57", "key_f58",
    "key_f59", "key_f60", "key_f61", "key_f62", "key_f63", "clr_bol", "clear_margins", "set_left_margin",
    "set_right_margin", "label_format", "set_clock", "display_clock", "remove_clock", "create_window", "goto_window", "hangup",
    "dial_phone", "quick_dial", "tone", "pulse", "flash_hook", "fixed_pause", "wait_tone", "user0",
    "user1", "user2", "user3", "user4", "user5", "user6", "user7", "user8",
    "user9", "orig_pair", "orig_colors", "initialize_color", "initialize_pair", "set_color_pair", "set_foreground", "set_background",
    "change_char_pitch", "change_line_pitch", "change_res_horz", "change_res_vert", "define_char", "enter_doublewide_mode", "enter_draft_quality", "enter_italics_mode",
    "enter_leftward_mode", "enter_micro_mode", "enter_near_letter_quality", "enter_normal_quality", "enter_shadow_mode", "enter_subscript_mode", "enter_superscript_mode", "enter_upward_mode",
    "exit_doublewide_mode", "exit_italics_mode", "exit_leftward_mode", "exit_micro_mode", "exit_shadow_mode", "exit_subscript_mode", "exit_superscript_mode", "exit_upward_mode",
    "micro_column_address", "micro_down", "micro_left", "micro_right", "micro_row_address", "micro_up", "order_of_pins", "parm_down_micro",
    "parm_left_micro", "parm_right_micro", "parm_up_micro", "select_char_set", "set_bottom_margin", "set_bottom_margin_parm", "set_left_margin_parm", "set_right_margin_parm",
    "set_top_margin", "set_top_margin_parm", "start_bit_image", "start_char_set_def", "stop_bit_image", "stop_char_set_def", "subscript_characters", "superscript_characters",
    "these_cause_cr", "zero_motion", "char_set_names", "key_mouse", "mouse_info", "req_mouse_pos", "get_mouse", "set_a_foreground",
    "set_a_background", "pkey_plab", "device_type", "code_set_init", "set0_des_seq", "set1_des_seq", "set2_des_seq", "set3_des_seq",
    "set_lr_margin", "set_tb_margin", "bit_image_repeat", "bit_image_newline", "bit_image_carriage_return", "color_names", "define_bit_image_region", "end_bit_image_region",
    "set_color_band", "set_page_length", "display_pc_char", "enter_pc_charset_mode", "exit_pc_charset_mode", "enter_scancode_mode", "exit_scancode_mode", "pc_term_options",
    "scancode_escape", "alt_scancode_esc", "enter_horizontal_hl_mode", "enter_left_hl_mode", "enter_low_hl_mode", "enter_right_hl_mode", "enter_top_hl_mode", "enter_vertical_hl_mode",
    "set_a_attributes", "set_pglen_inch", "termcap_init2", "termcap_reset", "linefeed_if_not_lf", "backspace_if_not_bs", "other_non_function_keys", "arrow_key_map",
    "acs_ulcorner", "acs_llcorner", "acs_urcorner", "acs_lrcorner", "acs_ltee", "acs_rtee", "acs_btee", "acs_ttee",
    "acs_hline", "acs_vline", "acs_plus", "memory_lock", "memory_unlock", "box_chars_1",
    null,
};

export const strcodes = [_]?[*:0]const u8{
    "bt", "bl", "cr", "cs", "ct", "cl", "ce", "cd",
    "ch", "CC", "cm", "do", "ho", "vi", "le", "CM",
    "ve", "nd", "ll", "up", "vs", "dc", "dl", "ds",
    "hd", "as", "mb", "md", "ti", "dm", "mh", "im",
    "mk", "mp", "mr", "so", "us", "ec", "ae", "me",
    "te", "ed", "ei", "se", "ue", "vb", "ff", "fs",
    "i1", "is", "i3", "if", "ic", "al", "ip", "kb",
    "ka", "kC", "kt", "kD", "kL", "kd", "kM", "kE",
    "kS", "k0", "k1", "k;", "k2", "k3", "k4", "k5",
    "k6", "k7", "k8", "k9", "kh", "kI", "kA", "kl",
    "kH", "kN", "kP", "kr", "kF", "kR", "kT", "ku",
    "ke", "ks", "l0", "l1", "la", "l2", "l3", "l4",
    "l5", "l6", "l7", "l8", "l9", "mo", "mm", "nw",
    "pc", "DC", "DL", "DO", "IC", "SF", "AL", "LE",
    "RI", "SR", "UP", "pk", "pl", "px", "ps", "pf",
    "po", "rp", "r1", "r2", "r3", "rf", "rc", "cv",
    "sc", "sf", "sr", "sa", "st", "wi", "ta", "ts",
    "uc", "hu", "iP", "K1", "K3", "K2", "K4", "K5",
    "pO", "rP", "ac", "pn", "kB", "SX", "RX", "SA",
    "RA", "XN", "XF", "eA", "LO", "LF", "@1", "@2",
    "@3", "@4", "@5", "@6", "@7", "@8", "@9", "@0",
    "%1", "%2", "%3", "%4", "%5", "%6", "%7", "%8",
    "%9", "%0", "&1", "&2", "&3", "&4", "&5", "&6",
    "&7", "&8", "&9", "&0", "*1", "*2", "*3", "*4",
    "*5", "*6", "*7", "*8", "*9", "*0", "#1", "#2",
    "#3", "#4", "%a", "%b", "%c", "%d", "%e", "%f",
    "%g", "%h", "%i", "%j", "!1", "!2", "!3", "RF",
    "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8",
    "F9", "FA", "FB", "FC", "FD", "FE", "FF", "FG",
    "FH", "FI", "FJ", "FK", "FL", "FM", "FN", "FO",
    "FP", "FQ", "FR", "FS", "FT", "FU", "FV", "FW",
    "FX", "FY", "FZ", "Fa", "Fb", "Fc", "Fd", "Fe",
    "Ff", "Fg", "Fh", "Fi", "Fj", "Fk", "Fl", "Fm",
    "Fn", "Fo", "Fp", "Fq", "Fr", "cb", "MC", "ML",
    "MR", "Lf", "SC", "DK", "RC", "CW", "WG", "HU",
    "DI", "QD", "TO", "PU", "fh", "PA", "WA", "u0",
    "u1", "u2", "u3", "u4", "u5", "u6", "u7", "u8",
    "u9", "op", "oc", "Ic", "Ip", "sp", "Sf", "Sb",
    "ZA", "ZB", "ZC", "ZD", "ZE", "ZF", "ZG", "ZH",
    "ZI", "ZJ", "ZK", "ZL", "ZM", "ZN", "ZO", "ZP",
    "ZQ", "ZR", "ZS", "ZT", "ZU", "ZV", "ZW", "ZX",
    "ZY", "ZZ", "Za", "Zb", "Zc", "Zd", "Ze", "Zf",
    "Zg", "Zh", "Zi", "Zj", "Zk", "Zl", "Zm", "Zn",
    "Zo", "Zp", "Zq", "Zr", "Zs", "Zt", "Zu", "Zv",
    "Zw", "Zx", "Zy", "Km", "Mi", "RQ", "Gm", "AF",
    "AB", "xl", "dv", "ci", "s0", "s1", "s2", "s3",
    "ML", "MT", "Xy", "Zz", "Yv", "Yw", "Yx", "Yy",
    "Yz", "YZ", "S1", "S2", "S3", "S4", "S5", "S6",
    "S7", "S8", "Xh", "Xl", "Xo", "Xr", "Xt", "Xv",
    "sA", "YI", "i2", "rs", "nl", "bc", "ko", "ma",
    "G2", "G3", "G1", "G4", "GR", "GL", "GU", "GD",
    "GH", "GV", "GC", "ml", "mu", "bx",
    null,
};

// ---------------------------------------------------------------------------
// Termcap globals
// ---------------------------------------------------------------------------

/// C termcap `PC`: the terminal's padding character.
export var PC: i8 = 0;

/// C termcap `UP`: the cursor-up capability.
export var UP: ?[*:0]u8 = null;

/// C termcap `BC`: the backspace capability, when it is not ^H.
export var BC: ?[*:0]u8 = null;

/// C `SP`: the current screen, the pointer cur_term is cast from.
export var SP: ?*anyopaque = null;

/// C termcap `ospeed`: the output descriptor's termios speed.
export var ospeed: c_short = 0;

// ---------------------------------------------------------------------------
// Per-capability sync
// ---------------------------------------------------------------------------

/// One exported capability variable and its index in the TERMTYPE table.
const CapVar = struct {
    name: []const u8,
    index: usize,
};

const bool_caps = [_]CapVar{
    .{ .name = "auto_left_margin", .index = 0 }, .{ .name = "auto_right_margin", .index = 1 },
    .{ .name = "no_esc_ctlc", .index = 2 }, .{ .name = "ceol_standout_glitch", .index = 3 },
    .{ .name = "eat_newline_glitch", .index = 4 }, .{ .name = "erase_overstrike", .index = 5 },
    .{ .name = "generic_type", .index = 6 }, .{ .name = "hard_copy", .index = 7 },
    .{ .name = "has_meta_key", .index = 8 }, .{ .name = "has_status_line", .index = 9 },
    .{ .name = "insert_null_glitch", .index = 10 }, .{ .name = "memory_above", .index = 11 },
    .{ .name = "memory_below", .index = 12 }, .{ .name = "move_insert_mode", .index = 13 },
    .{ .name = "move_standout_mode", .index = 14 }, .{ .name = "over_strike", .index = 15 },
    .{ .name = "status_line_esc_ok", .index = 16 }, .{ .name = "dest_tabs_magic_smso", .index = 17 },
    .{ .name = "tilde_glitch", .index = 18 }, .{ .name = "transparent_underline", .index = 19 },
    .{ .name = "xon_xoff", .index = 20 }, .{ .name = "needs_xon_xoff", .index = 21 },
    .{ .name = "prtr_silent", .index = 22 }, .{ .name = "hard_cursor", .index = 23 },
    .{ .name = "non_rev_rmcup", .index = 24 }, .{ .name = "no_pad_char", .index = 25 },
    .{ .name = "non_dest_scroll_region", .index = 26 }, .{ .name = "can_change", .index = 27 },
    .{ .name = "back_color_erase", .index = 28 }, .{ .name = "hue_lightness_saturation", .index = 29 },
    .{ .name = "col_addr_glitch", .index = 30 }, .{ .name = "cr_cancels_micro_mode", .index = 31 },
    .{ .name = "has_print_wheel", .index = 32 }, .{ .name = "row_addr_glitch", .index = 33 },
    .{ .name = "semi_auto_right_margin", .index = 34 }, .{ .name = "cpi_changes_res", .index = 35 },
    .{ .name = "lpi_changes_res", .index = 36 }, .{ .name = "backspaces_with_bs", .index = 37 },
    .{ .name = "crt_no_scrolling", .index = 38 }, .{ .name = "no_correctly_working_cr", .index = 39 },
    .{ .name = "gnu_has_meta_key", .index = 40 }, .{ .name = "linefeed_is_newline", .index = 41 },
    .{ .name = "has_hardware_tabs", .index = 42 }, .{ .name = "return_does_clr_eol", .index = 43 },
};

const num_caps = [_]CapVar{
    .{ .name = "columns", .index = 0 }, .{ .name = "init_tabs", .index = 1 },
    .{ .name = "lines", .index = 2 }, .{ .name = "lines_of_memory", .index = 3 },
    .{ .name = "magic_cookie_glitch", .index = 4 }, .{ .name = "padding_baud_rate", .index = 5 },
    .{ .name = "virtual_terminal", .index = 6 }, .{ .name = "width_status_line", .index = 7 },
    .{ .name = "num_labels", .index = 8 }, .{ .name = "label_height", .index = 9 },
    .{ .name = "label_width", .index = 10 }, .{ .name = "max_attributes", .index = 11 },
    .{ .name = "maximum_windows", .index = 12 }, .{ .name = "max_colors", .index = 13 },
    .{ .name = "max_pairs", .index = 14 }, .{ .name = "no_color_video", .index = 15 },
    .{ .name = "buffer_capacity", .index = 16 }, .{ .name = "dot_vert_spacing", .index = 17 },
    .{ .name = "dot_horz_spacing", .index = 18 }, .{ .name = "max_micro_address", .index = 19 },
    .{ .name = "max_micro_jump", .index = 20 }, .{ .name = "micro_col_size", .index = 21 },
    .{ .name = "micro_line_size", .index = 22 }, .{ .name = "number_of_pins", .index = 23 },
    .{ .name = "output_res_char", .index = 24 }, .{ .name = "output_res_line", .index = 25 },
    .{ .name = "output_res_horz_inch", .index = 26 }, .{ .name = "output_res_vert_inch", .index = 27 },
    .{ .name = "print_rate", .index = 28 }, .{ .name = "wide_char_size", .index = 29 },
    .{ .name = "buttons", .index = 30 }, .{ .name = "bit_image_entwining", .index = 31 },
    .{ .name = "bit_image_type", .index = 32 }, .{ .name = "magic_cookie_glitch_ul", .index = 33 },
    .{ .name = "carriage_return_delay", .index = 34 }, .{ .name = "new_line_delay", .index = 35 },
    .{ .name = "backspace_delay", .index = 36 }, .{ .name = "horizontal_tab_delay", .index = 37 },
    .{ .name = "number_of_function_keys", .index = 38 },
};

const str_caps = [_]CapVar{
    .{ .name = "back_tab", .index = 0 }, .{ .name = "bell", .index = 1 },
    .{ .name = "carriage_return", .index = 2 }, .{ .name = "change_scroll_region", .index = 3 },
    .{ .name = "clear_all_tabs", .index = 4 }, .{ .name = "clear_screen", .index = 5 },
    .{ .name = "clr_eol", .index = 6 }, .{ .name = "clr_eos", .index = 7 },
    .{ .name = "column_address", .index = 8 }, .{ .name = "command_character", .index = 9 },
    .{ .name = "cursor_address", .index = 10 }, .{ .name = "cursor_down", .index = 11 },
    .{ .name = "cursor_home", .index = 12 }, .{ .name = "cursor_invisible", .index = 13 },
    .{ .name = "cursor_left", .index = 14 }, .{ .name = "cursor_mem_address", .index = 15 },
    .{ .name = "cursor_normal", .index = 16 }, .{ .name = "cursor_right", .index = 17 },
    .{ .name = "cursor_to_ll", .index = 18 }, .{ .name = "cursor_up", .index = 19 },
    .{ .name = "cursor_visible", .index = 20 }, .{ .name = "delete_character", .index = 21 },
    .{ .name = "delete_line", .index = 22 }, .{ .name = "dis_status_line", .index = 23 },
    .{ .name = "down_half_line", .index = 24 }, .{ .name = "enter_alt_charset_mode", .index = 25 },
    .{ .name = "enter_blink_mode", .index = 26 }, .{ .name = "enter_bold_mode", .index = 27 },
    .{ .name = "enter_ca_mode", .index = 28 }, .{ .name = "enter_delete_mode", .index = 29 },
    .{ .name = "enter_dim_mode", .index = 30 }, .{ .name = "enter_insert_mode", .index = 31 },
    .{ .name = "enter_secure_mode", .index = 32 }, .{ .name = "enter_protected_mode", .index = 33 },
    .{ .name = "enter_reverse_mode", .index = 34 }, .{ .name = "enter_standout_mode", .index = 35 },
    .{ .name = "enter_underline_mode", .index = 36 }, .{ .name = "erase_chars", .index = 37 },
    .{ .name = "exit_alt_charset_mode", .index = 38 }, .{ .name = "exit_attribute_mode", .index = 39 },
    .{ .name = "exit_ca_mode", .index = 40 }, .{ .name = "exit_delete_mode", .index = 41 },
    .{ .name = "exit_insert_mode", .index = 42 }, .{ .name = "exit_standout_mode", .index = 43 },
    .{ .name = "exit_underline_mode", .index = 44 }, .{ .name = "flash_screen", .index = 45 },
    .{ .name = "form_feed", .index = 46 }, .{ .name = "from_status_line", .index = 47 },
    .{ .name = "init_1string", .index = 48 }, .{ .name = "init_2string", .index = 49 },
    .{ .name = "init_3string", .index = 50 }, .{ .name = "init_file", .index = 51 },
    .{ .name = "insert_character", .index = 52 }, .{ .name = "insert_line", .index = 53 },
    .{ .name = "insert_padding", .index = 54 }, .{ .name = "key_backspace", .index = 55 },
    .{ .name = "key_catab", .index = 56 }, .{ .name = "key_clear", .index = 57 },
    .{ .name = "key_ctab", .index = 58 }, .{ .name = "key_dc", .index = 59 },
    .{ .name = "key_dl", .index = 60 }, .{ .name = "key_down", .index = 61 },
    .{ .name = "key_eic", .index = 62 }, .{ .name = "key_eol", .index = 63 },
    .{ .name = "key_eos", .index = 64 }, .{ .name = "key_f0", .index = 65 },
    .{ .name = "key_f1", .index = 66 }, .{ .name = "key_f10", .index = 67 },
    .{ .name = "key_f2", .index = 68 }, .{ .name = "key_f3", .index = 69 },
    .{ .name = "key_f4", .index = 70 }, .{ .name = "key_f5", .index = 71 },
    .{ .name = "key_f6", .index = 72 }, .{ .name = "key_f7", .index = 73 },
    .{ .name = "key_f8", .index = 74 }, .{ .name = "key_f9", .index = 75 },
    .{ .name = "key_home", .index = 76 }, .{ .name = "key_ic", .index = 77 },
    .{ .name = "key_il", .index = 78 }, .{ .name = "key_left", .index = 79 },
    .{ .name = "key_ll", .index = 80 }, .{ .name = "key_npage", .index = 81 },
    .{ .name = "key_ppage", .index = 82 }, .{ .name = "key_right", .index = 83 },
    .{ .name = "key_sf", .index = 84 }, .{ .name = "key_sr", .index = 85 },
    .{ .name = "key_stab", .index = 86 }, .{ .name = "key_up", .index = 87 },
    .{ .name = "keypad_local", .index = 88 }, .{ .name = "keypad_xmit", .index = 89 },
    .{ .name = "lab_f0", .index = 90 }, .{ .name = "lab_f1", .index = 91 },
    .{ .name = "lab_f10", .index = 92 }, .{ .name = "lab_f2", .index = 93 },
    .{ .name = "lab_f3", .index = 94 }, .{ .name = "lab_f4", .index = 95 },
    .{ .name = "lab_f5", .index = 96 }, .{ .name = "lab_f6", .index = 97 },
    .{ .name = "lab_f7", .index = 98 }, .{ .name = "lab_f8", .index = 99 },
    .{ .name = "lab_f9", .index = 100 }, .{ .name = "meta_off", .index = 101 },
    .{ .name = "meta_on", .index = 102 }, .{ .name = "newline", .index = 103 },
    .{ .name = "pad_char", .index = 104 }, .{ .name = "parm_dch", .index = 105 },
    .{ .name = "parm_delete_line", .index = 106 }, .{ .name = "parm_down_cursor", .index = 107 },
    .{ .name = "parm_ich", .index = 108 }, .{ .name = "parm_index", .index = 109 },
    .{ .name = "parm_insert_line", .index = 110 }, .{ .name = "parm_left_cursor", .index = 111 },
    .{ .name = "parm_right_cursor", .index = 112 }, .{ .name = "parm_rindex", .index = 113 },
    .{ .name = "parm_up_cursor", .index = 114 }, .{ .name = "pkey_key", .index = 115 },
    .{ .name = "pkey_local", .index = 116 }, .{ .name = "pkey_xmit", .index = 117 },
    .{ .name = "print_screen", .index = 118 }, .{ .name = "prtr_off", .index = 119 },
    .{ .name = "prtr_on", .index = 120 }, .{ .name = "repeat_char", .index = 121 },
    .{ .name = "reset_1string", .index = 122 }, .{ .name = "reset_2string", .index = 123 },
    .{ .name = "reset_3string", .index = 124 }, .{ .name = "reset_file", .index = 125 },
    .{ .name = "restore_cursor", .index = 126 }, .{ .name = "row_address", .index = 127 },
    .{ .name = "save_cursor", .index = 128 }, .{ .name = "scroll_forward", .index = 129 },
    .{ .name = "scroll_reverse", .index = 130 }, .{ .name = "set_attributes", .index = 131 },
    .{ .name = "set_tab", .index = 132 }, .{ .name = "set_window", .index = 133 },
    .{ .name = "tab", .index = 134 }, .{ .name = "to_status_line", .index = 135 },
    .{ .name = "underline_char", .index = 136 }, .{ .name = "up_half_line", .index = 137 },
    .{ .name = "init_prog", .index = 138 }, .{ .name = "key_a1", .index = 139 },
    .{ .name = "key_a3", .index = 140 }, .{ .name = "key_b2", .index = 141 },
    .{ .name = "key_c1", .index = 142 }, .{ .name = "key_c3", .index = 143 },
    .{ .name = "prtr_non", .index = 144 }, .{ .name = "char_padding", .index = 145 },
    .{ .name = "acs_chars", .index = 146 }, .{ .name = "plab_norm", .index = 147 },
    .{ .name = "key_btab", .index = 148 }, .{ .name = "enter_xon_mode", .index = 149 },
    .{ .name = "exit_xon_mode", .index = 150 }, .{ .name = "enter_am_mode", .index = 151 },
    .{ .name = "exit_am_mode", .index = 152 }, .{ .name = "xon_character", .index = 153 },
    .{ .name = "xoff_character", .index = 154 }, .{ .name = "ena_acs", .index = 155 },
    .{ .name = "label_on", .index = 156 }, .{ .name = "label_off", .index = 157 },
    .{ .name = "key_beg", .index = 158 }, .{ .name = "key_cancel", .index = 159 },
    .{ .name = "key_close", .index = 160 }, .{ .name = "key_command", .index = 161 },
    .{ .name = "key_copy", .index = 162 }, .{ .name = "key_create", .index = 163 },
    .{ .name = "key_end", .index = 164 }, .{ .name = "key_enter", .index = 165 },
    .{ .name = "key_exit", .index = 166 }, .{ .name = "key_find", .index = 167 },
    .{ .name = "key_help", .index = 168 }, .{ .name = "key_mark", .index = 169 },
    .{ .name = "key_message", .index = 170 }, .{ .name = "key_move", .index = 171 },
    .{ .name = "key_next", .index = 172 }, .{ .name = "key_open", .index = 173 },
    .{ .name = "key_options", .index = 174 }, .{ .name = "key_previous", .index = 175 },
    .{ .name = "key_print", .index = 176 }, .{ .name = "key_redo", .index = 177 },
    .{ .name = "key_reference", .index = 178 }, .{ .name = "key_refresh", .index = 179 },
    .{ .name = "key_replace", .index = 180 }, .{ .name = "key_restart", .index = 181 },
    .{ .name = "key_resume", .index = 182 }, .{ .name = "key_save", .index = 183 },
    .{ .name = "key_suspend", .index = 184 }, .{ .name = "key_undo", .index = 185 },
    .{ .name = "key_sbeg", .index = 186 }, .{ .name = "key_scancel", .index = 187 },
    .{ .name = "key_scommand", .index = 188 }, .{ .name = "key_scopy", .index = 189 },
    .{ .name = "key_screate", .index = 190 }, .{ .name = "key_sdc", .index = 191 },
    .{ .name = "key_sdl", .index = 192 }, .{ .name = "key_select", .index = 193 },
    .{ .name = "key_send", .index = 194 }, .{ .name = "key_seol", .index = 195 },
    .{ .name = "key_sexit", .index = 196 }, .{ .name = "key_sfind", .index = 197 },
    .{ .name = "key_shelp", .index = 198 }, .{ .name = "key_shome", .index = 199 },
    .{ .name = "key_sic", .index = 200 }, .{ .name = "key_sleft", .index = 201 },
    .{ .name = "key_smessage", .index = 202 }, .{ .name = "key_smove", .index = 203 },
    .{ .name = "key_snext", .index = 204 }, .{ .name = "key_soptions", .index = 205 },
    .{ .name = "key_sprevious", .index = 206 }, .{ .name = "key_sprint", .index = 207 },
    .{ .name = "key_sredo", .index = 208 }, .{ .name = "key_sreplace", .index = 209 },
    .{ .name = "key_sright", .index = 210 }, .{ .name = "key_srsume", .index = 211 },
    .{ .name = "key_ssave", .index = 212 }, .{ .name = "key_ssuspend", .index = 213 },
    .{ .name = "key_sundo", .index = 214 }, .{ .name = "req_for_input", .index = 215 },
    .{ .name = "key_f11", .index = 216 }, .{ .name = "key_f12", .index = 217 },
    .{ .name = "key_f13", .index = 218 }, .{ .name = "key_f14", .index = 219 },
    .{ .name = "key_f15", .index = 220 }, .{ .name = "key_f16", .index = 221 },
    .{ .name = "key_f17", .index = 222 }, .{ .name = "key_f18", .index = 223 },
    .{ .name = "key_f19", .index = 224 }, .{ .name = "key_f20", .index = 225 },
    .{ .name = "key_f21", .index = 226 }, .{ .name = "key_f22", .index = 227 },
    .{ .name = "key_f23", .index = 228 }, .{ .name = "key_f24", .index = 229 },
    .{ .name = "key_f25", .index = 230 }, .{ .name = "key_f26", .index = 231 },
    .{ .name = "key_f27", .index = 232 }, .{ .name = "key_f28", .index = 233 },
    .{ .name = "key_f29", .index = 234 }, .{ .name = "key_f30", .index = 235 },
    .{ .name = "key_f31", .index = 236 }, .{ .name = "key_f32", .index = 237 },
    .{ .name = "key_f33", .index = 238 }, .{ .name = "key_f34", .index = 239 },
    .{ .name = "key_f35", .index = 240 }, .{ .name = "key_f36", .index = 241 },
    .{ .name = "key_f37", .index = 242 }, .{ .name = "key_f38", .index = 243 },
    .{ .name = "key_f39", .index = 244 }, .{ .name = "key_f40", .index = 245 },
    .{ .name = "key_f41", .index = 246 }, .{ .name = "key_f42", .index = 247 },
    .{ .name = "key_f43", .index = 248 }, .{ .name = "key_f44", .index = 249 },
    .{ .name = "key_f45", .index = 250 }, .{ .name = "key_f46", .index = 251 },
    .{ .name = "key_f47", .index = 252 }, .{ .name = "key_f48", .index = 253 },
    .{ .name = "key_f49", .index = 254 }, .{ .name = "key_f50", .index = 255 },
    .{ .name = "key_f51", .index = 256 }, .{ .name = "key_f52", .index = 257 },
    .{ .name = "key_f53", .index = 258 }, .{ .name = "key_f54", .index = 259 },
    .{ .name = "key_f55", .index = 260 }, .{ .name = "key_f56", .index = 261 },
    .{ .name = "key_f57", .index = 262 }, .{ .name = "key_f58", .index = 263 },
    .{ .name = "key_f59", .index = 264 }, .{ .name = "key_f60", .index = 265 },
    .{ .name = "key_f61", .index = 266 }, .{ .name = "key_f62", .index = 267 },
    .{ .name = "key_f63", .index = 268 }, .{ .name = "clr_bol", .index = 269 },
    .{ .name = "clear_margins", .index = 270 }, .{ .name = "set_left_margin", .index = 271 },
    .{ .name = "set_right_margin", .index = 272 }, .{ .name = "label_format", .index = 273 },
    .{ .name = "set_clock", .index = 274 }, .{ .name = "display_clock", .index = 275 },
    .{ .name = "remove_clock", .index = 276 }, .{ .name = "create_window", .index = 277 },
    .{ .name = "goto_window", .index = 278 }, .{ .name = "hangup", .index = 279 },
    .{ .name = "dial_phone", .index = 280 }, .{ .name = "quick_dial", .index = 281 },
    .{ .name = "tone", .index = 282 }, .{ .name = "pulse", .index = 283 },
    .{ .name = "flash_hook", .index = 284 }, .{ .name = "fixed_pause", .index = 285 },
    .{ .name = "wait_tone", .index = 286 }, .{ .name = "user0", .index = 287 },
    .{ .name = "user1", .index = 288 }, .{ .name = "user2", .index = 289 },
    .{ .name = "user3", .index = 290 }, .{ .name = "user4", .index = 291 },
    .{ .name = "user5", .index = 292 }, .{ .name = "user6", .index = 293 },
    .{ .name = "user7", .index = 294 }, .{ .name = "user8", .index = 295 },
    .{ .name = "user9", .index = 296 }, .{ .name = "orig_pair", .index = 297 },
    .{ .name = "orig_colors", .index = 298 }, .{ .name = "initialize_color", .index = 299 },
    .{ .name = "initialize_pair", .index = 300 }, .{ .name = "set_color_pair", .index = 301 },
    .{ .name = "set_foreground", .index = 302 }, .{ .name = "set_background", .index = 303 },
    .{ .name = "change_char_pitch", .index = 304 }, .{ .name = "change_line_pitch", .index = 305 },
    .{ .name = "change_res_horz", .index = 306 }, .{ .name = "change_res_vert", .index = 307 },
    .{ .name = "define_char", .index = 308 }, .{ .name = "enter_doublewide_mode", .index = 309 },
    .{ .name = "enter_draft_quality", .index = 310 }, .{ .name = "enter_italics_mode", .index = 311 },
    .{ .name = "enter_leftward_mode", .index = 312 }, .{ .name = "enter_micro_mode", .index = 313 },
    .{ .name = "enter_near_letter_quality", .index = 314 }, .{ .name = "enter_normal_quality", .index = 315 },
    .{ .name = "enter_shadow_mode", .index = 316 }, .{ .name = "enter_subscript_mode", .index = 317 },
    .{ .name = "enter_superscript_mode", .index = 318 }, .{ .name = "enter_upward_mode", .index = 319 },
    .{ .name = "exit_doublewide_mode", .index = 320 }, .{ .name = "exit_italics_mode", .index = 321 },
    .{ .name = "exit_leftward_mode", .index = 322 }, .{ .name = "exit_micro_mode", .index = 323 },
    .{ .name = "exit_shadow_mode", .index = 324 }, .{ .name = "exit_subscript_mode", .index = 325 },
    .{ .name = "exit_superscript_mode", .index = 326 }, .{ .name = "exit_upward_mode", .index = 327 },
    .{ .name = "micro_column_address", .index = 328 }, .{ .name = "micro_down", .index = 329 },
    .{ .name = "micro_left", .index = 330 }, .{ .name = "micro_right", .index = 331 },
    .{ .name = "micro_row_address", .index = 332 }, .{ .name = "micro_up", .index = 333 },
    .{ .name = "order_of_pins", .index = 334 }, .{ .name = "parm_down_micro", .index = 335 },
    .{ .name = "parm_left_micro", .index = 336 }, .{ .name = "parm_right_micro", .index = 337 },
    .{ .name = "parm_up_micro", .index = 338 }, .{ .name = "select_char_set", .index = 339 },
    .{ .name = "set_bottom_margin", .index = 340 }, .{ .name = "set_bottom_margin_parm", .index = 341 },
    .{ .name = "set_left_margin_parm", .index = 342 }, .{ .name = "set_right_margin_parm", .index = 343 },
    .{ .name = "set_top_margin", .index = 344 }, .{ .name = "set_top_margin_parm", .index = 345 },
    .{ .name = "start_bit_image", .index = 346 }, .{ .name = "start_char_set_def", .index = 347 },
    .{ .name = "stop_bit_image", .index = 348 }, .{ .name = "stop_char_set_def", .index = 349 },
    .{ .name = "subscript_characters", .index = 350 }, .{ .name = "superscript_characters", .index = 351 },
    .{ .name = "these_cause_cr", .index = 352 }, .{ .name = "zero_motion", .index = 353 },
    .{ .name = "char_set_names", .index = 354 }, .{ .name = "key_mouse", .index = 355 },
    .{ .name = "mouse_info", .index = 356 }, .{ .name = "req_mouse_pos", .index = 357 },
    .{ .name = "get_mouse", .index = 358 }, .{ .name = "set_a_foreground", .index = 359 },
    .{ .name = "set_a_background", .index = 360 }, .{ .name = "pkey_plab", .index = 361 },
    .{ .name = "device_type", .index = 362 }, .{ .name = "code_set_init", .index = 363 },
    .{ .name = "set0_des_seq", .index = 364 }, .{ .name = "set1_des_seq", .index = 365 },
    .{ .name = "set2_des_seq", .index = 366 }, .{ .name = "set3_des_seq", .index = 367 },
    .{ .name = "set_lr_margin", .index = 368 }, .{ .name = "set_tb_margin", .index = 369 },
    .{ .name = "bit_image_repeat", .index = 370 }, .{ .name = "bit_image_newline", .index = 371 },
    .{ .name = "bit_image_carriage_return", .index = 372 }, .{ .name = "color_names", .index = 373 },
    .{ .name = "define_bit_image_region", .index = 374 }, .{ .name = "end_bit_image_region", .index = 375 },
    .{ .name = "set_color_band", .index = 376 }, .{ .name = "set_page_length", .index = 377 },
    .{ .name = "display_pc_char", .index = 378 }, .{ .name = "enter_pc_charset_mode", .index = 379 },
    .{ .name = "exit_pc_charset_mode", .index = 380 }, .{ .name = "enter_scancode_mode", .index = 381 },
    .{ .name = "exit_scancode_mode", .index = 382 }, .{ .name = "pc_term_options", .index = 383 },
    .{ .name = "scancode_escape", .index = 384 }, .{ .name = "alt_scancode_esc", .index = 385 },
    .{ .name = "enter_horizontal_hl_mode", .index = 386 }, .{ .name = "enter_left_hl_mode", .index = 387 },
    .{ .name = "enter_low_hl_mode", .index = 388 }, .{ .name = "enter_right_hl_mode", .index = 389 },
    .{ .name = "enter_top_hl_mode", .index = 390 }, .{ .name = "enter_vertical_hl_mode", .index = 391 },
    .{ .name = "set_a_attributes", .index = 392 }, .{ .name = "set_pglen_inch", .index = 393 },
    .{ .name = "termcap_init2", .index = 394 }, .{ .name = "termcap_reset", .index = 395 },
    .{ .name = "linefeed_if_not_lf", .index = 396 }, .{ .name = "backspace_if_not_bs", .index = 397 },
    .{ .name = "other_non_function_keys", .index = 398 }, .{ .name = "arrow_key_map", .index = 399 },
    .{ .name = "acs_ulcorner", .index = 400 }, .{ .name = "acs_llcorner", .index = 401 },
    .{ .name = "acs_urcorner", .index = 402 }, .{ .name = "acs_lrcorner", .index = 403 },
    .{ .name = "acs_ltee", .index = 404 }, .{ .name = "acs_rtee", .index = 405 },
    .{ .name = "acs_btee", .index = 406 }, .{ .name = "acs_ttee", .index = 407 },
    .{ .name = "acs_hline", .index = 408 }, .{ .name = "acs_vline", .index = 409 },
    .{ .name = "acs_plus", .index = 410 }, .{ .name = "memory_lock", .index = 411 },
    .{ .name = "memory_unlock", .index = 412 }, .{ .name = "box_chars_1", .index = 413 },
};

// zig fmt: on

// ---------------------------------------------------------------------------
// Capability publishing
// ---------------------------------------------------------------------------

fn capIndex(comptime name: []const u8, comptime kind: parse.CapKind) usize {
    const cap = comptime parse.lookupCap(name) orelse @compileError("missing capability " ++ name);
    if (cap.kind != kind) @compileError("capability '" ++ name ++ "' is not a " ++ @tagName(kind));
    return cap.index;
}

/// Termcap's PC, from the pad_char capability.
const pad_index = capIndex("pad", .string);
/// Termcap's UP, from the cursor_up capability.
const cursor_up_index = capIndex("cuu1", .string);
/// Termcap's BC, from cursor_left when it is not a plain backspace.
const cursor_left_index = capIndex("cub1", .string);

/// A capability string as C's char *: the entry's NUL-terminated bytes.
fn capString(term: *const Termtype, index: usize) ?[*:0]u8 {
    const bytes = term.stringBytes(index) orelse return null;
    return @ptrCast(@constCast(bytes.ptr));
}

extern "c" fn cfgetospeed(termios_p: *const std.c.termios) std.c.speed_t;

fn speedValue(speed: std.c.speed_t) c_int {
    return switch (@typeInfo(std.c.speed_t)) {
        .@"enum" => @intCast(@backingInt(speed)),
        else => @intCast(speed),
    };
}

/// ospeed: the termios output speed of `fd`, 0 when it is not a tty.
fn outputSpeed(fd: std.posix.fd_t) c_short {
    var tty: std.c.termios = undefined;
    if (std.c.tcgetattr(fd, &tty) != 0) return 0;
    return @truncate(speedValue(cfgetospeed(&tty)));
}

/// C termcap BC: cursor_left unless it is a plain backspace.
fn backspaceCap(term: *const Termtype) ?[*:0]u8 {
    const left = capString(term, cursor_left_index) orelse return null;
    if (std.mem.eql(u8, std.mem.span(left), "\x08")) return null;
    return left;
}

/// Refresh every capability variable and the termcap globals from `sp`'s
/// terminal, or reset them to the absent values when there is none.
/// setupterm, set_curterm and restartterm in src/cabi/tinfoquery.zig call
/// this after changing the installed entry; `publish` calls it on screen
/// selection.
pub fn publishTerm(sp: ?*Screen) void {
    SP = if (sp) |value| @ptrCast(value) else null;
    const term: ?*const Termtype = if (sp) |current|
        (if (current.termtype) |*value| value else null)
    else
        null;

    if (term) |value| {
        inline for (bool_caps) |cap| {
            @field(@This(), cap.name) = if (value.booleans[cap.index].isTrue()) 1 else 0;
        }
        inline for (num_caps) |cap| {
            @field(@This(), cap.name) = @as(c_short, @truncate(value.numbers[cap.index]));
        }
        inline for (str_caps) |cap| {
            @field(@This(), cap.name) = capString(value, cap.index);
        }
        PC = if (capString(value, pad_index)) |pad| @as(i8, @bitCast(pad[0])) else 0;
        UP = capString(value, cursor_up_index);
        BC = backspaceCap(value);
        ospeed = outputSpeed(sp.?.output_fd);
        return;
    }

    inline for (bool_caps) |cap| {
        @field(@This(), cap.name) = 0;
    }
    inline for (num_caps) |cap| {
        @field(@This(), cap.name) = -1;
    }
    inline for (str_caps) |cap| {
        @field(@This(), cap.name) = null;
    }
    PC = 0;
    UP = null;
    BC = null;
    ospeed = 0;
}

const testing = std.testing;

test "publish mirrors the current screen into the public variables" {
    const lifecycle = @import("../core/lifecycle.zig");
    const setup = @import("../tinfo/setup.zig");
    const env: setup.Env = .{ .pairs = &.{
        .{ .name = "TERM", .value = "xterm" },
    } };

    const sp = try lifecycle.setupScreen(testing.allocator, testing.io, env, .{});
    defer lifecycle.delscreen(sp);

    publish(sp);
    try testing.expectEqual(@as(c_int, 24), LINES);
    try testing.expectEqual(@as(c_int, 80), COLS);
    try testing.expect(stdscr != null);
    try testing.expectEqual(@as(?*WINDOW, @ptrCast(sp.stdscr.?)), stdscr);
    try testing.expectEqual(@as(c_int, 8), TABSIZE);
    try testing.expect(cur_term != null);
    try testing.expect(std.mem.startsWith(u8, &ttytype, "xterm"));

    publish(null);
    try testing.expectEqual(@as(c_int, 0), LINES);
    try testing.expectEqual(@as(c_int, 0), COLS);
    try testing.expectEqual(@as(?*WINDOW, null), stdscr);
    try testing.expectEqual(@as(?*anyopaque, null), cur_term);
    try testing.expectEqual(@as(u8, 0), ttytype[0]);
    // Process globals survive losing the screen, as in C.
    try testing.expectEqual(@as(c_int, 8), TABSIZE);
    try testing.expectEqual(@as(c_int, 1000), ESCDELAY);
}

test "acs_map carries the ASCII fallback for the line-drawing entries" {
    try testing.expectEqual(@as(chtype, '+'), acs_map['l']);
    try testing.expectEqual(@as(chtype, '-'), acs_map['q']);
    try testing.expectEqual(@as(chtype, '|'), acs_map['x']);
    try testing.expectEqual(@as(chtype, 'A'), acs_map['A']);
}

test "wide ACS map carries the Unicode defaults" {
    try testing.expectEqual(@as(?*cell.cchar_t, &wacs_map[0]), _nc_wacs);
    try testing.expectEqual(@as(cell.wchar_t, 0x250c), wacs_map['l'].chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 0x2500), wacs_map['q'].chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 0x23ba), wacs_map['o'].chars[0]);
    try testing.expectEqual(@as(cell.wchar_t, 0x256c), wacs_map['E'].chars[0]);
    try testing.expectEqual(@as(cabi.attr_t, 0), wacs_map['l'].attr);
    try testing.expectEqual(@as(c_int, 0), wacs_map['l'].ext_color);
    // Codes the C table does not name stay zero.
    try testing.expectEqual(@as(cell.wchar_t, 0), wacs_map['c'].chars[0]);
}

test "tinfo fkeys table mirrors the key list and is zero terminated" {
    try testing.expectEqual(tries.terminfo_keys.len + 1, _nc_tinfo_fkeys.len);
    try testing.expectEqual(@as(c_uint, 139), _nc_tinfo_fkeys[0].offset);
    try testing.expectEqual(
        @as(chtype, @intCast(tries.terminfo_keys[0].keycode)),
        _nc_tinfo_fkeys[0].code,
    );
    const last = _nc_tinfo_fkeys.len - 1;
    try testing.expectEqual(@as(c_uint, 0), _nc_tinfo_fkeys[last].offset);
    try testing.expectEqual(@as(chtype, 0), _nc_tinfo_fkeys[last].code);
}

test "publishTerm mirrors the entry into the capability variables" {
    const lifecycle = @import("../core/lifecycle.zig");
    const sp = try screen.newterm(testing.allocator, 4, 6);
    defer {
        lifecycle.setCurrentScreen(null);
        screen.delscreen(sp);
    }
    lifecycle.setCurrentScreen(sp);

    sp.termtype = .{ .names = "caps-term" };
    const term = &sp.termtype.?;
    term.booleans[capIndex("am", .boolean)] = .on;
    term.numbers[capIndex("cols", .number)] = 132;
    term.strings[capIndex("cup", .string)] = .{ .value = "\x1b[%i%p1%d;%p2%dH" };
    term.strings[capIndex("pad", .string)] = .{ .value = "*" };
    term.strings[capIndex("cuu1", .string)] = .{ .value = "\x1b[A" };
    term.strings[capIndex("cub1", .string)] = .{ .value = "\x1b[D" };

    publishTerm(sp);
    try testing.expectEqual(@as(NCURSES_SBOOL, 1), auto_right_margin);
    try testing.expectEqual(@as(c_short, 132), columns);
    try testing.expectEqualStrings("\x1b[%i%p1%d;%p2%dH", std.mem.span(cursor_address.?));
    try testing.expectEqual(@as(i8, '*'), PC);
    try testing.expectEqualStrings("\x1b[A", std.mem.span(UP.?));
    try testing.expectEqualStrings("\x1b[D", std.mem.span(BC.?));

    // Absent bool, cancelled number and string, and a plain backspace.
    term.booleans[capIndex("am", .boolean)] = .absent;
    term.numbers[capIndex("colors", .number)] = termtype.CANCELLED_NUMERIC;
    term.strings[capIndex("clear", .string)] = .cancelled;
    term.strings[capIndex("cub1", .string)] = .{ .value = "\x08" };
    publishTerm(sp);
    try testing.expectEqual(@as(NCURSES_SBOOL, 0), auto_right_margin);
    try testing.expectEqual(@as(c_short, -2), max_colors);
    try testing.expectEqual(@as(?[*:0]u8, null), clear_screen);
    try testing.expectEqual(@as(?[*:0]u8, null), BC);

    // The C name/code tables are complete and null terminated.
    try testing.expectEqualStrings("am", std.mem.span(boolnames[1].?));
    try testing.expectEqualStrings("auto_right_margin", std.mem.span(boolfnames[1].?));
    try testing.expectEqualStrings("am", std.mem.span(boolcodes[1].?));
    try testing.expectEqualStrings("cup", std.mem.span(strnames[capIndex("cup", .string)].?));
    try testing.expectEqual(@as(?[*:0]const u8, null), strnames[termtype.STRCOUNT]);

    publishTerm(null);
    try testing.expectEqual(@as(?[*:0]u8, null), cursor_normal);
    try testing.expectEqual(@as(c_short, 0), ospeed);
    try testing.expectEqual(@as(?*anyopaque, null), SP);
    try testing.expectEqual(@as(NCURSES_SBOOL, 0), auto_right_margin);
    try testing.expectEqual(@as(c_short, -1), columns);
}

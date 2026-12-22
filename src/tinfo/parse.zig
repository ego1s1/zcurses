//! Terminfo source parser and `use=`/`tc=` resolver.
//!
//! Ports the subset of ncurses `ncurses/tinfo/parse_entry.c` and the merge
//! logic from `comp_parse.c`/`alloc_entry.c` needed to turn source text into
//! a parsed source shape and then into a compiled-shaped `Termtype`.
//!
//! The parsed source shape (`ParsedEntry`) keeps capability names, decoded
//! values, source order, `use=`/`tc=` references, and extended capabilities
//! separate from the fixed arrays of `Termtype`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tt = @import("termtype.zig");
const scan = @import("scan.zig");

pub const Termtype = tt.Termtype;

/// Standard capability classification.
pub const CapKind = enum {
    boolean,
    number,
    string,
};

/// Classification of a source capability, including the source's
/// `@` cancellation and obsolete capability forms.
pub const Classification = enum {
    boolean,
    number,
    string,
    cancelled,
    obsolete,
};

/// Write limits from ncurses' generated term.h (BOOLWRITE/NUMWRITE/STRWRITE).
/// Capabilities at or past these indexes are obsolete legacy capabilities.
pub const BOOLWRITE: u16 = 37;
pub const NUMWRITE: u16 = 33;
pub const STRWRITE: u16 = 394;

pub const CapRef = struct {
    kind: CapKind,
    index: u16,
    obsolete: bool,
};

const CapRow = struct {
    name: []const u8,
    kind: CapKind,
    index: u16,
};

// Generated from ncurses include/Caps and include/Caps-ncurses using the same
// selection and ordering rules as include/MKterm.h.awk.in (columns: long name,
// short name, type, index; infoalias entries mapped to their targets).
const cap_rows = [_]CapRow{
    .{ .name = "OTG1", .kind = .string, .index = 402 },
    .{ .name = "OTG2", .kind = .string, .index = 400 },
    .{ .name = "OTG3", .kind = .string, .index = 401 },
    .{ .name = "OTG4", .kind = .string, .index = 403 },
    .{ .name = "OTGC", .kind = .string, .index = 410 },
    .{ .name = "OTGD", .kind = .string, .index = 407 },
    .{ .name = "OTGH", .kind = .string, .index = 408 },
    .{ .name = "OTGL", .kind = .string, .index = 405 },
    .{ .name = "OTGR", .kind = .string, .index = 404 },
    .{ .name = "OTGU", .kind = .string, .index = 406 },
    .{ .name = "OTGV", .kind = .string, .index = 409 },
    .{ .name = "OTMT", .kind = .boolean, .index = 40 },
    .{ .name = "OTNL", .kind = .boolean, .index = 41 },
    .{ .name = "OTbc", .kind = .string, .index = 397 },
    .{ .name = "OTbs", .kind = .boolean, .index = 37 },
    .{ .name = "OTdB", .kind = .number, .index = 36 },
    .{ .name = "OTdC", .kind = .number, .index = 34 },
    .{ .name = "OTdN", .kind = .number, .index = 35 },
    .{ .name = "OTdT", .kind = .number, .index = 37 },
    .{ .name = "OTi2", .kind = .string, .index = 394 },
    .{ .name = "OTkn", .kind = .number, .index = 38 },
    .{ .name = "OTko", .kind = .string, .index = 398 },
    .{ .name = "OTma", .kind = .string, .index = 399 },
    .{ .name = "OTnc", .kind = .boolean, .index = 39 },
    .{ .name = "OTnl", .kind = .string, .index = 396 },
    .{ .name = "OTns", .kind = .boolean, .index = 38 },
    .{ .name = "OTpt", .kind = .boolean, .index = 42 },
    .{ .name = "OTrs", .kind = .string, .index = 395 },
    .{ .name = "OTug", .kind = .number, .index = 33 },
    .{ .name = "OTxr", .kind = .boolean, .index = 43 },
    .{ .name = "acs_btee", .kind = .string, .index = 406 },
    .{ .name = "acs_chars", .kind = .string, .index = 146 },
    .{ .name = "acs_hline", .kind = .string, .index = 408 },
    .{ .name = "acs_llcorner", .kind = .string, .index = 401 },
    .{ .name = "acs_lrcorner", .kind = .string, .index = 403 },
    .{ .name = "acs_ltee", .kind = .string, .index = 404 },
    .{ .name = "acs_plus", .kind = .string, .index = 410 },
    .{ .name = "acs_rtee", .kind = .string, .index = 405 },
    .{ .name = "acs_ttee", .kind = .string, .index = 407 },
    .{ .name = "acs_ulcorner", .kind = .string, .index = 400 },
    .{ .name = "acs_urcorner", .kind = .string, .index = 402 },
    .{ .name = "acs_vline", .kind = .string, .index = 409 },
    .{ .name = "acsc", .kind = .string, .index = 146 },
    .{ .name = "alt_scancode_esc", .kind = .string, .index = 385 },
    .{ .name = "am", .kind = .boolean, .index = 1 },
    .{ .name = "arrow_key_map", .kind = .string, .index = 399 },
    .{ .name = "auto_left_margin", .kind = .boolean, .index = 0 },
    .{ .name = "auto_right_margin", .kind = .boolean, .index = 1 },
    .{ .name = "back_color_erase", .kind = .boolean, .index = 28 },
    .{ .name = "back_tab", .kind = .string, .index = 0 },
    .{ .name = "backspace_delay", .kind = .number, .index = 36 },
    .{ .name = "backspace_if_not_bs", .kind = .string, .index = 397 },
    .{ .name = "backspaces_with_bs", .kind = .boolean, .index = 37 },
    .{ .name = "bce", .kind = .boolean, .index = 28 },
    .{ .name = "bel", .kind = .string, .index = 1 },
    .{ .name = "bell", .kind = .string, .index = 1 },
    .{ .name = "bicr", .kind = .string, .index = 372 },
    .{ .name = "binel", .kind = .string, .index = 371 },
    .{ .name = "birep", .kind = .string, .index = 370 },
    .{ .name = "bit_image_carriage_return", .kind = .string, .index = 372 },
    .{ .name = "bit_image_entwining", .kind = .number, .index = 31 },
    .{ .name = "bit_image_newline", .kind = .string, .index = 371 },
    .{ .name = "bit_image_repeat", .kind = .string, .index = 370 },
    .{ .name = "bit_image_type", .kind = .number, .index = 32 },
    .{ .name = "bitwin", .kind = .number, .index = 31 },
    .{ .name = "bitype", .kind = .number, .index = 32 },
    .{ .name = "blink", .kind = .string, .index = 26 },
    .{ .name = "bold", .kind = .string, .index = 27 },
    .{ .name = "box1", .kind = .string, .index = 413 },
    .{ .name = "box_chars_1", .kind = .string, .index = 413 },
    .{ .name = "btns", .kind = .number, .index = 30 },
    .{ .name = "buffer_capacity", .kind = .number, .index = 16 },
    .{ .name = "bufsz", .kind = .number, .index = 16 },
    .{ .name = "buttons", .kind = .number, .index = 30 },
    .{ .name = "bw", .kind = .boolean, .index = 0 },
    .{ .name = "can_change", .kind = .boolean, .index = 27 },
    .{ .name = "carriage_return", .kind = .string, .index = 2 },
    .{ .name = "carriage_return_delay", .kind = .number, .index = 34 },
    .{ .name = "cbt", .kind = .string, .index = 0 },
    .{ .name = "ccc", .kind = .boolean, .index = 27 },
    .{ .name = "ceol_standout_glitch", .kind = .boolean, .index = 3 },
    .{ .name = "change_char_pitch", .kind = .string, .index = 304 },
    .{ .name = "change_line_pitch", .kind = .string, .index = 305 },
    .{ .name = "change_res_horz", .kind = .string, .index = 306 },
    .{ .name = "change_res_vert", .kind = .string, .index = 307 },
    .{ .name = "change_scroll_region", .kind = .string, .index = 3 },
    .{ .name = "char_padding", .kind = .string, .index = 145 },
    .{ .name = "char_set_names", .kind = .string, .index = 354 },
    .{ .name = "chr", .kind = .string, .index = 306 },
    .{ .name = "chts", .kind = .boolean, .index = 23 },
    .{ .name = "civis", .kind = .string, .index = 13 },
    .{ .name = "clear", .kind = .string, .index = 5 },
    .{ .name = "clear_all_tabs", .kind = .string, .index = 4 },
    .{ .name = "clear_margins", .kind = .string, .index = 270 },
    .{ .name = "clear_screen", .kind = .string, .index = 5 },
    .{ .name = "clr_bol", .kind = .string, .index = 269 },
    .{ .name = "clr_eol", .kind = .string, .index = 6 },
    .{ .name = "clr_eos", .kind = .string, .index = 7 },
    .{ .name = "cmdch", .kind = .string, .index = 9 },
    .{ .name = "cnorm", .kind = .string, .index = 16 },
    .{ .name = "code_set_init", .kind = .string, .index = 363 },
    .{ .name = "col_addr_glitch", .kind = .boolean, .index = 30 },
    .{ .name = "color_names", .kind = .string, .index = 373 },
    .{ .name = "colornm", .kind = .string, .index = 373 },
    .{ .name = "colors", .kind = .number, .index = 13 },
    .{ .name = "cols", .kind = .number, .index = 0 },
    .{ .name = "column_address", .kind = .string, .index = 8 },
    .{ .name = "columns", .kind = .number, .index = 0 },
    .{ .name = "command_character", .kind = .string, .index = 9 },
    .{ .name = "cpi", .kind = .string, .index = 304 },
    .{ .name = "cpi_changes_res", .kind = .boolean, .index = 35 },
    .{ .name = "cpix", .kind = .boolean, .index = 35 },
    .{ .name = "cps", .kind = .number, .index = 28 },
    .{ .name = "cr", .kind = .string, .index = 2 },
    .{ .name = "cr_cancels_micro_mode", .kind = .boolean, .index = 31 },
    .{ .name = "create_window", .kind = .string, .index = 277 },
    .{ .name = "crt_no_scrolling", .kind = .boolean, .index = 38 },
    .{ .name = "crxm", .kind = .boolean, .index = 31 },
    .{ .name = "csin", .kind = .string, .index = 363 },
    .{ .name = "csnm", .kind = .string, .index = 354 },
    .{ .name = "csr", .kind = .string, .index = 3 },
    .{ .name = "cub", .kind = .string, .index = 111 },
    .{ .name = "cub1", .kind = .string, .index = 14 },
    .{ .name = "cud", .kind = .string, .index = 107 },
    .{ .name = "cud1", .kind = .string, .index = 11 },
    .{ .name = "cuf", .kind = .string, .index = 112 },
    .{ .name = "cuf1", .kind = .string, .index = 17 },
    .{ .name = "cup", .kind = .string, .index = 10 },
    .{ .name = "cursor_address", .kind = .string, .index = 10 },
    .{ .name = "cursor_down", .kind = .string, .index = 11 },
    .{ .name = "cursor_home", .kind = .string, .index = 12 },
    .{ .name = "cursor_invisible", .kind = .string, .index = 13 },
    .{ .name = "cursor_left", .kind = .string, .index = 14 },
    .{ .name = "cursor_mem_address", .kind = .string, .index = 15 },
    .{ .name = "cursor_normal", .kind = .string, .index = 16 },
    .{ .name = "cursor_right", .kind = .string, .index = 17 },
    .{ .name = "cursor_to_ll", .kind = .string, .index = 18 },
    .{ .name = "cursor_up", .kind = .string, .index = 19 },
    .{ .name = "cursor_visible", .kind = .string, .index = 20 },
    .{ .name = "cuu", .kind = .string, .index = 114 },
    .{ .name = "cuu1", .kind = .string, .index = 19 },
    .{ .name = "cvr", .kind = .string, .index = 307 },
    .{ .name = "cvvis", .kind = .string, .index = 20 },
    .{ .name = "cwin", .kind = .string, .index = 277 },
    .{ .name = "da", .kind = .boolean, .index = 11 },
    .{ .name = "daisy", .kind = .boolean, .index = 32 },
    .{ .name = "db", .kind = .boolean, .index = 12 },
    .{ .name = "dch", .kind = .string, .index = 105 },
    .{ .name = "dch1", .kind = .string, .index = 21 },
    .{ .name = "dclk", .kind = .string, .index = 275 },
    .{ .name = "defbi", .kind = .string, .index = 374 },
    .{ .name = "defc", .kind = .string, .index = 308 },
    .{ .name = "define_bit_image_region", .kind = .string, .index = 374 },
    .{ .name = "define_char", .kind = .string, .index = 308 },
    .{ .name = "delete_character", .kind = .string, .index = 21 },
    .{ .name = "delete_line", .kind = .string, .index = 22 },
    .{ .name = "dest_tabs_magic_smso", .kind = .boolean, .index = 17 },
    .{ .name = "device_type", .kind = .string, .index = 362 },
    .{ .name = "devt", .kind = .string, .index = 362 },
    .{ .name = "dial", .kind = .string, .index = 280 },
    .{ .name = "dial_phone", .kind = .string, .index = 280 },
    .{ .name = "dim", .kind = .string, .index = 30 },
    .{ .name = "dis_status_line", .kind = .string, .index = 23 },
    .{ .name = "dispc", .kind = .string, .index = 378 },
    .{ .name = "display_clock", .kind = .string, .index = 275 },
    .{ .name = "display_pc_char", .kind = .string, .index = 378 },
    .{ .name = "dl", .kind = .string, .index = 106 },
    .{ .name = "dl1", .kind = .string, .index = 22 },
    .{ .name = "docr", .kind = .string, .index = 352 },
    .{ .name = "dot_horz_spacing", .kind = .number, .index = 18 },
    .{ .name = "dot_vert_spacing", .kind = .number, .index = 17 },
    .{ .name = "down_half_line", .kind = .string, .index = 24 },
    .{ .name = "dsl", .kind = .string, .index = 23 },
    .{ .name = "eat_newline_glitch", .kind = .boolean, .index = 4 },
    .{ .name = "ech", .kind = .string, .index = 37 },
    .{ .name = "ed", .kind = .string, .index = 7 },
    .{ .name = "ehhlm", .kind = .string, .index = 386 },
    .{ .name = "el", .kind = .string, .index = 6 },
    .{ .name = "el1", .kind = .string, .index = 269 },
    .{ .name = "elhlm", .kind = .string, .index = 387 },
    .{ .name = "elohlm", .kind = .string, .index = 388 },
    .{ .name = "ena_acs", .kind = .string, .index = 155 },
    .{ .name = "enacs", .kind = .string, .index = 155 },
    .{ .name = "end_bit_image_region", .kind = .string, .index = 375 },
    .{ .name = "endbi", .kind = .string, .index = 375 },
    .{ .name = "enter_alt_charset_mode", .kind = .string, .index = 25 },
    .{ .name = "enter_am_mode", .kind = .string, .index = 151 },
    .{ .name = "enter_blink_mode", .kind = .string, .index = 26 },
    .{ .name = "enter_bold_mode", .kind = .string, .index = 27 },
    .{ .name = "enter_ca_mode", .kind = .string, .index = 28 },
    .{ .name = "enter_delete_mode", .kind = .string, .index = 29 },
    .{ .name = "enter_dim_mode", .kind = .string, .index = 30 },
    .{ .name = "enter_doublewide_mode", .kind = .string, .index = 309 },
    .{ .name = "enter_draft_quality", .kind = .string, .index = 310 },
    .{ .name = "enter_horizontal_hl_mode", .kind = .string, .index = 386 },
    .{ .name = "enter_insert_mode", .kind = .string, .index = 31 },
    .{ .name = "enter_italics_mode", .kind = .string, .index = 311 },
    .{ .name = "enter_left_hl_mode", .kind = .string, .index = 387 },
    .{ .name = "enter_leftward_mode", .kind = .string, .index = 312 },
    .{ .name = "enter_low_hl_mode", .kind = .string, .index = 388 },
    .{ .name = "enter_micro_mode", .kind = .string, .index = 313 },
    .{ .name = "enter_near_letter_quality", .kind = .string, .index = 314 },
    .{ .name = "enter_normal_quality", .kind = .string, .index = 315 },
    .{ .name = "enter_pc_charset_mode", .kind = .string, .index = 379 },
    .{ .name = "enter_protected_mode", .kind = .string, .index = 33 },
    .{ .name = "enter_reverse_mode", .kind = .string, .index = 34 },
    .{ .name = "enter_right_hl_mode", .kind = .string, .index = 389 },
    .{ .name = "enter_scancode_mode", .kind = .string, .index = 381 },
    .{ .name = "enter_secure_mode", .kind = .string, .index = 32 },
    .{ .name = "enter_shadow_mode", .kind = .string, .index = 316 },
    .{ .name = "enter_standout_mode", .kind = .string, .index = 35 },
    .{ .name = "enter_subscript_mode", .kind = .string, .index = 317 },
    .{ .name = "enter_superscript_mode", .kind = .string, .index = 318 },
    .{ .name = "enter_top_hl_mode", .kind = .string, .index = 390 },
    .{ .name = "enter_underline_mode", .kind = .string, .index = 36 },
    .{ .name = "enter_upward_mode", .kind = .string, .index = 319 },
    .{ .name = "enter_vertical_hl_mode", .kind = .string, .index = 391 },
    .{ .name = "enter_xon_mode", .kind = .string, .index = 149 },
    .{ .name = "eo", .kind = .boolean, .index = 5 },
    .{ .name = "erase_chars", .kind = .string, .index = 37 },
    .{ .name = "erase_overstrike", .kind = .boolean, .index = 5 },
    .{ .name = "erhlm", .kind = .string, .index = 389 },
    .{ .name = "eslok", .kind = .boolean, .index = 16 },
    .{ .name = "ethlm", .kind = .string, .index = 390 },
    .{ .name = "evhlm", .kind = .string, .index = 391 },
    .{ .name = "exit_alt_charset_mode", .kind = .string, .index = 38 },
    .{ .name = "exit_am_mode", .kind = .string, .index = 152 },
    .{ .name = "exit_attribute_mode", .kind = .string, .index = 39 },
    .{ .name = "exit_ca_mode", .kind = .string, .index = 40 },
    .{ .name = "exit_delete_mode", .kind = .string, .index = 41 },
    .{ .name = "exit_doublewide_mode", .kind = .string, .index = 320 },
    .{ .name = "exit_insert_mode", .kind = .string, .index = 42 },
    .{ .name = "exit_italics_mode", .kind = .string, .index = 321 },
    .{ .name = "exit_leftward_mode", .kind = .string, .index = 322 },
    .{ .name = "exit_micro_mode", .kind = .string, .index = 323 },
    .{ .name = "exit_pc_charset_mode", .kind = .string, .index = 380 },
    .{ .name = "exit_scancode_mode", .kind = .string, .index = 382 },
    .{ .name = "exit_shadow_mode", .kind = .string, .index = 324 },
    .{ .name = "exit_standout_mode", .kind = .string, .index = 43 },
    .{ .name = "exit_subscript_mode", .kind = .string, .index = 325 },
    .{ .name = "exit_superscript_mode", .kind = .string, .index = 326 },
    .{ .name = "exit_underline_mode", .kind = .string, .index = 44 },
    .{ .name = "exit_upward_mode", .kind = .string, .index = 327 },
    .{ .name = "exit_xon_mode", .kind = .string, .index = 150 },
    .{ .name = "ff", .kind = .string, .index = 46 },
    .{ .name = "fixed_pause", .kind = .string, .index = 285 },
    .{ .name = "flash", .kind = .string, .index = 45 },
    .{ .name = "flash_hook", .kind = .string, .index = 284 },
    .{ .name = "flash_screen", .kind = .string, .index = 45 },
    .{ .name = "fln", .kind = .string, .index = 273 },
    .{ .name = "font0", .kind = .string, .index = 364 },
    .{ .name = "font1", .kind = .string, .index = 365 },
    .{ .name = "font2", .kind = .string, .index = 366 },
    .{ .name = "font3", .kind = .string, .index = 367 },
    .{ .name = "form_feed", .kind = .string, .index = 46 },
    .{ .name = "from_status_line", .kind = .string, .index = 47 },
    .{ .name = "fsl", .kind = .string, .index = 47 },
    .{ .name = "generic_type", .kind = .boolean, .index = 6 },
    .{ .name = "get_mouse", .kind = .string, .index = 358 },
    .{ .name = "getm", .kind = .string, .index = 358 },
    .{ .name = "gn", .kind = .boolean, .index = 6 },
    .{ .name = "gnu_has_meta_key", .kind = .boolean, .index = 40 },
    .{ .name = "goto_window", .kind = .string, .index = 278 },
    .{ .name = "hangup", .kind = .string, .index = 279 },
    .{ .name = "hard_copy", .kind = .boolean, .index = 7 },
    .{ .name = "hard_cursor", .kind = .boolean, .index = 23 },
    .{ .name = "has_hardware_tabs", .kind = .boolean, .index = 42 },
    .{ .name = "has_meta_key", .kind = .boolean, .index = 8 },
    .{ .name = "has_print_wheel", .kind = .boolean, .index = 32 },
    .{ .name = "has_status_line", .kind = .boolean, .index = 9 },
    .{ .name = "hc", .kind = .boolean, .index = 7 },
    .{ .name = "hd", .kind = .string, .index = 24 },
    .{ .name = "hls", .kind = .boolean, .index = 29 },
    .{ .name = "home", .kind = .string, .index = 12 },
    .{ .name = "hook", .kind = .string, .index = 284 },
    .{ .name = "horizontal_tab_delay", .kind = .number, .index = 37 },
    .{ .name = "hpa", .kind = .string, .index = 8 },
    .{ .name = "hs", .kind = .boolean, .index = 9 },
    .{ .name = "ht", .kind = .string, .index = 134 },
    .{ .name = "hts", .kind = .string, .index = 132 },
    .{ .name = "hu", .kind = .string, .index = 137 },
    .{ .name = "hue_lightness_saturation", .kind = .boolean, .index = 29 },
    .{ .name = "hup", .kind = .string, .index = 279 },
    .{ .name = "hz", .kind = .boolean, .index = 18 },
    .{ .name = "ich", .kind = .string, .index = 108 },
    .{ .name = "ich1", .kind = .string, .index = 52 },
    .{ .name = "if", .kind = .string, .index = 51 },
    .{ .name = "il", .kind = .string, .index = 110 },
    .{ .name = "il1", .kind = .string, .index = 53 },
    .{ .name = "in", .kind = .boolean, .index = 10 },
    .{ .name = "ind", .kind = .string, .index = 129 },
    .{ .name = "indn", .kind = .string, .index = 109 },
    .{ .name = "init_1string", .kind = .string, .index = 48 },
    .{ .name = "init_2string", .kind = .string, .index = 49 },
    .{ .name = "init_3string", .kind = .string, .index = 50 },
    .{ .name = "init_file", .kind = .string, .index = 51 },
    .{ .name = "init_prog", .kind = .string, .index = 138 },
    .{ .name = "init_tabs", .kind = .number, .index = 1 },
    .{ .name = "initc", .kind = .string, .index = 299 },
    .{ .name = "initialize_color", .kind = .string, .index = 299 },
    .{ .name = "initialize_pair", .kind = .string, .index = 300 },
    .{ .name = "initp", .kind = .string, .index = 300 },
    .{ .name = "insert_character", .kind = .string, .index = 52 },
    .{ .name = "insert_line", .kind = .string, .index = 53 },
    .{ .name = "insert_null_glitch", .kind = .boolean, .index = 10 },
    .{ .name = "insert_padding", .kind = .string, .index = 54 },
    .{ .name = "invis", .kind = .string, .index = 32 },
    .{ .name = "ip", .kind = .string, .index = 54 },
    .{ .name = "iprog", .kind = .string, .index = 138 },
    .{ .name = "is1", .kind = .string, .index = 48 },
    .{ .name = "is2", .kind = .string, .index = 49 },
    .{ .name = "is3", .kind = .string, .index = 50 },
    .{ .name = "it", .kind = .number, .index = 1 },
    .{ .name = "kBEG", .kind = .string, .index = 186 },
    .{ .name = "kCAN", .kind = .string, .index = 187 },
    .{ .name = "kCMD", .kind = .string, .index = 188 },
    .{ .name = "kCPY", .kind = .string, .index = 189 },
    .{ .name = "kCRT", .kind = .string, .index = 190 },
    .{ .name = "kDC", .kind = .string, .index = 191 },
    .{ .name = "kDL", .kind = .string, .index = 192 },
    .{ .name = "kEND", .kind = .string, .index = 194 },
    .{ .name = "kEOL", .kind = .string, .index = 195 },
    .{ .name = "kEXT", .kind = .string, .index = 196 },
    .{ .name = "kFND", .kind = .string, .index = 197 },
    .{ .name = "kHLP", .kind = .string, .index = 198 },
    .{ .name = "kHOM", .kind = .string, .index = 199 },
    .{ .name = "kIC", .kind = .string, .index = 200 },
    .{ .name = "kLFT", .kind = .string, .index = 201 },
    .{ .name = "kMOV", .kind = .string, .index = 203 },
    .{ .name = "kMSG", .kind = .string, .index = 202 },
    .{ .name = "kNXT", .kind = .string, .index = 204 },
    .{ .name = "kOPT", .kind = .string, .index = 205 },
    .{ .name = "kPRT", .kind = .string, .index = 207 },
    .{ .name = "kPRV", .kind = .string, .index = 206 },
    .{ .name = "kRDO", .kind = .string, .index = 208 },
    .{ .name = "kRES", .kind = .string, .index = 211 },
    .{ .name = "kRIT", .kind = .string, .index = 210 },
    .{ .name = "kRPL", .kind = .string, .index = 209 },
    .{ .name = "kSAV", .kind = .string, .index = 212 },
    .{ .name = "kSPD", .kind = .string, .index = 213 },
    .{ .name = "kUND", .kind = .string, .index = 214 },
    .{ .name = "ka1", .kind = .string, .index = 139 },
    .{ .name = "ka3", .kind = .string, .index = 140 },
    .{ .name = "kb2", .kind = .string, .index = 141 },
    .{ .name = "kbeg", .kind = .string, .index = 158 },
    .{ .name = "kbs", .kind = .string, .index = 55 },
    .{ .name = "kbtab", .kind = .string, .index = 148 },
    .{ .name = "kc1", .kind = .string, .index = 142 },
    .{ .name = "kc3", .kind = .string, .index = 143 },
    .{ .name = "kcan", .kind = .string, .index = 159 },
    .{ .name = "kcbt", .kind = .string, .index = 148 },
    .{ .name = "kclo", .kind = .string, .index = 160 },
    .{ .name = "kclr", .kind = .string, .index = 57 },
    .{ .name = "kcmd", .kind = .string, .index = 161 },
    .{ .name = "kcpy", .kind = .string, .index = 162 },
    .{ .name = "kcrt", .kind = .string, .index = 163 },
    .{ .name = "kctab", .kind = .string, .index = 58 },
    .{ .name = "kcub1", .kind = .string, .index = 79 },
    .{ .name = "kcud1", .kind = .string, .index = 61 },
    .{ .name = "kcuf1", .kind = .string, .index = 83 },
    .{ .name = "kcuu1", .kind = .string, .index = 87 },
    .{ .name = "kdch1", .kind = .string, .index = 59 },
    .{ .name = "kdl1", .kind = .string, .index = 60 },
    .{ .name = "ked", .kind = .string, .index = 64 },
    .{ .name = "kel", .kind = .string, .index = 63 },
    .{ .name = "kend", .kind = .string, .index = 164 },
    .{ .name = "kent", .kind = .string, .index = 165 },
    .{ .name = "kext", .kind = .string, .index = 166 },
    .{ .name = "key_a1", .kind = .string, .index = 139 },
    .{ .name = "key_a3", .kind = .string, .index = 140 },
    .{ .name = "key_b2", .kind = .string, .index = 141 },
    .{ .name = "key_backspace", .kind = .string, .index = 55 },
    .{ .name = "key_beg", .kind = .string, .index = 158 },
    .{ .name = "key_btab", .kind = .string, .index = 148 },
    .{ .name = "key_c1", .kind = .string, .index = 142 },
    .{ .name = "key_c3", .kind = .string, .index = 143 },
    .{ .name = "key_cancel", .kind = .string, .index = 159 },
    .{ .name = "key_catab", .kind = .string, .index = 56 },
    .{ .name = "key_clear", .kind = .string, .index = 57 },
    .{ .name = "key_close", .kind = .string, .index = 160 },
    .{ .name = "key_command", .kind = .string, .index = 161 },
    .{ .name = "key_copy", .kind = .string, .index = 162 },
    .{ .name = "key_create", .kind = .string, .index = 163 },
    .{ .name = "key_ctab", .kind = .string, .index = 58 },
    .{ .name = "key_dc", .kind = .string, .index = 59 },
    .{ .name = "key_dl", .kind = .string, .index = 60 },
    .{ .name = "key_down", .kind = .string, .index = 61 },
    .{ .name = "key_eic", .kind = .string, .index = 62 },
    .{ .name = "key_end", .kind = .string, .index = 164 },
    .{ .name = "key_enter", .kind = .string, .index = 165 },
    .{ .name = "key_eol", .kind = .string, .index = 63 },
    .{ .name = "key_eos", .kind = .string, .index = 64 },
    .{ .name = "key_exit", .kind = .string, .index = 166 },
    .{ .name = "key_f0", .kind = .string, .index = 65 },
    .{ .name = "key_f1", .kind = .string, .index = 66 },
    .{ .name = "key_f10", .kind = .string, .index = 67 },
    .{ .name = "key_f11", .kind = .string, .index = 216 },
    .{ .name = "key_f12", .kind = .string, .index = 217 },
    .{ .name = "key_f13", .kind = .string, .index = 218 },
    .{ .name = "key_f14", .kind = .string, .index = 219 },
    .{ .name = "key_f15", .kind = .string, .index = 220 },
    .{ .name = "key_f16", .kind = .string, .index = 221 },
    .{ .name = "key_f17", .kind = .string, .index = 222 },
    .{ .name = "key_f18", .kind = .string, .index = 223 },
    .{ .name = "key_f19", .kind = .string, .index = 224 },
    .{ .name = "key_f2", .kind = .string, .index = 68 },
    .{ .name = "key_f20", .kind = .string, .index = 225 },
    .{ .name = "key_f21", .kind = .string, .index = 226 },
    .{ .name = "key_f22", .kind = .string, .index = 227 },
    .{ .name = "key_f23", .kind = .string, .index = 228 },
    .{ .name = "key_f24", .kind = .string, .index = 229 },
    .{ .name = "key_f25", .kind = .string, .index = 230 },
    .{ .name = "key_f26", .kind = .string, .index = 231 },
    .{ .name = "key_f27", .kind = .string, .index = 232 },
    .{ .name = "key_f28", .kind = .string, .index = 233 },
    .{ .name = "key_f29", .kind = .string, .index = 234 },
    .{ .name = "key_f3", .kind = .string, .index = 69 },
    .{ .name = "key_f30", .kind = .string, .index = 235 },
    .{ .name = "key_f31", .kind = .string, .index = 236 },
    .{ .name = "key_f32", .kind = .string, .index = 237 },
    .{ .name = "key_f33", .kind = .string, .index = 238 },
    .{ .name = "key_f34", .kind = .string, .index = 239 },
    .{ .name = "key_f35", .kind = .string, .index = 240 },
    .{ .name = "key_f36", .kind = .string, .index = 241 },
    .{ .name = "key_f37", .kind = .string, .index = 242 },
    .{ .name = "key_f38", .kind = .string, .index = 243 },
    .{ .name = "key_f39", .kind = .string, .index = 244 },
    .{ .name = "key_f4", .kind = .string, .index = 70 },
    .{ .name = "key_f40", .kind = .string, .index = 245 },
    .{ .name = "key_f41", .kind = .string, .index = 246 },
    .{ .name = "key_f42", .kind = .string, .index = 247 },
    .{ .name = "key_f43", .kind = .string, .index = 248 },
    .{ .name = "key_f44", .kind = .string, .index = 249 },
    .{ .name = "key_f45", .kind = .string, .index = 250 },
    .{ .name = "key_f46", .kind = .string, .index = 251 },
    .{ .name = "key_f47", .kind = .string, .index = 252 },
    .{ .name = "key_f48", .kind = .string, .index = 253 },
    .{ .name = "key_f49", .kind = .string, .index = 254 },
    .{ .name = "key_f5", .kind = .string, .index = 71 },
    .{ .name = "key_f50", .kind = .string, .index = 255 },
    .{ .name = "key_f51", .kind = .string, .index = 256 },
    .{ .name = "key_f52", .kind = .string, .index = 257 },
    .{ .name = "key_f53", .kind = .string, .index = 258 },
    .{ .name = "key_f54", .kind = .string, .index = 259 },
    .{ .name = "key_f55", .kind = .string, .index = 260 },
    .{ .name = "key_f56", .kind = .string, .index = 261 },
    .{ .name = "key_f57", .kind = .string, .index = 262 },
    .{ .name = "key_f58", .kind = .string, .index = 263 },
    .{ .name = "key_f59", .kind = .string, .index = 264 },
    .{ .name = "key_f6", .kind = .string, .index = 72 },
    .{ .name = "key_f60", .kind = .string, .index = 265 },
    .{ .name = "key_f61", .kind = .string, .index = 266 },
    .{ .name = "key_f62", .kind = .string, .index = 267 },
    .{ .name = "key_f63", .kind = .string, .index = 268 },
    .{ .name = "key_f7", .kind = .string, .index = 73 },
    .{ .name = "key_f8", .kind = .string, .index = 74 },
    .{ .name = "key_f9", .kind = .string, .index = 75 },
    .{ .name = "key_find", .kind = .string, .index = 167 },
    .{ .name = "key_help", .kind = .string, .index = 168 },
    .{ .name = "key_home", .kind = .string, .index = 76 },
    .{ .name = "key_ic", .kind = .string, .index = 77 },
    .{ .name = "key_il", .kind = .string, .index = 78 },
    .{ .name = "key_left", .kind = .string, .index = 79 },
    .{ .name = "key_ll", .kind = .string, .index = 80 },
    .{ .name = "key_mark", .kind = .string, .index = 169 },
    .{ .name = "key_message", .kind = .string, .index = 170 },
    .{ .name = "key_mouse", .kind = .string, .index = 355 },
    .{ .name = "key_move", .kind = .string, .index = 171 },
    .{ .name = "key_next", .kind = .string, .index = 172 },
    .{ .name = "key_npage", .kind = .string, .index = 81 },
    .{ .name = "key_open", .kind = .string, .index = 173 },
    .{ .name = "key_options", .kind = .string, .index = 174 },
    .{ .name = "key_ppage", .kind = .string, .index = 82 },
    .{ .name = "key_previous", .kind = .string, .index = 175 },
    .{ .name = "key_print", .kind = .string, .index = 176 },
    .{ .name = "key_redo", .kind = .string, .index = 177 },
    .{ .name = "key_reference", .kind = .string, .index = 178 },
    .{ .name = "key_refresh", .kind = .string, .index = 179 },
    .{ .name = "key_replace", .kind = .string, .index = 180 },
    .{ .name = "key_restart", .kind = .string, .index = 181 },
    .{ .name = "key_resume", .kind = .string, .index = 182 },
    .{ .name = "key_right", .kind = .string, .index = 83 },
    .{ .name = "key_save", .kind = .string, .index = 183 },
    .{ .name = "key_sbeg", .kind = .string, .index = 186 },
    .{ .name = "key_scancel", .kind = .string, .index = 187 },
    .{ .name = "key_scommand", .kind = .string, .index = 188 },
    .{ .name = "key_scopy", .kind = .string, .index = 189 },
    .{ .name = "key_screate", .kind = .string, .index = 190 },
    .{ .name = "key_sdc", .kind = .string, .index = 191 },
    .{ .name = "key_sdl", .kind = .string, .index = 192 },
    .{ .name = "key_select", .kind = .string, .index = 193 },
    .{ .name = "key_send", .kind = .string, .index = 194 },
    .{ .name = "key_seol", .kind = .string, .index = 195 },
    .{ .name = "key_sexit", .kind = .string, .index = 196 },
    .{ .name = "key_sf", .kind = .string, .index = 84 },
    .{ .name = "key_sfind", .kind = .string, .index = 197 },
    .{ .name = "key_shelp", .kind = .string, .index = 198 },
    .{ .name = "key_shome", .kind = .string, .index = 199 },
    .{ .name = "key_sic", .kind = .string, .index = 200 },
    .{ .name = "key_sleft", .kind = .string, .index = 201 },
    .{ .name = "key_smessage", .kind = .string, .index = 202 },
    .{ .name = "key_smove", .kind = .string, .index = 203 },
    .{ .name = "key_snext", .kind = .string, .index = 204 },
    .{ .name = "key_soptions", .kind = .string, .index = 205 },
    .{ .name = "key_sprevious", .kind = .string, .index = 206 },
    .{ .name = "key_sprint", .kind = .string, .index = 207 },
    .{ .name = "key_sr", .kind = .string, .index = 85 },
    .{ .name = "key_sredo", .kind = .string, .index = 208 },
    .{ .name = "key_sreplace", .kind = .string, .index = 209 },
    .{ .name = "key_sright", .kind = .string, .index = 210 },
    .{ .name = "key_srsume", .kind = .string, .index = 211 },
    .{ .name = "key_ssave", .kind = .string, .index = 212 },
    .{ .name = "key_ssuspend", .kind = .string, .index = 213 },
    .{ .name = "key_stab", .kind = .string, .index = 86 },
    .{ .name = "key_sundo", .kind = .string, .index = 214 },
    .{ .name = "key_suspend", .kind = .string, .index = 184 },
    .{ .name = "key_undo", .kind = .string, .index = 185 },
    .{ .name = "key_up", .kind = .string, .index = 87 },
    .{ .name = "keypad_local", .kind = .string, .index = 88 },
    .{ .name = "keypad_xmit", .kind = .string, .index = 89 },
    .{ .name = "kf0", .kind = .string, .index = 65 },
    .{ .name = "kf1", .kind = .string, .index = 66 },
    .{ .name = "kf10", .kind = .string, .index = 67 },
    .{ .name = "kf11", .kind = .string, .index = 216 },
    .{ .name = "kf12", .kind = .string, .index = 217 },
    .{ .name = "kf13", .kind = .string, .index = 218 },
    .{ .name = "kf14", .kind = .string, .index = 219 },
    .{ .name = "kf15", .kind = .string, .index = 220 },
    .{ .name = "kf16", .kind = .string, .index = 221 },
    .{ .name = "kf17", .kind = .string, .index = 222 },
    .{ .name = "kf18", .kind = .string, .index = 223 },
    .{ .name = "kf19", .kind = .string, .index = 224 },
    .{ .name = "kf2", .kind = .string, .index = 68 },
    .{ .name = "kf20", .kind = .string, .index = 225 },
    .{ .name = "kf21", .kind = .string, .index = 226 },
    .{ .name = "kf22", .kind = .string, .index = 227 },
    .{ .name = "kf23", .kind = .string, .index = 228 },
    .{ .name = "kf24", .kind = .string, .index = 229 },
    .{ .name = "kf25", .kind = .string, .index = 230 },
    .{ .name = "kf26", .kind = .string, .index = 231 },
    .{ .name = "kf27", .kind = .string, .index = 232 },
    .{ .name = "kf28", .kind = .string, .index = 233 },
    .{ .name = "kf29", .kind = .string, .index = 234 },
    .{ .name = "kf3", .kind = .string, .index = 69 },
    .{ .name = "kf30", .kind = .string, .index = 235 },
    .{ .name = "kf31", .kind = .string, .index = 236 },
    .{ .name = "kf32", .kind = .string, .index = 237 },
    .{ .name = "kf33", .kind = .string, .index = 238 },
    .{ .name = "kf34", .kind = .string, .index = 239 },
    .{ .name = "kf35", .kind = .string, .index = 240 },
    .{ .name = "kf36", .kind = .string, .index = 241 },
    .{ .name = "kf37", .kind = .string, .index = 242 },
    .{ .name = "kf38", .kind = .string, .index = 243 },
    .{ .name = "kf39", .kind = .string, .index = 244 },
    .{ .name = "kf4", .kind = .string, .index = 70 },
    .{ .name = "kf40", .kind = .string, .index = 245 },
    .{ .name = "kf41", .kind = .string, .index = 246 },
    .{ .name = "kf42", .kind = .string, .index = 247 },
    .{ .name = "kf43", .kind = .string, .index = 248 },
    .{ .name = "kf44", .kind = .string, .index = 249 },
    .{ .name = "kf45", .kind = .string, .index = 250 },
    .{ .name = "kf46", .kind = .string, .index = 251 },
    .{ .name = "kf47", .kind = .string, .index = 252 },
    .{ .name = "kf48", .kind = .string, .index = 253 },
    .{ .name = "kf49", .kind = .string, .index = 254 },
    .{ .name = "kf5", .kind = .string, .index = 71 },
    .{ .name = "kf50", .kind = .string, .index = 255 },
    .{ .name = "kf51", .kind = .string, .index = 256 },
    .{ .name = "kf52", .kind = .string, .index = 257 },
    .{ .name = "kf53", .kind = .string, .index = 258 },
    .{ .name = "kf54", .kind = .string, .index = 259 },
    .{ .name = "kf55", .kind = .string, .index = 260 },
    .{ .name = "kf56", .kind = .string, .index = 261 },
    .{ .name = "kf57", .kind = .string, .index = 262 },
    .{ .name = "kf58", .kind = .string, .index = 263 },
    .{ .name = "kf59", .kind = .string, .index = 264 },
    .{ .name = "kf6", .kind = .string, .index = 72 },
    .{ .name = "kf60", .kind = .string, .index = 265 },
    .{ .name = "kf61", .kind = .string, .index = 266 },
    .{ .name = "kf62", .kind = .string, .index = 267 },
    .{ .name = "kf63", .kind = .string, .index = 268 },
    .{ .name = "kf7", .kind = .string, .index = 73 },
    .{ .name = "kf8", .kind = .string, .index = 74 },
    .{ .name = "kf9", .kind = .string, .index = 75 },
    .{ .name = "kfnd", .kind = .string, .index = 167 },
    .{ .name = "khlp", .kind = .string, .index = 168 },
    .{ .name = "khome", .kind = .string, .index = 76 },
    .{ .name = "khts", .kind = .string, .index = 86 },
    .{ .name = "kich1", .kind = .string, .index = 77 },
    .{ .name = "kil1", .kind = .string, .index = 78 },
    .{ .name = "kind", .kind = .string, .index = 84 },
    .{ .name = "kll", .kind = .string, .index = 80 },
    .{ .name = "km", .kind = .boolean, .index = 8 },
    .{ .name = "kmous", .kind = .string, .index = 355 },
    .{ .name = "kmov", .kind = .string, .index = 171 },
    .{ .name = "kmrk", .kind = .string, .index = 169 },
    .{ .name = "kmsg", .kind = .string, .index = 170 },
    .{ .name = "knp", .kind = .string, .index = 81 },
    .{ .name = "knxt", .kind = .string, .index = 172 },
    .{ .name = "kopn", .kind = .string, .index = 173 },
    .{ .name = "kopt", .kind = .string, .index = 174 },
    .{ .name = "kpp", .kind = .string, .index = 82 },
    .{ .name = "kprt", .kind = .string, .index = 176 },
    .{ .name = "kprv", .kind = .string, .index = 175 },
    .{ .name = "krdo", .kind = .string, .index = 177 },
    .{ .name = "kref", .kind = .string, .index = 178 },
    .{ .name = "kres", .kind = .string, .index = 182 },
    .{ .name = "krfr", .kind = .string, .index = 179 },
    .{ .name = "kri", .kind = .string, .index = 85 },
    .{ .name = "krmir", .kind = .string, .index = 62 },
    .{ .name = "krpl", .kind = .string, .index = 180 },
    .{ .name = "krst", .kind = .string, .index = 181 },
    .{ .name = "ksav", .kind = .string, .index = 183 },
    .{ .name = "ksel", .kind = .string, .index = 193 },
    .{ .name = "kslt", .kind = .string, .index = 193 },
    .{ .name = "kspd", .kind = .string, .index = 184 },
    .{ .name = "ktbc", .kind = .string, .index = 56 },
    .{ .name = "kund", .kind = .string, .index = 185 },
    .{ .name = "lab_f0", .kind = .string, .index = 90 },
    .{ .name = "lab_f1", .kind = .string, .index = 91 },
    .{ .name = "lab_f10", .kind = .string, .index = 92 },
    .{ .name = "lab_f2", .kind = .string, .index = 93 },
    .{ .name = "lab_f3", .kind = .string, .index = 94 },
    .{ .name = "lab_f4", .kind = .string, .index = 95 },
    .{ .name = "lab_f5", .kind = .string, .index = 96 },
    .{ .name = "lab_f6", .kind = .string, .index = 97 },
    .{ .name = "lab_f7", .kind = .string, .index = 98 },
    .{ .name = "lab_f8", .kind = .string, .index = 99 },
    .{ .name = "lab_f9", .kind = .string, .index = 100 },
    .{ .name = "label_format", .kind = .string, .index = 273 },
    .{ .name = "label_height", .kind = .number, .index = 9 },
    .{ .name = "label_off", .kind = .string, .index = 157 },
    .{ .name = "label_on", .kind = .string, .index = 156 },
    .{ .name = "label_width", .kind = .number, .index = 10 },
    .{ .name = "lf0", .kind = .string, .index = 90 },
    .{ .name = "lf1", .kind = .string, .index = 91 },
    .{ .name = "lf10", .kind = .string, .index = 92 },
    .{ .name = "lf2", .kind = .string, .index = 93 },
    .{ .name = "lf3", .kind = .string, .index = 94 },
    .{ .name = "lf4", .kind = .string, .index = 95 },
    .{ .name = "lf5", .kind = .string, .index = 96 },
    .{ .name = "lf6", .kind = .string, .index = 97 },
    .{ .name = "lf7", .kind = .string, .index = 98 },
    .{ .name = "lf8", .kind = .string, .index = 99 },
    .{ .name = "lf9", .kind = .string, .index = 100 },
    .{ .name = "lh", .kind = .number, .index = 9 },
    .{ .name = "linefeed_if_not_lf", .kind = .string, .index = 396 },
    .{ .name = "linefeed_is_newline", .kind = .boolean, .index = 41 },
    .{ .name = "lines", .kind = .number, .index = 2 },
    .{ .name = "lines_of_memory", .kind = .number, .index = 3 },
    .{ .name = "ll", .kind = .string, .index = 18 },
    .{ .name = "lm", .kind = .number, .index = 3 },
    .{ .name = "lpi", .kind = .string, .index = 305 },
    .{ .name = "lpi_changes_res", .kind = .boolean, .index = 36 },
    .{ .name = "lpix", .kind = .boolean, .index = 36 },
    .{ .name = "lw", .kind = .number, .index = 10 },
    .{ .name = "ma", .kind = .number, .index = 11 },
    .{ .name = "maddr", .kind = .number, .index = 19 },
    .{ .name = "magic_cookie_glitch", .kind = .number, .index = 4 },
    .{ .name = "magic_cookie_glitch_ul", .kind = .number, .index = 33 },
    .{ .name = "max_attributes", .kind = .number, .index = 11 },
    .{ .name = "max_colors", .kind = .number, .index = 13 },
    .{ .name = "max_micro_address", .kind = .number, .index = 19 },
    .{ .name = "max_micro_jump", .kind = .number, .index = 20 },
    .{ .name = "max_pairs", .kind = .number, .index = 14 },
    .{ .name = "maximum_windows", .kind = .number, .index = 12 },
    .{ .name = "mc0", .kind = .string, .index = 118 },
    .{ .name = "mc4", .kind = .string, .index = 119 },
    .{ .name = "mc5", .kind = .string, .index = 120 },
    .{ .name = "mc5i", .kind = .boolean, .index = 22 },
    .{ .name = "mc5p", .kind = .string, .index = 144 },
    .{ .name = "mcs", .kind = .number, .index = 21 },
    .{ .name = "mcub", .kind = .string, .index = 336 },
    .{ .name = "mcub1", .kind = .string, .index = 330 },
    .{ .name = "mcud", .kind = .string, .index = 335 },
    .{ .name = "mcud1", .kind = .string, .index = 329 },
    .{ .name = "mcuf", .kind = .string, .index = 337 },
    .{ .name = "mcuf1", .kind = .string, .index = 331 },
    .{ .name = "mcuu", .kind = .string, .index = 338 },
    .{ .name = "mcuu1", .kind = .string, .index = 333 },
    .{ .name = "meml", .kind = .string, .index = 411 },
    .{ .name = "memory_above", .kind = .boolean, .index = 11 },
    .{ .name = "memory_below", .kind = .boolean, .index = 12 },
    .{ .name = "memory_lock", .kind = .string, .index = 411 },
    .{ .name = "memory_unlock", .kind = .string, .index = 412 },
    .{ .name = "memu", .kind = .string, .index = 412 },
    .{ .name = "meta_off", .kind = .string, .index = 101 },
    .{ .name = "meta_on", .kind = .string, .index = 102 },
    .{ .name = "mgc", .kind = .string, .index = 270 },
    .{ .name = "mhpa", .kind = .string, .index = 328 },
    .{ .name = "micro_col_size", .kind = .number, .index = 21 },
    .{ .name = "micro_column_address", .kind = .string, .index = 328 },
    .{ .name = "micro_down", .kind = .string, .index = 329 },
    .{ .name = "micro_left", .kind = .string, .index = 330 },
    .{ .name = "micro_line_size", .kind = .number, .index = 22 },
    .{ .name = "micro_right", .kind = .string, .index = 331 },
    .{ .name = "micro_row_address", .kind = .string, .index = 332 },
    .{ .name = "micro_up", .kind = .string, .index = 333 },
    .{ .name = "minfo", .kind = .string, .index = 356 },
    .{ .name = "mir", .kind = .boolean, .index = 13 },
    .{ .name = "mjump", .kind = .number, .index = 20 },
    .{ .name = "mls", .kind = .number, .index = 22 },
    .{ .name = "mouse_info", .kind = .string, .index = 356 },
    .{ .name = "move_insert_mode", .kind = .boolean, .index = 13 },
    .{ .name = "move_standout_mode", .kind = .boolean, .index = 14 },
    .{ .name = "mrcup", .kind = .string, .index = 15 },
    .{ .name = "msgr", .kind = .boolean, .index = 14 },
    .{ .name = "mvpa", .kind = .string, .index = 332 },
    .{ .name = "ncv", .kind = .number, .index = 15 },
    .{ .name = "ndscr", .kind = .boolean, .index = 26 },
    .{ .name = "needs_xon_xoff", .kind = .boolean, .index = 21 },
    .{ .name = "nel", .kind = .string, .index = 103 },
    .{ .name = "new_line_delay", .kind = .number, .index = 35 },
    .{ .name = "newline", .kind = .string, .index = 103 },
    .{ .name = "nlab", .kind = .number, .index = 8 },
    .{ .name = "no_color_video", .kind = .number, .index = 15 },
    .{ .name = "no_correctly_working_cr", .kind = .boolean, .index = 39 },
    .{ .name = "no_esc_ctlc", .kind = .boolean, .index = 2 },
    .{ .name = "no_pad_char", .kind = .boolean, .index = 25 },
    .{ .name = "non_dest_scroll_region", .kind = .boolean, .index = 26 },
    .{ .name = "non_rev_rmcup", .kind = .boolean, .index = 24 },
    .{ .name = "npc", .kind = .boolean, .index = 25 },
    .{ .name = "npins", .kind = .number, .index = 23 },
    .{ .name = "nrrmc", .kind = .boolean, .index = 24 },
    .{ .name = "num_labels", .kind = .number, .index = 8 },
    .{ .name = "number_of_function_keys", .kind = .number, .index = 38 },
    .{ .name = "number_of_pins", .kind = .number, .index = 23 },
    .{ .name = "nxon", .kind = .boolean, .index = 21 },
    .{ .name = "oc", .kind = .string, .index = 298 },
    .{ .name = "op", .kind = .string, .index = 297 },
    .{ .name = "orc", .kind = .number, .index = 24 },
    .{ .name = "order_of_pins", .kind = .string, .index = 334 },
    .{ .name = "orhi", .kind = .number, .index = 26 },
    .{ .name = "orig_colors", .kind = .string, .index = 298 },
    .{ .name = "orig_pair", .kind = .string, .index = 297 },
    .{ .name = "orl", .kind = .number, .index = 25 },
    .{ .name = "orvi", .kind = .number, .index = 27 },
    .{ .name = "os", .kind = .boolean, .index = 15 },
    .{ .name = "other_non_function_keys", .kind = .string, .index = 398 },
    .{ .name = "output_res_char", .kind = .number, .index = 24 },
    .{ .name = "output_res_horz_inch", .kind = .number, .index = 26 },
    .{ .name = "output_res_line", .kind = .number, .index = 25 },
    .{ .name = "output_res_vert_inch", .kind = .number, .index = 27 },
    .{ .name = "over_strike", .kind = .boolean, .index = 15 },
    .{ .name = "pad", .kind = .string, .index = 104 },
    .{ .name = "pad_char", .kind = .string, .index = 104 },
    .{ .name = "padding_baud_rate", .kind = .number, .index = 5 },
    .{ .name = "pairs", .kind = .number, .index = 14 },
    .{ .name = "parm_dch", .kind = .string, .index = 105 },
    .{ .name = "parm_delete_line", .kind = .string, .index = 106 },
    .{ .name = "parm_down_cursor", .kind = .string, .index = 107 },
    .{ .name = "parm_down_micro", .kind = .string, .index = 335 },
    .{ .name = "parm_ich", .kind = .string, .index = 108 },
    .{ .name = "parm_index", .kind = .string, .index = 109 },
    .{ .name = "parm_insert_line", .kind = .string, .index = 110 },
    .{ .name = "parm_left_cursor", .kind = .string, .index = 111 },
    .{ .name = "parm_left_micro", .kind = .string, .index = 336 },
    .{ .name = "parm_right_cursor", .kind = .string, .index = 112 },
    .{ .name = "parm_right_micro", .kind = .string, .index = 337 },
    .{ .name = "parm_rindex", .kind = .string, .index = 113 },
    .{ .name = "parm_up_cursor", .kind = .string, .index = 114 },
    .{ .name = "parm_up_micro", .kind = .string, .index = 338 },
    .{ .name = "pause", .kind = .string, .index = 285 },
    .{ .name = "pb", .kind = .number, .index = 5 },
    .{ .name = "pc_term_options", .kind = .string, .index = 383 },
    .{ .name = "pctrm", .kind = .string, .index = 383 },
    .{ .name = "pfkey", .kind = .string, .index = 115 },
    .{ .name = "pfloc", .kind = .string, .index = 116 },
    .{ .name = "pfx", .kind = .string, .index = 117 },
    .{ .name = "pfxl", .kind = .string, .index = 361 },
    .{ .name = "pkey_key", .kind = .string, .index = 115 },
    .{ .name = "pkey_local", .kind = .string, .index = 116 },
    .{ .name = "pkey_plab", .kind = .string, .index = 361 },
    .{ .name = "pkey_xmit", .kind = .string, .index = 117 },
    .{ .name = "plab_norm", .kind = .string, .index = 147 },
    .{ .name = "pln", .kind = .string, .index = 147 },
    .{ .name = "porder", .kind = .string, .index = 334 },
    .{ .name = "print_rate", .kind = .number, .index = 28 },
    .{ .name = "print_screen", .kind = .string, .index = 118 },
    .{ .name = "prot", .kind = .string, .index = 33 },
    .{ .name = "prtr_non", .kind = .string, .index = 144 },
    .{ .name = "prtr_off", .kind = .string, .index = 119 },
    .{ .name = "prtr_on", .kind = .string, .index = 120 },
    .{ .name = "prtr_silent", .kind = .boolean, .index = 22 },
    .{ .name = "pulse", .kind = .string, .index = 283 },
    .{ .name = "qdial", .kind = .string, .index = 281 },
    .{ .name = "quick_dial", .kind = .string, .index = 281 },
    .{ .name = "rbim", .kind = .string, .index = 348 },
    .{ .name = "rc", .kind = .string, .index = 126 },
    .{ .name = "rcsd", .kind = .string, .index = 349 },
    .{ .name = "remove_clock", .kind = .string, .index = 276 },
    .{ .name = "rep", .kind = .string, .index = 121 },
    .{ .name = "repeat_char", .kind = .string, .index = 121 },
    .{ .name = "req_for_input", .kind = .string, .index = 215 },
    .{ .name = "req_mouse_pos", .kind = .string, .index = 357 },
    .{ .name = "reqmp", .kind = .string, .index = 357 },
    .{ .name = "reset_1string", .kind = .string, .index = 122 },
    .{ .name = "reset_2string", .kind = .string, .index = 123 },
    .{ .name = "reset_3string", .kind = .string, .index = 124 },
    .{ .name = "reset_file", .kind = .string, .index = 125 },
    .{ .name = "restore_cursor", .kind = .string, .index = 126 },
    .{ .name = "return_does_clr_eol", .kind = .boolean, .index = 43 },
    .{ .name = "rev", .kind = .string, .index = 34 },
    .{ .name = "rf", .kind = .string, .index = 125 },
    .{ .name = "rfi", .kind = .string, .index = 215 },
    .{ .name = "ri", .kind = .string, .index = 130 },
    .{ .name = "rin", .kind = .string, .index = 113 },
    .{ .name = "ritm", .kind = .string, .index = 321 },
    .{ .name = "rlm", .kind = .string, .index = 322 },
    .{ .name = "rmacs", .kind = .string, .index = 38 },
    .{ .name = "rmam", .kind = .string, .index = 152 },
    .{ .name = "rmclk", .kind = .string, .index = 276 },
    .{ .name = "rmcup", .kind = .string, .index = 40 },
    .{ .name = "rmdc", .kind = .string, .index = 41 },
    .{ .name = "rmicm", .kind = .string, .index = 323 },
    .{ .name = "rmir", .kind = .string, .index = 42 },
    .{ .name = "rmkx", .kind = .string, .index = 88 },
    .{ .name = "rmln", .kind = .string, .index = 157 },
    .{ .name = "rmm", .kind = .string, .index = 101 },
    .{ .name = "rmp", .kind = .string, .index = 145 },
    .{ .name = "rmpch", .kind = .string, .index = 380 },
    .{ .name = "rmsc", .kind = .string, .index = 382 },
    .{ .name = "rmso", .kind = .string, .index = 43 },
    .{ .name = "rmul", .kind = .string, .index = 44 },
    .{ .name = "rmxon", .kind = .string, .index = 150 },
    .{ .name = "row_addr_glitch", .kind = .boolean, .index = 33 },
    .{ .name = "row_address", .kind = .string, .index = 127 },
    .{ .name = "rs1", .kind = .string, .index = 122 },
    .{ .name = "rs2", .kind = .string, .index = 123 },
    .{ .name = "rs3", .kind = .string, .index = 124 },
    .{ .name = "rshm", .kind = .string, .index = 324 },
    .{ .name = "rsubm", .kind = .string, .index = 325 },
    .{ .name = "rsupm", .kind = .string, .index = 326 },
    .{ .name = "rum", .kind = .string, .index = 327 },
    .{ .name = "rwidm", .kind = .string, .index = 320 },
    .{ .name = "s0ds", .kind = .string, .index = 364 },
    .{ .name = "s1ds", .kind = .string, .index = 365 },
    .{ .name = "s2ds", .kind = .string, .index = 366 },
    .{ .name = "s3ds", .kind = .string, .index = 367 },
    .{ .name = "sam", .kind = .boolean, .index = 34 },
    .{ .name = "save_cursor", .kind = .string, .index = 128 },
    .{ .name = "sbim", .kind = .string, .index = 346 },
    .{ .name = "sc", .kind = .string, .index = 128 },
    .{ .name = "scancode_escape", .kind = .string, .index = 384 },
    .{ .name = "scesa", .kind = .string, .index = 385 },
    .{ .name = "scesc", .kind = .string, .index = 384 },
    .{ .name = "sclk", .kind = .string, .index = 274 },
    .{ .name = "scp", .kind = .string, .index = 301 },
    .{ .name = "scroll_forward", .kind = .string, .index = 129 },
    .{ .name = "scroll_reverse", .kind = .string, .index = 130 },
    .{ .name = "scs", .kind = .string, .index = 339 },
    .{ .name = "scsd", .kind = .string, .index = 347 },
    .{ .name = "sdrfq", .kind = .string, .index = 310 },
    .{ .name = "select_char_set", .kind = .string, .index = 339 },
    .{ .name = "semi_auto_right_margin", .kind = .boolean, .index = 34 },
    .{ .name = "set0_des_seq", .kind = .string, .index = 364 },
    .{ .name = "set1_des_seq", .kind = .string, .index = 365 },
    .{ .name = "set2_des_seq", .kind = .string, .index = 366 },
    .{ .name = "set3_des_seq", .kind = .string, .index = 367 },
    .{ .name = "set_a_attributes", .kind = .string, .index = 392 },
    .{ .name = "set_a_background", .kind = .string, .index = 360 },
    .{ .name = "set_a_foreground", .kind = .string, .index = 359 },
    .{ .name = "set_attributes", .kind = .string, .index = 131 },
    .{ .name = "set_background", .kind = .string, .index = 303 },
    .{ .name = "set_bottom_margin", .kind = .string, .index = 340 },
    .{ .name = "set_bottom_margin_parm", .kind = .string, .index = 341 },
    .{ .name = "set_clock", .kind = .string, .index = 274 },
    .{ .name = "set_color_band", .kind = .string, .index = 376 },
    .{ .name = "set_color_pair", .kind = .string, .index = 301 },
    .{ .name = "set_foreground", .kind = .string, .index = 302 },
    .{ .name = "set_left_margin", .kind = .string, .index = 271 },
    .{ .name = "set_left_margin_parm", .kind = .string, .index = 342 },
    .{ .name = "set_lr_margin", .kind = .string, .index = 368 },
    .{ .name = "set_page_length", .kind = .string, .index = 377 },
    .{ .name = "set_pglen_inch", .kind = .string, .index = 393 },
    .{ .name = "set_right_margin", .kind = .string, .index = 272 },
    .{ .name = "set_right_margin_parm", .kind = .string, .index = 343 },
    .{ .name = "set_tab", .kind = .string, .index = 132 },
    .{ .name = "set_tb_margin", .kind = .string, .index = 369 },
    .{ .name = "set_top_margin", .kind = .string, .index = 344 },
    .{ .name = "set_top_margin_parm", .kind = .string, .index = 345 },
    .{ .name = "set_window", .kind = .string, .index = 133 },
    .{ .name = "setab", .kind = .string, .index = 360 },
    .{ .name = "setaf", .kind = .string, .index = 359 },
    .{ .name = "setb", .kind = .string, .index = 303 },
    .{ .name = "setcolor", .kind = .string, .index = 376 },
    .{ .name = "setf", .kind = .string, .index = 302 },
    .{ .name = "sgr", .kind = .string, .index = 131 },
    .{ .name = "sgr0", .kind = .string, .index = 39 },
    .{ .name = "sgr1", .kind = .string, .index = 392 },
    .{ .name = "sitm", .kind = .string, .index = 311 },
    .{ .name = "slength", .kind = .string, .index = 393 },
    .{ .name = "slines", .kind = .string, .index = 377 },
    .{ .name = "slm", .kind = .string, .index = 312 },
    .{ .name = "smacs", .kind = .string, .index = 25 },
    .{ .name = "smam", .kind = .string, .index = 151 },
    .{ .name = "smcup", .kind = .string, .index = 28 },
    .{ .name = "smdc", .kind = .string, .index = 29 },
    .{ .name = "smgb", .kind = .string, .index = 340 },
    .{ .name = "smgbp", .kind = .string, .index = 341 },
    .{ .name = "smgl", .kind = .string, .index = 271 },
    .{ .name = "smglp", .kind = .string, .index = 342 },
    .{ .name = "smglr", .kind = .string, .index = 368 },
    .{ .name = "smgr", .kind = .string, .index = 272 },
    .{ .name = "smgrp", .kind = .string, .index = 343 },
    .{ .name = "smgt", .kind = .string, .index = 344 },
    .{ .name = "smgtb", .kind = .string, .index = 369 },
    .{ .name = "smgtp", .kind = .string, .index = 345 },
    .{ .name = "smicm", .kind = .string, .index = 313 },
    .{ .name = "smir", .kind = .string, .index = 31 },
    .{ .name = "smkx", .kind = .string, .index = 89 },
    .{ .name = "smln", .kind = .string, .index = 156 },
    .{ .name = "smm", .kind = .string, .index = 102 },
    .{ .name = "smpch", .kind = .string, .index = 379 },
    .{ .name = "smsc", .kind = .string, .index = 381 },
    .{ .name = "smso", .kind = .string, .index = 35 },
    .{ .name = "smul", .kind = .string, .index = 36 },
    .{ .name = "smxon", .kind = .string, .index = 149 },
    .{ .name = "snlq", .kind = .string, .index = 314 },
    .{ .name = "snrmq", .kind = .string, .index = 315 },
    .{ .name = "spinh", .kind = .number, .index = 18 },
    .{ .name = "spinv", .kind = .number, .index = 17 },
    .{ .name = "sshm", .kind = .string, .index = 316 },
    .{ .name = "ssubm", .kind = .string, .index = 317 },
    .{ .name = "ssupm", .kind = .string, .index = 318 },
    .{ .name = "start_bit_image", .kind = .string, .index = 346 },
    .{ .name = "start_char_set_def", .kind = .string, .index = 347 },
    .{ .name = "status_line_esc_ok", .kind = .boolean, .index = 16 },
    .{ .name = "stop_bit_image", .kind = .string, .index = 348 },
    .{ .name = "stop_char_set_def", .kind = .string, .index = 349 },
    .{ .name = "subcs", .kind = .string, .index = 350 },
    .{ .name = "subscript_characters", .kind = .string, .index = 350 },
    .{ .name = "sum", .kind = .string, .index = 319 },
    .{ .name = "supcs", .kind = .string, .index = 351 },
    .{ .name = "superscript_characters", .kind = .string, .index = 351 },
    .{ .name = "swidm", .kind = .string, .index = 309 },
    .{ .name = "tab", .kind = .string, .index = 134 },
    .{ .name = "tbc", .kind = .string, .index = 4 },
    .{ .name = "termcap_init2", .kind = .string, .index = 394 },
    .{ .name = "termcap_reset", .kind = .string, .index = 395 },
    .{ .name = "these_cause_cr", .kind = .string, .index = 352 },
    .{ .name = "tilde_glitch", .kind = .boolean, .index = 18 },
    .{ .name = "to_status_line", .kind = .string, .index = 135 },
    .{ .name = "tone", .kind = .string, .index = 282 },
    .{ .name = "transparent_underline", .kind = .boolean, .index = 19 },
    .{ .name = "tsl", .kind = .string, .index = 135 },
    .{ .name = "u0", .kind = .string, .index = 287 },
    .{ .name = "u1", .kind = .string, .index = 288 },
    .{ .name = "u2", .kind = .string, .index = 289 },
    .{ .name = "u3", .kind = .string, .index = 290 },
    .{ .name = "u4", .kind = .string, .index = 291 },
    .{ .name = "u5", .kind = .string, .index = 292 },
    .{ .name = "u6", .kind = .string, .index = 293 },
    .{ .name = "u7", .kind = .string, .index = 294 },
    .{ .name = "u8", .kind = .string, .index = 295 },
    .{ .name = "u9", .kind = .string, .index = 296 },
    .{ .name = "uc", .kind = .string, .index = 136 },
    .{ .name = "ul", .kind = .boolean, .index = 19 },
    .{ .name = "underline_char", .kind = .string, .index = 136 },
    .{ .name = "up_half_line", .kind = .string, .index = 137 },
    .{ .name = "user0", .kind = .string, .index = 287 },
    .{ .name = "user1", .kind = .string, .index = 288 },
    .{ .name = "user2", .kind = .string, .index = 289 },
    .{ .name = "user3", .kind = .string, .index = 290 },
    .{ .name = "user4", .kind = .string, .index = 291 },
    .{ .name = "user5", .kind = .string, .index = 292 },
    .{ .name = "user6", .kind = .string, .index = 293 },
    .{ .name = "user7", .kind = .string, .index = 294 },
    .{ .name = "user8", .kind = .string, .index = 295 },
    .{ .name = "user9", .kind = .string, .index = 296 },
    .{ .name = "virtual_terminal", .kind = .number, .index = 6 },
    .{ .name = "vpa", .kind = .string, .index = 127 },
    .{ .name = "vt", .kind = .number, .index = 6 },
    .{ .name = "wait", .kind = .string, .index = 286 },
    .{ .name = "wait_tone", .kind = .string, .index = 286 },
    .{ .name = "widcs", .kind = .number, .index = 29 },
    .{ .name = "wide_char_size", .kind = .number, .index = 29 },
    .{ .name = "width_status_line", .kind = .number, .index = 7 },
    .{ .name = "wind", .kind = .string, .index = 133 },
    .{ .name = "wingo", .kind = .string, .index = 278 },
    .{ .name = "wnum", .kind = .number, .index = 12 },
    .{ .name = "wsl", .kind = .number, .index = 7 },
    .{ .name = "xenl", .kind = .boolean, .index = 4 },
    .{ .name = "xhp", .kind = .boolean, .index = 3 },
    .{ .name = "xhpa", .kind = .boolean, .index = 30 },
    .{ .name = "xmc", .kind = .number, .index = 4 },
    .{ .name = "xoff_character", .kind = .string, .index = 154 },
    .{ .name = "xoffc", .kind = .string, .index = 154 },
    .{ .name = "xon", .kind = .boolean, .index = 20 },
    .{ .name = "xon_character", .kind = .string, .index = 153 },
    .{ .name = "xon_xoff", .kind = .boolean, .index = 20 },
    .{ .name = "xonc", .kind = .string, .index = 153 },
    .{ .name = "xsb", .kind = .boolean, .index = 2 },
    .{ .name = "xt", .kind = .boolean, .index = 17 },
    .{ .name = "xvpa", .kind = .boolean, .index = 33 },
    .{ .name = "zero_motion", .kind = .string, .index = 353 },
    .{ .name = "zerom", .kind = .string, .index = 353 },
};

fn isObsolete(kind: CapKind, index: u16) bool {
    return switch (kind) {
        .boolean => index >= BOOLWRITE,
        .number => index >= NUMWRITE,
        .string => index >= STRWRITE,
    };
}

/// Look up a standard capability by short or long name.
pub fn lookupCap(name: []const u8) ?CapRef {
    var lo: usize = 0;
    var hi: usize = cap_rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const row = cap_rows[mid];
        switch (std.mem.order(u8, name, row.name)) {
            .eq => return .{
                .kind = row.kind,
                .index = row.index,
                .obsolete = isObsolete(row.kind, row.index),
            },
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return null;
}

/// A decoded capability value in parsed source form.
pub const Value = union(enum) {
    boolean,
    number: i32,
    string: []const u8,
    cancelled,
};

pub const Target = struct {
    kind: CapKind,
    index: u16,
};

/// One capability occurrence in a parsed source entry.
pub const SourceCap = struct {
    /// Owned copy of the capability short or extended name.
    name: []const u8,
    value: Value,
    /// Effective capability kind when known (standard caps always have one).
    kind: ?CapKind,
    /// Standard table slot, or null for extended capabilities.
    target: ?Target,
    /// True for a source `*` marker or a legacy obsolete table entry.
    obsolete: bool,

    pub fn classification(self: SourceCap) Classification {
        if (self.obsolete) return .obsolete;
        return switch (self.value) {
            .boolean => .boolean,
            .number => .number,
            .string => .string,
            .cancelled => .cancelled,
        };
    }
};

/// Parsed source entry, distinct from the compiled `Termtype`.
pub const ParsedEntry = struct {
    /// Name field with trailing comma removed, borrowed from the source.
    names: []const u8,
    /// One-based line number of the name line.
    line: usize,
    /// Capabilities in source order. Later duplicates win on resolution.
    caps: []SourceCap,
    /// `use=` and `tc=` references in source order.
    uses: []const []const u8,

    pub fn primaryName(self: ParsedEntry) []const u8 {
        const bar = std.mem.indexOfScalar(u8, self.names, '|') orelse return self.names;
        return self.names[0..bar];
    }

    pub fn hasName(self: ParsedEntry, name: []const u8) bool {
        var parts = std.mem.splitScalar(u8, self.names, '|');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, std.mem.trim(u8, part, " \t"), name)) return true;
        }
        return false;
    }
};

/// Parse all entries in terminfo source text.
///
/// All allocations use `allocator`; release them with `freeEntries`.
pub fn parseSource(allocator: Allocator, source: []const u8) ![]ParsedEntry {
    var scanner = scan.EntryScanner.init(source);
    var entries: std.ArrayList(ParsedEntry) = .empty;
    errdefer {
        freeEntriesList(allocator, entries.items);
        entries.deinit(allocator);
    }

    while (try scanner.next(allocator)) |raw| {
        defer allocator.free(raw.body);
        const parsed = try parseRawEntry(allocator, raw);
        errdefer freeEntry(allocator, parsed);
        try entries.append(allocator, parsed);
    }
    return try entries.toOwnedSlice(allocator);
}

/// Free all allocations made by `parseSource`.
pub fn freeEntries(allocator: Allocator, entries: []ParsedEntry) void {
    freeEntriesList(allocator, entries);
    if (entries.len > 0) allocator.free(entries);
}

fn freeEntriesList(allocator: Allocator, entries: []ParsedEntry) void {
    for (entries) |entry| freeEntry(allocator, entry);
}

fn freeEntry(allocator: Allocator, entry: ParsedEntry) void {
    for (entry.caps) |cap| freeCap(allocator, cap);
    if (entry.caps.len > 0) allocator.free(entry.caps);
    for (entry.uses) |use_name| {
        if (use_name.len > 0) allocator.free(use_name);
    }
    if (entry.uses.len > 0) allocator.free(entry.uses);
}

fn freeCap(allocator: Allocator, cap: SourceCap) void {
    if (cap.name.len > 0) allocator.free(cap.name);
    switch (cap.value) {
        .string => |value| if (value.len > 0) allocator.free(value),
        else => {},
    }
}

/// Parse a single terminfo source entry from one scanner result.
fn parseRawEntry(allocator: Allocator, raw: scan.RawEntry) !ParsedEntry {
    var tokenizer = scan.Tokenizer.init(raw.body, allocator);
    defer tokenizer.deinit();

    var caps: std.ArrayList(SourceCap) = .empty;
    errdefer {
        for (caps.items) |cap| freeCap(allocator, cap);
        caps.deinit(allocator);
    }
    var uses: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (uses.items) |use_name| {
            if (use_name.len > 0) allocator.free(use_name);
        }
        uses.deinit(allocator);
    }

    while (try tokenizer.next()) |token| {
        if (token.kind == .string and
            (std.mem.eql(u8, token.name, "use") or std.mem.eql(u8, token.name, "tc")))
        {
            if (token.string.len == 0) continue;
            try uses.append(allocator, try allocator.dupe(u8, token.string));
            continue;
        }

        if (lookupCap(token.name)) |ref| {
            const obsolete = token.obsolete or ref.obsolete;
            const target: Target = .{ .kind = ref.kind, .index = ref.index };
            switch (token.kind) {
                .cancelled => try appendCap(allocator, &caps, token.name, .cancelled, ref.kind, target, obsolete),
                .boolean => switch (ref.kind) {
                    .boolean => try appendCap(allocator, &caps, token.name, .boolean, ref.kind, target, obsolete),
                    .string => {
                        // ncurses treats a string capability without `=`
                        // as an empty string.
                        const empty = try allocator.dupe(u8, "");
                        try appendCap(allocator, &caps, token.name, .{ .string = empty }, ref.kind, target, obsolete);
                    },
                    .number => {},
                },
                .number => if (ref.kind == .number) {
                    try appendCap(allocator, &caps, token.name, .{ .number = token.number }, ref.kind, target, obsolete);
                },
                .string => if (ref.kind == .string) {
                    const value = try allocator.dupe(u8, token.string);
                    try appendCap(allocator, &caps, token.name, .{ .string = value }, ref.kind, target, obsolete);
                },
            }
        } else {
            // Extended capability; kept in the parsed shape but not packed
            // into the fixed standard arrays.
            const kind: ?CapKind = switch (token.kind) {
                .boolean => .boolean,
                .number => .number,
                .string => .string,
                .cancelled => null,
            };
            const value: Value = switch (token.kind) {
                .boolean => .boolean,
                .number => .{ .number = token.number },
                .string => .{ .string = try allocator.dupe(u8, token.string) },
                .cancelled => .cancelled,
            };
            try appendCap(allocator, &caps, token.name, value, kind, null, token.obsolete);
        }
    }

    const cap_slice = try caps.toOwnedSlice(allocator);
    errdefer {
        for (cap_slice) |cap| freeCap(allocator, cap);
        if (cap_slice.len > 0) allocator.free(cap_slice);
    }
    const use_slice = try uses.toOwnedSlice(allocator);

    return .{
        .names = raw.names,
        .line = raw.line,
        .caps = cap_slice,
        .uses = use_slice,
    };
}

fn appendCap(
    allocator: Allocator,
    caps: *std.ArrayList(SourceCap),
    name: []const u8,
    value: Value,
    kind: ?CapKind,
    target: ?Target,
    obsolete: bool,
) !void {
    const owned_name = try allocator.dupe(u8, name);
    errdefer if (owned_name.len > 0) allocator.free(owned_name);
    try caps.append(allocator, .{
        .name = owned_name,
        .value = value,
        .kind = kind,
        .target = target,
        .obsolete = obsolete,
    });
}

const State = struct {
    booleans: [tt.BOOLCOUNT]tt.Boolean = @splat(tt.ABSENT_BOOLEAN),
    numbers: [tt.NUMCOUNT]i32 = @splat(tt.ABSENT_NUMERIC),
    strings: [tt.STRCOUNT]tt.String = @splat(tt.ABSENT_STRING),
};

fn entryState(entry: ParsedEntry) State {
    var state: State = .{};
    applyEntry(&state, entry);
    return state;
}

fn applyEntry(state: *State, entry: ParsedEntry) void {
    for (entry.caps) |cap| {
        const target = cap.target orelse continue;
        switch (target.kind) {
            .boolean => switch (cap.value) {
                .cancelled => state.booleans[target.index] = tt.CANCELLED_BOOLEAN,
                .boolean => state.booleans[target.index] = .on,
                else => {},
            },
            .number => switch (cap.value) {
                .cancelled => state.numbers[target.index] = tt.CANCELLED_NUMERIC,
                .number => |value| state.numbers[target.index] = value,
                else => {},
            },
            .string => switch (cap.value) {
                .cancelled => state.strings[target.index] = tt.CANCELLED_STRING,
                .string => |value| state.strings[target.index] = .{ .value = value },
                else => {},
            },
        }
    }
}

/// Port of `_nc_merge_entry`: values from `source` layer over `target`.
fn mergeState(target: *State, source: *const State) void {
    for (0..tt.BOOLCOUNT) |i| {
        if (target.booleans[i] != .cancelled) {
            switch (source.booleans[i]) {
                .cancelled => target.booleans[i] = .off,
                .on => target.booleans[i] = .on,
                else => {},
            }
        }
    }
    for (0..tt.NUMCOUNT) |i| {
        if (target.numbers[i] != tt.CANCELLED_NUMERIC) {
            const value = source.numbers[i];
            if (value == tt.CANCELLED_NUMERIC) {
                target.numbers[i] = tt.ABSENT_NUMERIC;
            } else if (value != tt.ABSENT_NUMERIC) {
                target.numbers[i] = value;
            }
        }
    }
    for (0..tt.STRCOUNT) |i| {
        if (std.meta.activeTag(target.strings[i]) != .cancelled) {
            switch (source.strings[i]) {
                .cancelled => target.strings[i] = tt.ABSENT_STRING,
                .value => |value| target.strings[i] = .{ .value = value },
                .absent => {},
            }
        }
    }
}

fn stateToTermtype(state: *const State, names: []const u8) Termtype {
    var result: Termtype = .{ .names = names };

    var bool_count: usize = 0;
    for (0..tt.BOOLCOUNT) |i| {
        result.booleans[i] = state.booleans[i];
        if (state.booleans[i].isTrue()) bool_count = i + 1;
    }

    var num_count: usize = 0;
    for (0..tt.NUMCOUNT) |i| {
        result.numbers[i] = state.numbers[i];
        if (state.numbers[i] != tt.ABSENT_NUMERIC) num_count = i + 1;
    }

    var str_count: usize = 0;
    for (0..tt.STRCOUNT) |i| {
        result.strings[i] = state.strings[i];
        if (std.meta.activeTag(state.strings[i]) != .absent) str_count = i + 1;
    }

    result.bool_count = bool_count;
    result.num_count = num_count;
    result.str_count = str_count;
    return result;
}

/// Find an entry by any alias in its name field (last match wins, matching
/// ncurses' in-core name scan).
pub fn findEntry(entries: []const ParsedEntry, name: []const u8) ?usize {
    var found: ?usize = null;
    for (entries, 0..) |entry, index| {
        if (entry.hasName(name)) found = index;
    }
    return found;
}

pub const ResolveError = error{
    UseNotFound,
    UseCycle,
    OutOfMemory,
};

const ResolveStatus = enum {
    unvisited,
    visiting,
    done,
};

/// Resolves `use=`/`tc=` references across parsed entries, memoizing resolved
/// per-entry states.
pub const Resolver = struct {
    allocator: Allocator,
    entries: []const ParsedEntry,
    states: []?*State,
    status: []ResolveStatus,

    pub fn init(allocator: Allocator, entries: []const ParsedEntry) ResolveError!Resolver {
        const states = try allocator.alloc(?*State, entries.len);
        errdefer allocator.free(states);
        @memset(states, null);
        const status = try allocator.alloc(ResolveStatus, entries.len);
        errdefer allocator.free(status);
        @memset(status, .unvisited);
        return .{
            .allocator = allocator,
            .entries = entries,
            .states = states,
            .status = status,
        };
    }

    pub fn deinit(self: *Resolver) void {
        for (self.states) |maybe_state| {
            if (maybe_state) |state| self.allocator.destroy(state);
        }
        self.allocator.free(self.states);
        self.allocator.free(self.status);
        self.* = undefined;
    }

    /// Resolve one parsed entry by index into compiled-shaped values.
    pub fn resolveIndex(self: *Resolver, index: usize) ResolveError!Termtype {
        const state = try self.getState(index);
        return stateToTermtype(state, self.entries[index].names);
    }

    /// Resolve one parsed entry by terminal name or alias.
    pub fn resolveName(self: *Resolver, name: []const u8) ResolveError!Termtype {
        const index = findEntry(self.entries, name) orelse return error.UseNotFound;
        return self.resolveIndex(index);
    }

    /// Resolve every parsed entry in source order.
    pub fn resolveAll(self: *Resolver) ResolveError![]Termtype {
        const result = try self.allocator.alloc(Termtype, self.entries.len);
        errdefer self.allocator.free(result);
        for (0..self.entries.len) |i| {
            result[i] = try self.resolveIndex(i);
        }
        return result;
    }

    fn getState(self: *Resolver, index: usize) ResolveError!*const State {
        switch (self.status[index]) {
            .done => return self.states[index].?,
            .visiting => return error.UseCycle,
            .unvisited => {},
        }

        const own = entryState(self.entries[index]);
        self.status[index] = .visiting;
        errdefer self.status[index] = .unvisited;

        var working = own;
        const uses = self.entries[index].uses;
        var i = uses.len;
        while (i > 0) {
            i -= 1;
            const used_index = findEntry(self.entries, uses[i]) orelse return error.UseNotFound;
            const used_state = try self.getState(used_index);
            mergeState(&working, used_state);
        }
        // The using entry itself layers over all of its use= entries.
        mergeState(&working, &own);

        const stored = try self.allocator.create(State);
        stored.* = working;
        self.states[index] = stored;
        self.status[index] = .done;
        return stored;
    }
};

const testing = std.testing;
const reader = @import("read.zig");

fn expectStringValue(actual: tt.String, expected: []const u8) !void {
    switch (actual) {
        .value => |value| try testing.expectEqualStrings(expected, value),
        else => return error.TestExpectedStringValue,
    }
}

fn expectStringTag(actual: tt.String, tag: std.meta.Tag(tt.String)) !void {
    try testing.expectEqual(tag, std.meta.activeTag(actual));
}

test "parses capabilities, classification, escapes, use and tc resolution" {
    const source =
        "# example source\n" ++
        "base-a|base a,\n" ++
        "\tam, cols#80, lines#25, cup=\\E[A,\n" ++
        "base-b|base b,\n" ++
        "\tcols#132, colors#8, lines#24,\n" ++
        "top|top entry,\n" ++
        "\tcols#90, cup@, tc=base-a, use=base-b,\n" ++
        "\tbel=^G, sgr0=\\E(B\\E[m, acsc=a\\,b, obsolete*,\n" ++
        "\tOTnl=\\n, XT, U8#1,\n";

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const entries = try parseSource(allocator, source);
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqualStrings("base-a", entries[0].primaryName());
    try testing.expectEqualStrings("base-b", entries[1].primaryName());
    try testing.expectEqualStrings("top", entries[2].primaryName());

    // The top entry records tc= and use= references in source order.
    try testing.expectEqual(@as(usize, 2), entries[2].uses.len);
    try testing.expectEqualStrings("base-a", entries[2].uses[0]);
    try testing.expectEqualStrings("base-b", entries[2].uses[1]);

    // Classification examples on the parsed source shape.
    const top_entry = entries[2];
    var saw_obsolete_boolean = false;
    var saw_obsolete_string = false;
    var saw_extended_bool = false;
    var saw_extended_number = false;
    for (top_entry.caps) |cap| {
        if (std.mem.eql(u8, cap.name, "obsolete")) {
            try testing.expectEqual(Classification.obsolete, cap.classification());
            saw_obsolete_boolean = true;
        } else if (std.mem.eql(u8, cap.name, "OTnl")) {
            try testing.expectEqual(Classification.obsolete, cap.classification());
            try testing.expectEqual(@as(?u16, 396), if (cap.target) |t| t.index else null);
            saw_obsolete_string = true;
        } else if (std.mem.eql(u8, cap.name, "XT")) {
            try testing.expectEqual(Classification.boolean, cap.classification());
            try testing.expect(cap.target == null);
            saw_extended_bool = true;
        } else if (std.mem.eql(u8, cap.name, "U8")) {
            try testing.expectEqual(Classification.number, cap.classification());
            try testing.expect(cap.target == null);
            saw_extended_number = true;
        } else if (std.mem.eql(u8, cap.name, "cup")) {
            try testing.expectEqual(Classification.cancelled, cap.classification());
        } else if (std.mem.eql(u8, cap.name, "bel")) {
            try expectValueString(&cap, "\x07");
        } else if (std.mem.eql(u8, cap.name, "sgr0")) {
            try expectValueString(&cap, "\x1b(B\x1b[m");
        } else if (std.mem.eql(u8, cap.name, "acsc")) {
            try expectValueString(&cap, "a,b");
        }
    }
    try testing.expect(saw_obsolete_boolean and saw_obsolete_string);
    try testing.expect(saw_extended_bool and saw_extended_number);

    var resolver = try Resolver.init(allocator, entries);
    const resolved = try resolver.resolveName("top");

    // Number: own cols#90 overrides both used entries.
    try testing.expectEqual(@as(i32, 90), resolved.numbers[0]);
    // First listed use= takes precedence over the later one in ncurses merge
    // order; base-a has lines#25 while base-b has lines#24.
    try testing.expectEqual(@as(i32, 25), resolved.numbers[2]);
    // colors comes from base-b where base-a has no value.
    try testing.expectEqual(@as(i32, 8), resolved.numbers[13]);
    // Boolean am inherited from base-a.
    try testing.expectEqual(tt.Boolean.on, resolved.booleans[1]);
    // Own cancellation wins over a value in a used entry.
    try expectStringTag(resolved.strings[10], .cancelled);
    // Directly parsed escapes on the using entry.
    try expectStringValue(resolved.strings[1], "\x07");
    try expectStringValue(resolved.strings[39], "\x1b(B\x1b[m");
    try expectStringValue(resolved.strings[146], "a,b");
    // Obsolete capability still occupies its compiled slot.
    try expectStringValue(resolved.strings[396], "\n");
}

fn expectValueString(cap: *const SourceCap, expected: []const u8) !void {
    switch (cap.value) {
        .string => |value| try testing.expectEqualStrings(expected, value),
        else => return error.TestExpectedStringValue,
    }
}

test "cancelled source booleans and absent defaults keep typed states" {
    const source =
        "base|base,\n" ++
        "\tam,\n" ++
        "cancel|base cancelled,\n" ++
        "\tam@,\n" ++
        "top|top,\n" ++
        "\tam@, xenl,\n" ++
        "child|child,\n" ++
        "\tuse=cancel,\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const entries = try parseSource(allocator, source);
    var resolver = try Resolver.init(allocator, entries);

    const base = try resolver.resolveName("base");
    try testing.expectEqual(tt.Boolean.on, base.booleans[1]);
    // A capability the source never mentions stays absent.
    try testing.expectEqual(tt.Boolean.absent, base.booleans[4]);

    const top = try resolver.resolveName("top");
    // Own `@` cancellation survives resolution.
    try testing.expectEqual(tt.Boolean.cancelled, top.booleans[1]);
    try testing.expectEqual(tt.Boolean.on, top.booleans[4]);

    // _nc_merge_entry turns a cancelled used boolean into FALSE.
    const child = try resolver.resolveName("child");
    try testing.expectEqual(tt.Boolean.off, child.booleans[1]);
}

test "later duplicate capabilities in one entry win" {
    const source =
        "dup|duplicate caps,\n" ++
        "\tcols#80, cols#132, bel=first, bel=second,\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const entries = try parseSource(allocator, source);
    var resolver = try Resolver.init(allocator, entries);
    const resolved = try resolver.resolveName("dup");
    try testing.expectEqual(@as(i32, 132), resolved.numbers[0]);
    try expectStringValue(resolved.strings[1], "second");
}

test "source entries release cleanly with freeEntries" {
    const source =
        "# ownership test\n" ++
        "owned|owned entry,\n" ++
        "\tcols#80, bel=^G, use=owned-base,\n" ++
        "owned-base|base,\n" ++
        "\tam,\n";

    const entries = try parseSource(testing.allocator, source);
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("owned-base", entries[0].uses[0]);
}

test "resolver reports missing and cyclic references" {
    const missing =
        "broken|missing use,\n" ++
        "\tuse=does-not-exist,\n";
    const cyclic =
        "loop-a|a,\n" ++
        "\tuse=loop-b,\n" ++
        "loop-b|b,\n" ++
        "\tuse=loop-a,\n";

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const missing_entries = try parseSource(allocator, missing);
    var missing_resolver = try Resolver.init(allocator, missing_entries);
    try testing.expectError(error.UseNotFound, missing_resolver.resolveName("broken"));

    const cyclic_entries = try parseSource(allocator, cyclic);
    var cyclic_resolver = try Resolver.init(allocator, cyclic_entries);
    try testing.expectError(error.UseCycle, cyclic_resolver.resolveName("loop-a"));
}

test "terminfo.src xterm-256color chain resolves like the compiled entry" {
    const source_path = "/Users/priyanshu/git/ncurses/misc/terminfo.src";
    const compiled_path = "/usr/share/terminfo/78/xterm-256color";

    std.Io.Dir.cwd().access(testing.io, source_path, .{}) catch return error.SkipZigTest;
    std.Io.Dir.cwd().access(testing.io, compiled_path, .{}) catch return error.SkipZigTest;

    const source = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        source_path,
        testing.allocator,
        .limited(4 << 20),
    );
    defer testing.allocator.free(source);
    const compiled_bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        compiled_path,
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(compiled_bytes);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const entries = try parseSource(allocator, source);
    try testing.expectEqual(@as(usize, 1816), entries.len);

    // Verify the sampled chain directly from the parsed source:
    // xterm-256color -> xterm+osc104, xterm+256color, xterm-new -> xterm-p370.
    const xterm_256 = findEntry(entries, "xterm-256color") orelse return error.MissingEntry;
    try testing.expectEqual(@as(usize, 3), entries[xterm_256].uses.len);
    try testing.expectEqualStrings("xterm+osc104", entries[xterm_256].uses[0]);
    try testing.expectEqualStrings("xterm+256color", entries[xterm_256].uses[1]);
    try testing.expectEqualStrings("xterm-new", entries[xterm_256].uses[2]);
    const xterm_new = findEntry(entries, "xterm-new") orelse return error.MissingEntry;
    try testing.expectEqualStrings("xterm-p370", entries[xterm_new].uses[0]);

    var resolver = try Resolver.init(allocator, entries);
    const resolved = try resolver.resolveName("xterm-256color");
    const compiled = try reader.parseEntry(compiled_bytes);

    try testing.expectEqualStrings(compiled.names, resolved.names);

    // Numbers: columns (cols = 80), max_colors (colors = 256), max_pairs.
    try testing.expectEqual(compiled.numbers[0], resolved.numbers[0]);
    try testing.expectEqual(@as(i32, 80), resolved.numbers[0]);
    try testing.expectEqual(compiled.numbers[13], resolved.numbers[13]);
    try testing.expectEqual(@as(i32, 256), resolved.numbers[13]);
    // pairs#0x10000 is clamped by tic's postprocessing to 32767 in the
    // compiled file, so compare the unclamped source value here.
    try testing.expectEqual(@as(i32, 65536), resolved.numbers[14]);

    // Booleans: auto_right_margin (am) and eat_newline_glitch (xenl).
    try testing.expectEqual(tt.Boolean.on, compiled.booleans[1]);
    try testing.expectEqual(compiled.booleans[1], resolved.booleans[1]);
    try testing.expectEqual(tt.Boolean.on, compiled.booleans[4]);
    try testing.expectEqual(compiled.booleans[4], resolved.booleans[4]);

    // Strings: cursor_address (cup) after escape decoding, clear_screen
    // (clear), bell (bel) via caret, and carriage_return (cr).
    try expectStringValue(compiled.strings[10], "\x1b[%i%p1%d;%p2%dH");
    try expectStringValue(resolved.strings[10], "\x1b[%i%p1%d;%p2%dH");
    try expectStringValue(compiled.strings[5], "\x1b[H\x1b[2J");
    try expectStringValue(resolved.strings[5], "\x1b[H\x1b[2J");
    try expectStringValue(compiled.strings[1], "\x07");
    try expectStringValue(resolved.strings[1], "\x07");
    try expectStringValue(compiled.strings[2], "\r");
    try expectStringValue(resolved.strings[2], "\r");

    // The compiled header's trimmed counts also agree with the resolved arrays.
    try testing.expectEqual(compiled.bool_count, resolved.bool_count);
    try testing.expectEqual(compiled.num_count, resolved.num_count);
    try testing.expectEqual(compiled.str_count, resolved.str_count);
}

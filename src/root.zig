//! root.zig is the root source file of the zcurses package.
const std = @import("std");

pub const version: std.SemanticVersion = .{ .major = 6, .minor = 4, .patch = 0 };

pub const options = @import("build_options");
pub const caps = @import("caps_table");

pub const core = .{
    .attr = @import("core/attr.zig"),
    .cell = @import("core/cell.zig"),
    .line = @import("core/line.zig"),
    .window = @import("core/window.zig"),
    .screen = @import("core/screen.zig"),
    .box = @import("core/box.zig"),
    .color = @import("core/color.zig"),
    .pair_alloc = @import("core/pair_alloc.zig"),
    .cchar = @import("core/cchar.zig"),
    .mb = @import("core/mb.zig"),
    .trace = @import("core/trace.zig"),
    .visbuf = @import("core/visbuf.zig"),
    .scrfile = @import("core/scrfile.zig"),
    .lifecycle = @import("core/lifecycle.zig"),
};

pub const input = .{
    .fifo = @import("input/fifo.zig"),
    .getch = @import("input/getch.zig"),
    .getstr = @import("input/getstr.zig"),
    .options = @import("input/options.zig"),
    .tries = @import("input/tries.zig"),
    .mouse = @import("input/mouse.zig"),
};

pub const tty = .{
    .termios = @import("tty/termios.zig"),
    .cost = @import("tty/cost.zig"),
    .mvcur = @import("tty/mvcur.zig"),
    .vidattr = @import("tty/vidattr.zig"),
    .putchar = @import("tty/putchar.zig"),
    .transform = @import("tty/transform.zig"),
    .update = @import("tty/update.zig"),
    .insdel_char = @import("tty/insdel_char.zig"),
    .scrolln = @import("tty/scrolln.zig"),
    .hardscroll = @import("tty/hardscroll.zig"),
    .clear = @import("tty/clear.zig"),
    .screen = @import("tty/screen.zig"),
    .hashmap = @import("tty/hashmap.zig"),
    .slk = @import("tty/slk.zig"),
    .sigwinch = @import("tty/sigwinch.zig"),
};

pub const progs = .{
    .tic = @import("progs/tic.zig"),
    .captoinfo = @import("progs/captoinfo.zig"),
    .toe = @import("progs/toe.zig"),
    .clear = @import("progs/clear.zig"),
    .tabs = @import("progs/tabs.zig"),
    .tty_settings = @import("progs/tty_settings.zig"),
    .tput = @import("progs/tput.zig"),
    .helpers = @import("progs/helpers.zig"),
    .tset = @import("progs/tset.zig"),
    .reset_cmd = @import("progs/reset_cmd.zig"),
    .infocmp = @import("progs/infocmp.zig"),
    .dump_entry = @import("progs/dump_entry.zig"),
    .capnames = @import("progs/capnames.zig"),
};

pub const base = .{
    .addch = @import("base/addch.zig"),
    .ops = @import("base/ops.zig"),
    .scroll = @import("base/scroll.zig"),
    .pad = @import("base/pad.zig"),
    .resize = @import("base/resize.zig"),
};

pub const tinfo = .{
    .termtype = @import("tinfo/termtype.zig"),
    .read = @import("tinfo/read.zig"),
    .write = @import("tinfo/write.zig"),
    .scan = @import("tinfo/scan.zig"),
    .parse = @import("tinfo/parse.zig"),
    .db = @import("tinfo/db.zig"),
    .setup = @import("tinfo/setup.zig"),
    .tparm = @import("tinfo/tparm.zig"),
    .tputs = @import("tinfo/tputs.zig"),
    .termcap_shim = @import("tinfo/termcap_shim.zig"),
};

pub const panel = @import("panel.zig");
pub const menu = @import("menu.zig");
pub const form = @import("form.zig");
pub const form_fields = @import("form/fields.zig");
pub const form_types = .{
    .enum_type = @import("form/types_enum.zig"),
    .regexp = @import("form/types_regex.zig"),
};
pub const form_driver = .{
    .narrow = @import("form/driver.zig"),
    .wide = @import("form/driver_w.zig"),
};

pub const gen = .{
    .fallback = @import("gen/fallback.zig"),
};

test "version reads 6.4" {
    try std.testing.expectEqual(@as(usize, 6), version.major);
    try std.testing.expectEqual(@as(usize, 4), version.minor);
    try std.testing.expectEqual(@as(usize, 0), version.patch);
}

test "wave 1 modules are reachable from the root" {
    _ = core;
    _ = tinfo;
    std.testing.refAllDecls(core.cell);
    std.testing.refAllDecls(core.attr);
    std.testing.refAllDecls(tinfo.termtype);
    std.testing.refAllDecls(tinfo.read);
}

test "wave 2 modules are reachable from the root" {
    std.testing.refAllDecls(core.line);
    std.testing.refAllDecls(core.window);
    std.testing.refAllDecls(core.screen);
    std.testing.refAllDecls(tinfo.write);
    std.testing.refAllDecls(tinfo.scan);
    std.testing.refAllDecls(tinfo.parse);
}

test "wave 3 modules are reachable from the root" {
    std.testing.refAllDecls(core.box);
    std.testing.refAllDecls(core.color);
    std.testing.refAllDecls(tinfo.db);
    std.testing.refAllDecls(tinfo.setup);
    std.testing.refAllDecls(gen.fallback);
}

test "wave 4 modules are reachable from the root" {
    std.testing.refAllDecls(core.pair_alloc);
    std.testing.refAllDecls(core.cchar);
    std.testing.refAllDecls(core.mb);
    std.testing.refAllDecls(base.addch);
    std.testing.refAllDecls(base.ops);
    std.testing.refAllDecls(base.scroll);
    std.testing.refAllDecls(tinfo.tparm);
    std.testing.refAllDecls(tinfo.tputs);
}

test "wave 5 modules are reachable from the root" {
    std.testing.refAllDecls(core.trace);
    std.testing.refAllDecls(core.visbuf);
    std.testing.refAllDecls(tty.termios);
    std.testing.refAllDecls(tty.cost);
    std.testing.refAllDecls(tty.mvcur);
    std.testing.refAllDecls(tty.vidattr);
    std.testing.refAllDecls(progs.tic);
}

test "wave 6 modules are reachable from the root" {
    std.testing.refAllDecls(core.scrfile);
    std.testing.refAllDecls(input.fifo);
    std.testing.refAllDecls(input.getch);
    std.testing.refAllDecls(input.getstr);
    std.testing.refAllDecls(tty.putchar);
    std.testing.refAllDecls(tty.transform);
    std.testing.refAllDecls(tty.update);
    std.testing.refAllDecls(tinfo.termcap_shim);
    std.testing.refAllDecls(progs.captoinfo);
    std.testing.refAllDecls(progs.toe);
    std.testing.refAllDecls(progs.clear);
    std.testing.refAllDecls(progs.tabs);
    std.testing.refAllDecls(progs.tty_settings);
}

test "wave 7 modules are reachable from the root" {
    std.testing.refAllDecls(input.options);
    std.testing.refAllDecls(tty.insdel_char);
    std.testing.refAllDecls(tty.scrolln);
    std.testing.refAllDecls(tty.hardscroll);
    std.testing.refAllDecls(base.pad);
    std.testing.refAllDecls(progs.tput);
    std.testing.refAllDecls(progs.helpers);
}

test "wave 8 modules are reachable from the root" {
    std.testing.refAllDecls(input.tries);
    std.testing.refAllDecls(tty.clear);
    std.testing.refAllDecls(tty.screen);
    std.testing.refAllDecls(tty.hashmap);
    std.testing.refAllDecls(tty.slk);
    std.testing.refAllDecls(progs.tset);
    std.testing.refAllDecls(progs.reset_cmd);
}

test "wave 9 modules are reachable from the root" {
    std.testing.refAllDecls(panel);
    std.testing.refAllDecls(menu);
    std.testing.refAllDecls(form);
    std.testing.refAllDecls(form_fields);
    std.testing.refAllDecls(base.resize);
    std.testing.refAllDecls(tty.sigwinch);
    std.testing.refAllDecls(progs.infocmp);
    std.testing.refAllDecls(progs.dump_entry);
    std.testing.refAllDecls(progs.capnames);
}

test "wave 10 modules are reachable from the root" {
    std.testing.refAllDecls(form_types.enum_type);
    std.testing.refAllDecls(form_types.regexp);
    std.testing.refAllDecls(form_driver.narrow);
    std.testing.refAllDecls(form_driver.wide);
}

test "wave 11 modules are reachable from the root" {
    std.testing.refAllDecls(input.mouse);
    std.testing.refAllDecls(core.lifecycle);
}

test "build options are exported" {
    _ = options.wide;
    _ = options.ext_colors;
    _ = options.trace;
    _ = options.sigwinch;
}

test "generated capability counts match ncurses Caps" {
    try std.testing.expectEqual(@as(usize, 44), caps.BOOLCOUNT);
    try std.testing.expectEqual(@as(usize, 39), caps.NUMCOUNT);
    try std.testing.expectEqual(@as(usize, 414), caps.STRCOUNT);
    try std.testing.expectEqual(caps.BOOLCOUNT + caps.NUMCOUNT + caps.STRCOUNT, caps.caps.len);
}

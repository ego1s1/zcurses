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
};

pub const tinfo = .{
    .termtype = @import("tinfo/termtype.zig"),
    .read = @import("tinfo/read.zig"),
    .write = @import("tinfo/write.zig"),
    .scan = @import("tinfo/scan.zig"),
    .parse = @import("tinfo/parse.zig"),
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

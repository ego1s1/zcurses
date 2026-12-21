const std = @import("std");
const zcurses = @import("zcurses");

pub fn main() void {
    std.debug.print("zcurses {f}\n", .{zcurses.version});
}

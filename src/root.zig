//! root.zig is the root source file of the zcurses package.
const std = @import("std");

pub const version: std.SemanticVersion = .{ .major = 6, .minor = 4, .patch = 0 };

test "version reads 6.4" {
    try std.testing.expectEqual(@as(usize, 6), version.major);
    try std.testing.expectEqual(@as(usize, 4), version.minor);
    try std.testing.expectEqual(@as(usize, 0), version.patch);
}

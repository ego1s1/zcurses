//! Typed scenario descriptors S1-S5 for the PR-004 pty harness.
//!
//! Each scenario is a named, deterministic input script plus terminal geometry.
//! The harness feeds `script` to the child program over the pty and captures raw
//! output bytes. Scenario scripts assume an ncurses program in keypad mode, so
//! cursor keys use the application-mode sequences (`\x1bOA` up, `\x1bOB` down,
//! `\x1bOD` left) that ncurses enables via `smkx`.

const std = @import("std");
const harness = @import("harness.zig");

pub const InputStep = harness.InputStep;

const key_up = "\x1bOA";
const key_down = "\x1bOB";
const key_left = "\x1bOD";

pub const Id = enum { s1, s2, s3, s4, s5 };

pub const Scenario = struct {
    id: Id,
    title: []const u8,
    description: []const u8,
    rows: u16,
    cols: u16,
    script: []const InputStep,
    /// Optional output marker gating scripted input (see harness.RunOptions).
    ready_marker: ?[]const u8 = null,
    expect_exit: u8 = 0,
};

/// 200 numbered CR-terminated lines ("line 000\r" .. "line 199\r"), 9 bytes each.
const s3_lines: [200 * 9]u8 = blk: {
    var buf: [200 * 9]u8 = undefined;
    for (0..200) |i| {
        const off = i * 9;
        buf[off..][0..5].* = "line ".*;
        buf[off + 5] = '0' + @as(u8, @intCast(i / 100));
        buf[off + 6] = '0' + @as(u8, @intCast((i / 10) % 10));
        buf[off + 7] = '0' + @as(u8, @intCast(i % 10));
        buf[off + 8] = '\r';
    }
    break :blk buf;
};

/// 12 numbered CR-terminated lines ("line 01\r" .. "line 12\r"), 8 bytes each.
const s4_lines: [12 * 8]u8 = blk: {
    var buf: [12 * 8]u8 = undefined;
    for (0..12) |i| {
        const off = i * 8;
        const n = i + 1;
        buf[off..][0..5].* = "line ".*;
        buf[off + 5] = '0' + @as(u8, @intCast(n / 10));
        buf[off + 6] = '0' + @as(u8, @intCast(n % 10));
        buf[off + 7] = '\r';
    }
    break :blk buf;
};

pub const s1 = Scenario{
    .id = .s1,
    .title = "one char edit",
    .description = "Type abc, move left one cell, insert X, quit. Final text is abXc.",
    .rows = 24,
    .cols = 80,
    .ready_marker = "zcurses PR-004 demo",
    .script = &.{
        .{ .delay_ms = 50, .bytes = "abc" },
        .{ .delay_ms = 50, .bytes = key_left },
        .{ .delay_ms = 50, .bytes = "X" },
        .{ .delay_ms = 50, .bytes = "q" },
    },
};

pub const s2 = Scenario{
    .id = .s2,
    .title = "full line rewrite",
    .description = "Type a first line, kill it with Ctrl-U, type a rewritten line, quit.",
    .rows = 24,
    .cols = 80,
    .script = &.{
        .{ .delay_ms = 150, .bytes = "first line" },
        .{ .delay_ms = 80, .bytes = "\x15" },
        .{ .delay_ms = 80, .bytes = "rewritten line" },
        .{ .delay_ms = 80, .bytes = "q" },
    },
};

pub const s3 = Scenario{
    .id = .s3,
    .title = "scroll up one over 200 framed lines",
    .description = "Type 200 numbered lines into a framed view, scroll up one line, quit.",
    .rows = 24,
    .cols = 80,
    .script = &.{
        .{ .delay_ms = 150, .bytes = &s3_lines },
        .{ .delay_ms = 250, .bytes = key_up },
        .{ .delay_ms = 150, .bytes = "q" },
    },
};

pub const s4 = Scenario{
    .id = .s4,
    .title = "insert line mid screen",
    .description = "Type 12 numbered lines, move up 6, open a line above, type text, quit.",
    .rows = 24,
    .cols = 80,
    .script = &.{
        .{ .delay_ms = 150, .bytes = &s4_lines },
        .{ .delay_ms = 100, .bytes = key_up, .repeat = 6 },
        .{ .delay_ms = 100, .bytes = "O" },
        .{ .delay_ms = 100, .bytes = "inserted mid line" },
        .{ .delay_ms = 60, .bytes = "\x1b" },
        .{ .delay_ms = 100, .bytes = "q" },
    },
};

pub const s5 = Scenario{
    .id = .s5,
    .title = "attribute heavy",
    .description = "Type text toggling bold (Ctrl-B), underline (Ctrl-U), reverse (Ctrl-R) and color (Ctrl-K) attributes, then scroll and quit.",
    .rows = 24,
    .cols = 80,
    .script = &.{
        .{ .delay_ms = 150, .bytes = "\x02bold text\x02 " },
        .{ .delay_ms = 30, .bytes = "\x1funderlined\x1f " },
        .{ .delay_ms = 30, .bytes = "\x12reverse\x12 " },
        .{ .delay_ms = 30, .bytes = "\x0bcyan\x0b " },
        .{ .delay_ms = 30, .bytes = "\x02\x1f\x12\x0bmixed attrs\x02\x1f\x12\x0b " },
        .{ .delay_ms = 50, .bytes = key_up, .repeat = 3 },
        .{ .delay_ms = 100, .bytes = "q" },
    },
};

pub const all = [_]Scenario{ s1, s2, s3, s4, s5 };

pub fn byId(id: Id) *const Scenario {
    return switch (id) {
        .s1 => &s1,
        .s2 => &s2,
        .s3 => &s3,
        .s4 => &s4,
        .s5 => &s5,
    };
}

/// Look up a scenario by name, accepting e.g. "s1", "S1", or "one char edit".
pub fn byName(name: []const u8) ?*const Scenario {
    for (&all) |*sc| {
        if (std.ascii.eqlIgnoreCase(name, @tagName(sc.id))) return sc;
        if (std.mem.eql(u8, name, sc.title)) return sc;
    }
    return null;
}

test "scenario descriptors S1 to S5 are present and well formed" {
    try std.testing.expectEqual(@as(usize, 5), all.len);
    const expected = [_]Id{ .s1, .s2, .s3, .s4, .s5 };
    for (expected, &all) |id, sc| {
        try std.testing.expectEqual(id, sc.id);
        try std.testing.expect(sc.title.len > 0);
        try std.testing.expect(sc.description.len > 0);
        try std.testing.expect(sc.rows == 24 and sc.cols == 80);
        try std.testing.expect(sc.script.len > 0);
        for (sc.script) |step| {
            try std.testing.expect(step.bytes.len > 0);
            try std.testing.expect(step.repeat >= 1);
        }
        try std.testing.expectEqual(id, byId(id).id);
        try std.testing.expectEqual(id, byName(@tagName(id)).?.id);
        try std.testing.expectEqualStrings(sc.title, byName(sc.title).?.title);
    }
    try std.testing.expect(byName("nope") == null);
}

test "scenario scripts encode the planned inputs" {
    // S1: abc, left, X, quit.
    try std.testing.expectEqualStrings("abc", s1.script[0].bytes);
    try std.testing.expectEqualStrings(key_left, s1.script[1].bytes);
    try std.testing.expectEqualStrings("X", s1.script[2].bytes);
    try std.testing.expectEqualStrings("q", s1.script[3].bytes);

    // S2: full line rewrite via kill-line.
    try std.testing.expectEqualStrings("first line", s2.script[0].bytes);
    try std.testing.expectEqualStrings("\x15", s2.script[1].bytes);
    try std.testing.expectEqualStrings("rewritten line", s2.script[2].bytes);

    // S3: 200 framed lines followed by one scroll-up.
    try std.testing.expectEqual(@as(usize, 200 * 9), s3.script[0].bytes.len);
    try std.testing.expectEqualStrings("line 000\r", s3.script[0].bytes[0..9]);
    try std.testing.expectEqualStrings("line 199\r", s3.script[0].bytes[199 * 9 ..][0..9]);
    try std.testing.expectEqual(@as(usize, 200), std.mem.count(u8, s3.script[0].bytes, "\r"));
    try std.testing.expectEqualStrings(key_up, s3.script[1].bytes);
    try std.testing.expectEqual(@as(u32, 1), s3.script[1].repeat);

    // S4: 12 lines, 6 up moves, open line, insert text, escape, quit.
    try std.testing.expectEqual(@as(usize, 12 * 8), s4.script[0].bytes.len);
    try std.testing.expectEqualStrings("line 01\r", s4.script[0].bytes[0..8]);
    try std.testing.expectEqualStrings("line 12\r", s4.script[0].bytes[11 * 8 ..][0..8]);
    try std.testing.expectEqualStrings(key_up, s4.script[1].bytes);
    try std.testing.expectEqual(@as(u32, 6), s4.script[1].repeat);
    try std.testing.expectEqualStrings("O", s4.script[2].bytes);
    try std.testing.expectEqualStrings("inserted mid line", s4.script[3].bytes);

    // S5: attribute toggles and scroll.
    try std.testing.expectEqualStrings("\x02bold text\x02 ", s5.script[0].bytes);
    try std.testing.expectEqualStrings(key_up, s5.script[5].bytes);
    try std.testing.expectEqual(@as(u32, 3), s5.script[5].repeat);
}

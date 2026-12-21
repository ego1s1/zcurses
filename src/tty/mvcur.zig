//! Cursor-motion optimization: direct addressing and local relative moves.
//!
//! Ports `relative_move` and the tactic selection of `onscreen_mvcur` from
//! ncurses 6.4 `ncurses/tty/lib_mvcur.c`, limited to this slice's tactics:
//! #0 direct cursor addressing (`cup`) and #1 local relative motion. The
//! carriage-return, home, last-line and wrap tactics belong to later slices.
//! Costs come from `cost.zig`.
//!
//! `CursorState` tracks the physical cursor. It starts unknown, like the C
//! `_cursrow`/`_curscol` -1 sentinel, and only becomes known after a move this
//! module can account for exactly. Relative tactics are forbidden while it is
//! unknown, because they assume a known starting point.

const std = @import("std");
const tparm = @import("../tinfo/tparm.zig");
const cost = @import("cost.zig");

pub const CapsView = cost.CapsView;
pub const CostTable = cost.CostTable;
pub const infinite = cost.infinite;
pub const Error = cost.Error;

/// Why a move could not be made.
pub const MoveError = Error || error{
    /// Neither cup nor a local relative sequence can express the move.
    NoMotion,
};

/// The tactics this slice implements.
pub const Tactic = enum {
    /// #0: absolute addressing through cup.
    cup,
    /// #1: relative motion through hpa/vpa and the cursor caps.
    local,
};

pub const Choice = struct {
    tactic: Tactic,
    cost: u32,
};

pub const Position = struct {
    row: i32,
    col: i32,
};

/// Cursor position as far as the optimizer can track it.
///
/// Negative components mean unknown, matching ncurses' `_cursrow`/`_curscol`
/// sentinel of -1. Unknown is the state after output the optimizer cannot
/// account for, and the reason relative tactics are skipped.
pub const CursorState = struct {
    row: i32 = -1,
    col: i32 = -1,

    pub fn unknown() CursorState {
        return .{};
    }

    pub fn at(row: i32, col: i32) CursorState {
        return .{ .row = row, .col = col };
    }

    pub fn isKnown(self: CursorState) bool {
        return self.row >= 0 and self.col >= 0;
    }

    pub fn position(self: CursorState) ?Position {
        if (!self.isKnown()) return null;
        return .{ .row = self.row, .col = self.col };
    }

    /// Forget the position after output that cannot be tracked.
    pub fn invalidate(self: *CursorState) void {
        self.row = -1;
        self.col = -1;
    }
};

/// Wrap a target coordinate into the screen the way `_nc_real_mvcur` prepares
/// its target: columns past the right edge carry whole rows, then the row
/// clamps to the last line. Negative coordinates clamp to the top left.
pub fn normalize(row: i32, col: i32, rows: i32, cols: i32) Position {
    std.debug.assert(rows > 0 and cols > 0);

    var y: i64 = row;
    var x: i64 = col;
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x >= cols) {
        y += @divTrunc(x, cols);
        x = @rem(x, cols);
    }
    if (y > rows - 1) y = rows - 1;
    return .{ .row = @intCast(y), .col = @intCast(x) };
}

/// Cost of tactic 1 alone, or `infinite` when no relative sequence exists.
pub fn localCost(caps: CapsView, costs: CostTable, from: Position, to: Position) u32 {
    return Plan.build(caps, costs, from, to).totalCost();
}

/// Pick the cheaper of cup and local relative motion.
///
/// Mirrors `onscreen_mvcur`: cup is considered first, local motion only when
/// the starting position is known, and a tie keeps cup because C requires
/// `newcost < usecost`. Returns null when neither tactic is available.
pub fn choose(caps: CapsView, costs: CostTable, from: CursorState, to: Position) ?Choice {
    var best: ?Choice = null;
    if (caps.cup != null) {
        best = .{ .tactic = .cup, .cost = costs.cup };
    }
    if (from.position()) |start| {
        const local = localCost(caps, costs, start, to);
        if (local != infinite and (best == null or local < best.?.cost)) {
            best = .{ .tactic = .local, .cost = local };
        }
    }
    return best;
}

/// Move the cursor to (`to_row`, `to_col`) and update `state`.
///
/// The target is normalized into the screen first. Returns the tactic used,
/// or null when the cursor is already there. `error.NoMotion` leaves the state
/// untouched; a write error invalidates it, because partial output may have
/// reached the terminal.
pub fn move(
    writer: *std.Io.Writer,
    state: *CursorState,
    caps: CapsView,
    costs: CostTable,
    rows: i32,
    cols: i32,
    to_row: i32,
    to_col: i32,
) MoveError!?Tactic {
    const target = normalize(to_row, to_col, rows, cols);
    if (state.isKnown() and state.row == target.row and state.col == target.col) {
        return null;
    }

    const choice = choose(caps, costs, state.*, target) orelse return error.NoMotion;
    emitMove(writer, caps, costs, choice.tactic, state.position(), target) catch |err| {
        state.invalidate();
        return err;
    };
    state.row = target.row;
    state.col = target.col;
    return choice.tactic;
}

fn emitMove(
    writer: *std.Io.Writer,
    caps: CapsView,
    costs: CostTable,
    tactic: Tactic,
    from: ?Position,
    to: Position,
) Error!void {
    switch (tactic) {
        .cup => try expand(writer, caps.cup.?, &.{ to.row, to.col }),
        .local => {
            const plan = Plan.build(caps, costs, from.?, to);
            switch (plan.vertical) {
                .none, .impossible => {},
                .move => |axis| try emitAxis(writer, axis, to.row),
            }
            switch (plan.horizontal) {
                .none, .impossible => {},
                .move => |axis| try emitAxis(writer, axis, to.col),
            }
        },
    }
}

fn expand(writer: *std.Io.Writer, cap: []const u8, params: []const i32) Error!void {
    std.debug.assert(params.len <= tparm.max_params);

    var values: [tparm.max_params]tparm.Value = @splat(.{ .number = 0 });
    for (params, 0..) |param, i| values[i] = .{ .number = param };
    return tparm.expand(writer, cap, values[0..params.len]);
}

/// One axis of a relative move: the winning capability and how to use it.
const Axis = struct {
    cap: []const u8,
    kind: Kind,
    /// Distance moved on this axis, for parameterized and repeated output.
    distance: i32,
    cost: u32,

    const Kind = enum {
        /// Absolute positioning (hpa/vpa) at the target coordinate.
        absolute,
        /// One parameterized cap using `distance`.
        parameterized,
        /// A one-column/row cap repeated `distance` times.
        repeated,
    };
};

/// Outcome of planning one axis.
const AxisPlan = union(enum) {
    /// No motion is needed on this axis.
    none,
    /// Motion is needed but no capability can express it.
    impossible,
    move: Axis,
};

/// The cheapest relative sequence for a move, shared by costing and output.
const Plan = struct {
    vertical: AxisPlan,
    horizontal: AxisPlan,

    fn build(caps: CapsView, costs: CostTable, from: Position, to: Position) Plan {
        return .{
            .vertical = verticalAxis(caps, costs, from.row, to.row),
            .horizontal = horizontalAxis(caps, costs, from.col, to.col),
        };
    }

    fn totalCost(self: Plan) u32 {
        var total: u32 = 0;
        for ([_]AxisPlan{ self.vertical, self.horizontal }) |axis| {
            switch (axis) {
                .impossible => return infinite,
                .move => |motion| total +|= motion.cost,
                .none => {},
            }
        }
        return total;
    }
};

fn verticalAxis(caps: CapsView, costs: CostTable, from: i32, to: i32) AxisPlan {
    if (from == to) return .none;
    const down = to > from;
    // A cursor_down that is a newline can scroll at the bottom line, so C
    // never repeats it.
    const repeat_ok = !(down and caps.cud1 != null and std.mem.eql(u8, caps.cud1.?, "\n"));
    return planAxis(.{
        .absolute = caps.vpa,
        .absolute_cost = costs.vpa,
        .parm = if (down) caps.cud else caps.cuu,
        .parm_cost = if (down) costs.cud else costs.cuu,
        .single = if (down) caps.cud1 else caps.cuu1,
        .single_cost = if (down) costs.cud1 else costs.cuu1,
        .distance = axisDistance(from, to),
        .repeat_ok = repeat_ok,
    });
}

fn horizontalAxis(caps: CapsView, costs: CostTable, from: i32, to: i32) AxisPlan {
    if (from == to) return .none;
    const right = to > from;
    return planAxis(.{
        .absolute = caps.hpa,
        .absolute_cost = costs.hpa,
        .parm = if (right) caps.cuf else caps.cub,
        .parm_cost = if (right) costs.cuf else costs.cub,
        .single = if (right) caps.cuf1 else caps.cub1,
        .single_cost = if (right) costs.cuf1 else costs.cub1,
        .distance = axisDistance(from, to),
        .repeat_ok = true,
    });
}

/// Candidates for one axis, in the order `relative_move` tries them.
const AxisChoice = struct {
    absolute: ?[]const u8,
    absolute_cost: u32,
    parm: ?[]const u8,
    parm_cost: u32,
    single: ?[]const u8,
    single_cost: u32,
    distance: i32,
    repeat_ok: bool,
};

fn planAxis(choice: AxisChoice) AxisPlan {
    var best: ?Axis = null;
    if (choice.absolute) |cap| {
        best = .{ .cap = cap, .kind = .absolute, .distance = 0, .cost = choice.absolute_cost };
    }
    if (choice.parm) |cap| {
        if (best == null or choice.parm_cost < best.?.cost) {
            best = .{ .cap = cap, .kind = .parameterized, .distance = choice.distance, .cost = choice.parm_cost };
        }
    }
    if (choice.repeat_ok) {
        if (choice.single) |cap| {
            const repeated = @as(u32, @intCast(choice.distance)) *| choice.single_cost;
            if (best == null or repeated < best.?.cost) {
                best = .{ .cap = cap, .kind = .repeated, .distance = choice.distance, .cost = repeated };
            }
        }
    }
    return if (best) |axis| .{ .move = axis } else .impossible;
}

fn axisDistance(from: i32, to: i32) i32 {
    const diff: i64 = @as(i64, to) - @as(i64, from);
    return @intCast(@min(@abs(diff), @as(u64, std.math.maxInt(i32))));
}

fn emitAxis(writer: *std.Io.Writer, axis: Axis, absolute: i32) Error!void {
    switch (axis.kind) {
        .absolute => try expand(writer, axis.cap, &.{absolute}),
        .parameterized => try expand(writer, axis.cap, &.{axis.distance}),
        .repeated => {
            var remaining = axis.distance;
            while (remaining > 0) : (remaining -= 1) {
                try writer.writeAll(axis.cap);
            }
        },
    }
}

const testing = std.testing;

/// Capability set shaped like xterm-256color's movement strings.
fn testCaps() CapsView {
    return .{
        .cup = "\x1b[%i%p1%d;%p2%dH",
        .home = "\x1b[H",
        .cr = "\r",
        .cub1 = "\x08",
        .cuf1 = "\x1b[C",
        .cud1 = "\n",
        .cuu1 = "\x1b[A",
        .cub = "\x1b[%p1%dD",
        .cuf = "\x1b[%p1%dC",
        .cud = "\x1b[%p1%dB",
        .cuu = "\x1b[%p1%dA",
        .hpa = "\x1b[%i%p1%dG",
        .vpa = "\x1b[%i%p1%dd",
    };
}

fn testCosts() !CostTable {
    return CostTable.fromCaps(testCaps());
}

test "tactic selection: cup for far moves, local for adjacent moves" {
    const caps = testCaps();
    const costs = try testCosts();

    const far = choose(caps, costs, CursorState.at(0, 0), .{ .row = 20, .col = 70 }).?;
    try testing.expectEqual(Tactic.cup, far.tactic);
    try testing.expectEqual(costs.cup, far.cost);

    for ([_]Position{
        .{ .row = 10, .col = 11 },
        .{ .row = 10, .col = 9 },
        .{ .row = 11, .col = 10 },
        .{ .row = 9, .col = 10 },
    }) |target| {
        const near = choose(caps, costs, CursorState.at(10, 10), target).?;
        try testing.expectEqual(Tactic.local, near.tactic);
    }
}

test "equal costs keep cup" {
    const caps = CapsView{ .cup = "x", .cuf1 = "y" };
    const costs = CostTable{ .cup = 3, .cuf1 = 3 };
    const choice = choose(caps, costs, CursorState.at(0, 0), .{ .row = 0, .col = 1 }).?;
    try testing.expectEqual(Tactic.cup, choice.tactic);
}

test "unknown cursor state forbids local tactics" {
    const caps = testCaps();
    const costs = try testCosts();
    const target = Position{ .row = 0, .col = 1 };

    const choice = choose(caps, costs, CursorState.unknown(), target).?;
    try testing.expectEqual(Tactic.cup, choice.tactic);

    var without_cup = caps;
    without_cup.cup = null;
    try testing.expectEqual(
        @as(?Choice, null),
        choose(without_cup, costs, CursorState.unknown(), target),
    );
}

test "cursor lands exactly over a coordinate matrix with clamping" {
    const caps = testCaps();
    const costs = try testCosts();
    const rows: i32 = 24;
    const cols: i32 = 80;

    const targets = [_]Position{
        .{ .row = 0, .col = 0 },
        .{ .row = 0, .col = 1 },
        .{ .row = 12, .col = 40 },
        .{ .row = 23, .col = 79 },
        .{ .row = 0, .col = 80 }, // one full row down
        .{ .row = 0, .col = 100 }, // row 1, column 20
        .{ .row = 30, .col = 5 }, // clamped to the last line
        .{ .row = -4, .col = -9 }, // clamped to the top left
        .{ .row = 5, .col = -1 }, // clamped to column 0
    };

    var state = CursorState.unknown();
    var buffer: [512]u8 = undefined;
    for (targets) |target| {
        var writer = std.Io.Writer.fixed(&buffer);
        _ = try move(&writer, &state, caps, costs, rows, cols, target.row, target.col);
        const want = normalize(target.row, target.col, rows, cols);
        try testing.expectEqual(want.row, state.row);
        try testing.expectEqual(want.col, state.col);
    }

    // Local-only walk: with cup removed every step still lands exactly.
    var local_caps = caps;
    local_caps.cup = null;
    const local_costs = try CostTable.fromCaps(local_caps);
    var local_state = CursorState.at(10, 10);
    for ([_][2]i32{
        .{ 10, 11 }, .{ 10, 9 },  .{ 11, 10 }, .{ 9, 10 }, .{ 11, 11 },
        .{ 9, 9 },   .{ 10, 85 }, .{ -3, 4 },
    }) |step| {
        var writer = std.Io.Writer.fixed(&buffer);
        _ = try move(&writer, &local_state, local_caps, local_costs, rows, cols, step[0], step[1]);
        const want = normalize(step[0], step[1], rows, cols);
        try testing.expectEqual(want.row, local_state.row);
        try testing.expectEqual(want.col, local_state.col);
    }
}

test "cup expands with the normalized target" {
    const caps = testCaps();
    const costs = try testCosts();
    var state = CursorState.unknown();
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);

    _ = try move(&writer, &state, caps, costs, 24, 80, 23, 79);
    try testing.expectEqualStrings("\x1b[24;80H", writer.buffered());
}

test "already at the target writes nothing" {
    const caps = testCaps();
    const costs = try testCosts();
    var state = CursorState.at(3, 4);
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);

    try testing.expectEqual(@as(?Tactic, null), try move(&writer, &state, caps, costs, 24, 80, 3, 4));
    try testing.expectEqual(@as(usize, 0), writer.buffered().len);
}

test "unknown state without cup cannot move" {
    var caps = testCaps();
    caps.cup = null;
    const costs = try CostTable.fromCaps(caps);
    var state = CursorState.unknown();
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);

    try testing.expectError(error.NoMotion, move(&writer, &state, caps, costs, 24, 80, 1, 1));
    try testing.expect(!state.isKnown());
}

test "partial output invalidates the cursor state" {
    const caps = testCaps();
    const costs = try testCosts();
    var state = CursorState.at(0, 0);
    var buffer: [1]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);

    try testing.expectError(error.WriteFailed, move(&writer, &state, caps, costs, 24, 80, 20, 70));
    try testing.expect(!state.isKnown());

    // The next move must re-establish the position absolutely.
    const choice = choose(caps, costs, state, .{ .row = 0, .col = 1 }).?;
    try testing.expectEqual(Tactic.cup, choice.tactic);
}

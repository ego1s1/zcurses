//! Enum and user-defined field types: the validation half of ncurses form's
//! TYPE_ENUM and the generic fieldtype. Mirrors fty_enum.c and fty_generic.c.
//!
//! TYPE_ENUM's argument is a NUL-terminated keyword list plus case and
//! uniqueness flags. Here the list is a slice and the flags collapse to
//! `case_sensitive`: this validator only accepts exact keyword matches, and
//! uniqueness only disambiguates partial matches, so it has no effect. As in
//! C an empty list is a legal argument that validates nothing. The C check
//! rewrites buffer 0 with the matched keyword; that side effect belongs to
//! the form driver.
//!
//! The generic type mirrors _nc_generic_fieldtype: caller-supplied callbacks
//! over a caller-owned context. `user()` builds the type-erased descriptor
//! that dispatch tables store from callbacks that keep their context type,
//! and enforces the C rule that at least one check callback exists.

const std = @import("std");

// ---------------------------------------------------------------------------
// TYPE_ENUM
// ---------------------------------------------------------------------------

/// C Compare() result: how a keyword relates to one field buffer.
pub const Match = enum { none, partial, exact };

fn equalByte(a: u8, b: u8, case_sensitive: bool) bool {
    return if (case_sensitive) a == b else std.ascii.toUpper(a) == std.ascii.toUpper(b);
}

fn skipBlanks(s: []const u8, index: *usize) void {
    while (index.* < s.len and s[index.*] == ' ') index.* += 1;
}

/// One enum field type with its keyword list (C enumARG).
pub const Enum = struct {
    /// C kwds: the keyword list, borrowed from the caller. May be empty.
    choices: []const []const u8,
    /// C checkcase: compare exactly when true, fold ASCII case when false.
    case_sensitive: bool = true,

    /// Port of Compare(): blanks around both texts are ignored, and a buffer
    /// that stops short of the keyword is a partial match.
    pub fn compare(self: Enum, choice: []const u8, buffer: []const u8) Match {
        const text = buffer[0..(std.mem.indexOfScalar(u8, buffer, 0) orelse buffer.len)];

        var c: usize = 0;
        var b: usize = 0;
        skipBlanks(choice, &c);
        skipBlanks(text, &b);

        if (b == text.len) {
            return if (c == choice.len) .exact else .none;
        }

        // C compares the NUL terminators too, so keep the last keyword byte
        // it looked at: a buffer that ends first is only a partial match.
        var last: u8 = 0;
        while (true) {
            const cs: u8 = if (c < choice.len) choice[c] else 0;
            const bs: u8 = if (b < text.len) text[b] else 0;
            last = cs;
            c += 1;
            if (!equalByte(cs, bs, self.case_sensitive)) break;
            b += 1;
            if (bs == 0) return .exact;
        }

        var rest = b;
        skipBlanks(text, &rest);
        if (rest != text.len) return .none;
        return if (last != 0) .partial else .exact;
    }

    /// Index of the keyword the buffer names exactly, or null.
    pub fn indexOf(self: Enum, buffer: []const u8) ?usize {
        for (self.choices, 0..) |choice, index| {
            if (self.compare(choice, buffer) == .exact) return index;
        }
        return null;
    }

    /// C Check_Enum_Field for exact matches only.
    pub fn validate(self: Enum, buffer: []const u8) bool {
        return self.indexOf(buffer) != null;
    }
};

// ---------------------------------------------------------------------------
// Generic user type
// ---------------------------------------------------------------------------

/// Type-erased user field type for dispatch tables (C FIELDTYPE with
/// _GENERIC). Build one with user().
pub const User = struct {
    context: *anyopaque,
    /// C field_check. Null means a field is always valid, as in C.
    validateFn: ?*const fn (context: *anyopaque, buffer: []const u8) bool,
    /// C char_check. Null accepts anything but control characters.
    charCheckFn: ?*const fn (context: *anyopaque, ch: u8) bool = null,
    /// C next/prev choice callbacks.
    nextFn: ?*const fn (context: *anyopaque, buffer: []const u8) ?[]const u8 = null,
    prevFn: ?*const fn (context: *anyopaque, buffer: []const u8) ?[]const u8 = null,
    /// C genericarg: maps the stored argument to the context a check uses.
    resolveFn: ?*const fn (context: *anyopaque) *anyopaque = null,
    /// C freearg.
    freeFn: ?*const fn (context: *anyopaque) void = null,

    fn resolved(self: User) *anyopaque {
        const resolve = self.resolveFn orelse return self.context;
        return resolve(self.context);
    }

    pub fn validate(self: User, buffer: []const u8) bool {
        const check = self.validateFn orelse return true;
        return check(self.resolved(), buffer);
    }

    pub fn charCheck(self: User, ch: u8) bool {
        const check = self.charCheckFn orelse return !std.ascii.isControl(ch);
        return check(self.resolved(), ch);
    }

    pub fn next(self: User, buffer: []const u8) ?[]const u8 {
        const step = self.nextFn orelse return null;
        return step(self.resolved(), buffer);
    }

    pub fn previous(self: User, buffer: []const u8) ?[]const u8 {
        const step = self.prevFn orelse return null;
        return step(self.resolved(), buffer);
    }

    /// C freearg: release the caller-owned context.
    pub fn deinit(self: User) void {
        const free = self.freeFn orelse return;
        free(self.context);
    }
};

/// The callbacks of one user type. Context is the typed replacement for the
/// C void* argument and stays owned by the caller.
pub fn Callbacks(comptime Context: type) type {
    return struct {
        /// C field_check.
        validate: ?*const fn (context: *Context, buffer: []const u8) bool = null,
        /// C char_check.
        charCheck: ?*const fn (context: *Context, ch: u8) bool = null,
        /// C next/prev choice callbacks.
        next: ?*const fn (context: *Context, buffer: []const u8) ?[]const u8 = null,
        prev: ?*const fn (context: *Context, buffer: []const u8) ?[]const u8 = null,
        /// C genericarg: map the stored argument to the context a check uses.
        /// The C implementation is the identity.
        resolve: ?*const fn (context: *Context) *Context = null,
        /// C freearg.
        free: ?*const fn (context: *Context) void = null,
    };
}

/// C _nc_generic_fieldtype: build a user type over a typed context. At least
/// one of the validate and charCheck callbacks is required (E_BAD_ARGUMENT in
/// C, error.BadArgument here). The callbacks are comptime-known so the erased
/// adapter can be monomorphized for them.
pub fn user(
    comptime Context: type,
    context: *Context,
    comptime callbacks: Callbacks(Context),
) error{BadArgument}!User {
    if (callbacks.validate == null and callbacks.charCheck == null) return error.BadArgument;

    const Adapter = struct {
        fn resolve(ctx: *anyopaque) *anyopaque {
            const typed: *Context = @ptrCast(@alignCast(ctx));
            const resolve_fn = callbacks.resolve orelse return typed;
            return resolve_fn(typed);
        }

        fn validate(ctx: *anyopaque, buffer: []const u8) bool {
            const check = callbacks.validate orelse return true;
            const typed: *Context = @ptrCast(@alignCast(ctx));
            return check(typed, buffer);
        }

        fn charCheck(ctx: *anyopaque, ch: u8) bool {
            const check = callbacks.charCheck orelse return !std.ascii.isControl(ch);
            const typed: *Context = @ptrCast(@alignCast(ctx));
            return check(typed, ch);
        }

        fn next(ctx: *anyopaque, buffer: []const u8) ?[]const u8 {
            const step = callbacks.next orelse return null;
            const typed: *Context = @ptrCast(@alignCast(ctx));
            return step(typed, buffer);
        }

        fn prev(ctx: *anyopaque, buffer: []const u8) ?[]const u8 {
            const step = callbacks.prev orelse return null;
            const typed: *Context = @ptrCast(@alignCast(ctx));
            return step(typed, buffer);
        }

        fn free(ctx: *anyopaque) void {
            const release = callbacks.free orelse return;
            release(@ptrCast(@alignCast(ctx)));
        }
    };

    return .{
        .context = context,
        .validateFn = Adapter.validate,
        .charCheckFn = Adapter.charCheck,
        .nextFn = Adapter.next,
        .prevFn = Adapter.prev,
        .resolveFn = Adapter.resolve,
        .freeFn = if (callbacks.free != null) Adapter.free else null,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "enum compare ignores blanks and classifies partial matches" {
    const choices = [_][]const u8{ "one", "two", "three" };
    const typ = Enum{ .choices = &choices };

    try std.testing.expectEqual(Match.exact, typ.compare("one", "one"));
    try std.testing.expectEqual(Match.exact, typ.compare("one", "  one  "));
    try std.testing.expectEqual(Match.exact, typ.compare(" one", "one"));
    try std.testing.expectEqual(Match.partial, typ.compare("one", "on"));
    try std.testing.expectEqual(Match.partial, typ.compare("one", "on "));
    try std.testing.expectEqual(Match.none, typ.compare("one", "onex"));
    try std.testing.expectEqual(Match.none, typ.compare("one", "onx"));
    try std.testing.expectEqual(Match.none, typ.compare("one", ""));
    try std.testing.expectEqual(Match.exact, typ.compare("", ""));
    try std.testing.expectEqual(Match.exact, typ.compare("one", "one\x00junk"));
}

test "enum validation is exact with case sensitivity on" {
    const choices = [_][]const u8{ "First", "Second", "Third" };
    const typ = Enum{ .choices = &choices, .case_sensitive = true };

    try std.testing.expect(typ.validate("First"));
    try std.testing.expect(typ.validate("Second    "));
    try std.testing.expect(!typ.validate("first"));
    try std.testing.expect(!typ.validate("Fir"));
    try std.testing.expect(!typ.validate("Fourth"));
    try std.testing.expectEqual(@as(?usize, 1), typ.indexOf("Second"));
    try std.testing.expectEqual(@as(?usize, null), typ.indexOf("second"));
}

test "enum validation folds case when the flag is off" {
    const choices = [_][]const u8{ "First", "Second", "Third" };
    const typ = Enum{ .choices = &choices, .case_sensitive = false };

    try std.testing.expect(typ.validate("first"));
    try std.testing.expect(typ.validate("SECOND"));
    try std.testing.expect(typ.validate("tHiRd "));
    try std.testing.expect(!typ.validate("Fir"));
    try std.testing.expectEqual(@as(?usize, 0), typ.indexOf("FIRST"));
}

test "enum with no choices validates nothing" {
    const typ = Enum{ .choices = &.{} };
    try std.testing.expect(!typ.validate(""));
    try std.testing.expect(!typ.validate("one"));
    try std.testing.expectEqual(@as(?usize, null), typ.indexOf(""));
}

const UserContext = struct {
    calls: usize = 0,
    expected: []const u8,
};

fn userCheck(ctx: *UserContext, buffer: []const u8) bool {
    ctx.calls += 1;
    return std.mem.eql(u8, buffer, ctx.expected);
}

fn userResolve(ctx: *UserContext) *UserContext {
    ctx.calls += 100;
    return ctx;
}

fn userNext(_: *UserContext, buffer: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, buffer, "a")) "b" else null;
}

test "user type dispatches to the supplied validator with typed context" {
    var ctx = UserContext{ .expected = "ok" };
    const typ = try user(UserContext, &ctx, .{ .validate = userCheck });

    try std.testing.expect(typ.validate("ok"));
    try std.testing.expect(!typ.validate("no"));
    try std.testing.expectEqual(@as(usize, 2), ctx.calls);
    // No char callback: C accepts everything but control characters.
    try std.testing.expect(typ.charCheck('a'));
    try std.testing.expect(!typ.charCheck(0x01));
    try std.testing.expectEqual(@as(?[]const u8, null), typ.next("a"));
}

test "user type applies resolve before the check" {
    var ctx = UserContext{ .expected = "ok" };
    const typ = try user(UserContext, &ctx, .{
        .validate = userCheck,
        .resolve = userResolve,
        .next = userNext,
    });

    try std.testing.expect(typ.validate("ok"));
    try std.testing.expectEqual(@as(usize, 101), ctx.calls);
    try std.testing.expectEqualStrings("b", typ.next("a").?);
    try std.testing.expectEqual(@as(?[]const u8, null), typ.next("z"));
}

test "user type requires at least one check callback" {
    var ctx = UserContext{ .expected = "ok" };
    try std.testing.expectError(error.BadArgument, user(UserContext, &ctx, .{}));
}

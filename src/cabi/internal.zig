//! C ABI shims for internal ncurses helpers that upstream test programs link
//! against.
//!
//! The upstream tests include test.priv.h, which includes nc_alloc.h when
//! HAVE_NC_ALLOC_H is set. nc_alloc.h declares `_nc_doalloc` and defines the
//! `typeRealloc` macro in terms of it, so a test that reallocates a buffer
//! references the symbol even though it never names it. The parity audit
//! (docs/PARITY.md) lists `_nc_doalloc` as the only undefined internal
//! function symbol in its link errors; `_nc_strdup` is declared only when
//! HAVE_STRDUP is 0 (the upstream configuration sets it to 1) and
//! `_nc_free_and_exit` is not referenced by any selected test, so neither is
//! implemented here.
//!
//! `_nc_doalloc` is the malloc/realloc wrapper from ncurses'
//! ncurses/tinfo/doalloc.c. It exists because older libc implementations did
//! not accept a null pointer in realloc, and it deliberately discards the old
//! block when realloc fails so the caller cannot leak it. The signature is
//! the one nc_alloc.h declares: `void *_nc_doalloc(void *, size_t)`.
//!
//! This ncurses revision has no `require` argument on `_nc_doalloc`: on
//! allocation failure it always returns NULL (the "require false" path),
//! after freeing the old block and setting errno to ENOMEM. There is no
//! abort-on-failure path inside the function to reproduce; callers that must
//! not continue on failure use ExitProgram or check the result themselves.
//!
//! The name implemented here is listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its export linked.

const std = @import("std");

const ENOMEM: c_int = @backingInt(std.c.E.NOMEM);

/// C `_nc_doalloc`: malloc when `oldp` is null, otherwise realloc.
///
/// A zero amount frees `oldp` and returns null. A failed realloc frees
/// `oldp`, sets errno to ENOMEM (free may have reset it) and returns null,
/// exactly as doalloc.c does.
export fn _nc_doalloc(oldp: ?*anyopaque, amount: usize) callconv(.c) ?*anyopaque {
    if (oldp) |block| {
        if (amount == 0) {
            std.c.free(block);
            return null;
        }
        const newp = std.c.realloc(block, amount);
        if (newp == null) {
            std.c.free(block);
            std.c._errno().* = ENOMEM;
        }
        return newp;
    }
    return std.c.malloc(amount);
}

const testing = std.testing;

test "a null pointer allocates and zero frees" {
    const block = _nc_doalloc(null, 32) orelse return error.OutOfMemory;
    const bytes: [*]u8 = @ptrCast(block);
    for (0..32) |index| bytes[index] = @intCast(index);
    // Reallocating to zero frees the block and reports null, as C does.
    try testing.expectEqual(@as(?*anyopaque, null), _nc_doalloc(block, 0));
}

test "an existing block reallocates and keeps its contents" {
    const block = _nc_doalloc(null, 16) orelse return error.OutOfMemory;
    const bytes: [*]u8 = @ptrCast(block);
    for (0..16) |index| bytes[index] = @intCast(index + 1);

    const grown = _nc_doalloc(block, 4096) orelse return error.OutOfMemory;
    const grown_bytes: [*]u8 = @ptrCast(grown);
    for (0..16) |index| try testing.expectEqual(@as(u8, @intCast(index + 1)), grown_bytes[index]);

    _ = _nc_doalloc(grown, 0);
}

test "a failed realloc frees the block, sets ENOMEM and reports null" {
    const block = _nc_doalloc(null, 16) orelse return error.OutOfMemory;
    std.c._errno().* = 0;
    // No allocator can satisfy the whole address space, so this realloc fails.
    try testing.expectEqual(@as(?*anyopaque, null), _nc_doalloc(block, std.math.maxInt(usize)));
    try testing.expectEqual(ENOMEM, std.c._errno().*);
}

test "a failed malloc reports null" {
    try testing.expectEqual(@as(?*anyopaque, null), _nc_doalloc(null, std.math.maxInt(usize)));
}

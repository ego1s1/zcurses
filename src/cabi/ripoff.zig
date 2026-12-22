//! C ABI shim for ripoffline.
//!
//! The merged registry lives on the lifecycle Prescreen
//! (src/core/lifecycle.zig): ripoffline queues a one-line callback and the
//! next setupScreen consumes it, creating the ripped window and shrinking
//! stdscr. The C callback takes (WINDOW *, int); the merged hook is a Zig
//! function over the internal Window, so the pointer is cast at this
//! boundary.
//!
//! The name implemented here is listed in tools/cabi_implemented.txt, and
//! this module is listed in tools/cabi_modules.txt so the generated shim
//! imports it and keeps its export linked.

const std = @import("std");
const cabi = @import("../cabi.zig");
const lifecycle = @import("../core/lifecycle.zig");
const window = @import("../core/window.zig");

const WINDOW = cabi.WINDOW;
const Window = window.Window;
const OK = cabi.OK;
const ERR = cabi.ERR;

const CCallback = *const fn (win: ?*WINDOW, miny: c_int) callconv(.c) c_int;
const Hook = *const fn (win: *Window, miny: c_int) callconv(.c) c_int;

export fn ripoffline(line: c_int, init: ?CCallback) callconv(.c) c_int {
    // The public C entry records only the edge; its magnitude is one line and
    // repeated calls stack. A zero line is accepted and does nothing.
    if (line == 0) return OK;
    const hook: ?Hook = if (init) |callback| @ptrCast(callback) else null;
    return if (lifecycle.ripoffline(if (line < 0) -1 else 1, hook)) OK else ERR;
}

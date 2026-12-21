//! Terminal settings save/restore helper shared by the progs utilities.
//!
//! Ports ncurses `progs/tty_settings.c`: probe stderr, stdout and stdin for a
//! usable terminal, fall back to `/dev/tty` when the caller needs one, keep the
//! original settings, and put them back on exit. The termios calls come from
//! the merged `tty/termios.zig` module.

const std = @import("std");
const termios = @import("../tty/termios.zig");

pub const Termios = termios.Termios;

pub const SaveError = error{
    /// `need_tty` was set and no descriptor, including `/dev/tty`, is a tty.
    NoTerminal,
};

/// The settings ncurses keeps in `tty_settings.c`'s file-scope statics.
pub const TtySettings = struct {
    /// Descriptor used for updates and restores (C's `my_fd`).
    fd: std.posix.fd_t = std.posix.STDOUT_FILENO,
    /// Settings captured at save time (C's `original_settings`).
    original: Termios = undefined,
    /// Whether `original` can be restored (C's `can_restore`).
    can_restore: bool = false,

    /// Port of `save_tty_settings`: try stderr (less likely to be redirected),
    /// then stdout, then stdin. When none is a terminal, open `/dev/tty` if
    /// `need_tty`, otherwise fall back to stdout. Returns the descriptor.
    pub fn save(self: *TtySettings, need_tty: bool) SaveError!std.posix.fd_t {
        for ([_]std.posix.fd_t{
            std.posix.STDERR_FILENO,
            std.posix.STDOUT_FILENO,
            std.posix.STDIN_FILENO,
        }) |fd| {
            if (self.capture(fd)) return self.fd;
        }
        if (!need_tty) {
            self.fd = std.posix.STDOUT_FILENO;
            return self.fd;
        }
        const fd = std.c.open("/dev/tty", .{ .ACCMODE = .RDWR });
        if (fd < 0 or !self.capture(fd)) return error.NoTerminal;
        return self.fd;
    }

    /// C's `get_tty_settings`: remember `fd` and its settings on success.
    fn capture(self: *TtySettings, fd: std.posix.fd_t) bool {
        self.fd = fd;
        const saved = termios.save(fd) catch return false;
        self.original = saved.original;
        self.can_restore = true;
        return true;
    }

    /// Port of `restore_tty_settings`.
    pub fn restore(self: *const TtySettings) void {
        if (!self.can_restore) return;
        termios.apply(self.fd, self.original) catch {};
    }

    /// Port of `update_tty_settings`: write only when the value changed. The
    /// C code ignores the tcsetattr result, so failures are dropped here too.
    pub fn update(self: *const TtySettings, old: *const Termios, new: *const Termios) void {
        if (std.mem.eql(u8, std.mem.asBytes(old), std.mem.asBytes(new))) return;
        termios.apply(self.fd, new.*) catch {};
    }
};

const testing = std.testing;

test "capture rejects a descriptor that is not a terminal" {
    var settings: TtySettings = .{};
    const fd = std.c.open("/dev/null", .{});
    try testing.expect(fd >= 0);
    defer _ = std.c.close(fd);

    try testing.expect(!settings.capture(fd));
    try testing.expect(!settings.can_restore);
}

test "restore and update are no-ops without a saved terminal" {
    // An invalid descriptor keeps the test away from the real terminal.
    const settings: TtySettings = .{ .fd = -1 };
    settings.restore();

    var old: Termios = std.mem.zeroes(Termios);
    old.oflag.OCRNL = true;
    var new: Termios = old;
    new.oflag.OCRNL = false;
    // Equal values never reach tcsetattr.
    settings.update(&old, &old);
    // Different values attempt the write and drop the failure.
    settings.update(&old, &new);
}

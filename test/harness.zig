//! PR-004 pty harness for zcurses.
//!
//! Spawns a command under a pty (forkpty from system libutil/libSystem),
//! sends scripted input bytes, captures raw output bytes, the exit status and
//! elapsed wall time, and compares captured snapshots against saved ones.
//! Also records baseline captures with output byte counts.
//!
//! CLI (build with `zig build-exe test/harness.zig`; macOS links libSystem
//! implicitly, other targets need -lc):
//!   harness run [--term T] [--rows N] [--cols N] [--scenario S] [--timeout MS]
//!               [--out FILE] [--meta FILE] -- CMD [ARGS...]
//!   harness baseline --scenario S --out FILE --meta FILE [--term T] -- CMD [ARGS...]
//!   harness bench --scenario S [--runs N] [--term T] -- CMD [ARGS...]
//!   harness compare SAVED_SNAPSHOT ACTUAL_SNAPSHOT
//!
//! `compare` exits 0 on an exact match and 1 on a mismatch (2 on I/O error).

const std = @import("std");
const Allocator = std.mem.Allocator;
const scenarios_mod = @import("scenarios.zig");

/// One scripted input step. `delay_ms` is waited once before the step; the
/// step bytes (optionally repeated `repeat` times back-to-back) are written to
/// the pty master.
pub const InputStep = struct {
    delay_ms: u32 = 0,
    bytes: []const u8,
    repeat: u32 = 1,
};

pub const Exit = union(enum) {
    exited: u8,
    signaled: u8,
    timed_out,

    pub fn ok(self: Exit) bool {
        return switch (self) {
            .exited => |code| code == 0,
            else => false,
        };
    }
};

pub const RunOptions = struct {
    argv: []const []const u8,
    term: []const u8 = "xterm-256color",
    rows: u16 = 24,
    cols: u16 = 80,
    script: []const InputStep = &.{},
    timeout_ms: u32 = 5000,
    /// Optional output marker that gates scripted input: no input is sent
    /// until these bytes have been observed in the child's output. Use this
    /// for curses programs so the first key arrives after raw mode is set.
    ready_marker: ?[]const u8 = null,
};

pub const RunResult = struct {
    /// Raw bytes read from the pty master, owned by the run allocator.
    output: []u8,
    exit: Exit,
    elapsed_ns: u64,

    pub fn deinit(self: *RunResult, alloc: Allocator) void {
        alloc.free(self.output);
        self.* = undefined;
    }
};

const Winsize = extern struct {
    row: u16,
    col: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;

const libc = struct {
    extern "c" fn forkpty(amaster: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const Winsize) c_int;
    extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn _exit(code: c_int) noreturn;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, n: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
    extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
    extern "c" fn poll(fds: ?[*]std.c.pollfd, nfds: c_uint, timeout: c_int) c_int;
    extern "c" fn kill(pid: c_int, sig: c_int) c_int;
    extern "c" fn clock_gettime(clk_id: std.c.clockid_t, tp: *std.c.timespec) c_int;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    extern "c" fn open(path: [*:0]const u8, flags: std.c.O, ...) c_int;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn system(cmd: [*:0]const u8) c_int;
    extern "c" fn getpid() c_int;
};

fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    if (libc.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn errnoOf(rc: isize) std.c.E {
    return std.posix.errno(rc);
}

/// Write all of `bytes` to a nonblocking pty master. Returns false if the peer
/// is gone or the deadline passed before the write finished.
fn writeAllDeadline(fd: c_int, bytes: []const u8, deadline_ns: u64) bool {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = libc.write(fd, bytes.ptr + off, bytes.len - off);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        if (n == 0) return false;
        const e = errnoOf(n);
        if (e == .INTR) continue;
        if (e == .AGAIN) {
            if (nowNs() >= deadline_ns) return false;
            var pfd = [1]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.OUT, .revents = 0 }};
            _ = libc.poll(&pfd, 1, 10);
            continue;
        }
        return false;
    }
    return true;
}

/// Spawn `opts.argv` under a pty, feed `opts.script`, and collect raw output.
pub fn runPty(alloc: Allocator, opts: RunOptions) !RunResult {
    if (opts.argv.len == 0) return error.EmptyArgv;

    // Build null-terminated argv/envp lists before forking.
    var argv_list: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv_list.deinit(alloc);
    for (opts.argv) |arg| {
        const z = try alloc.dupeSentinel(u8, arg, 0);
        try argv_list.append(alloc, z.ptr);
    }
    try argv_list.append(alloc, null);

    var env_list: std.ArrayList(?[*:0]const u8) = .empty;
    defer env_list.deinit(alloc);
    {
        var i: usize = 0;
        while (std.c.environ[i]) |entry| : (i += 1) {
            const s = std.mem.span(entry);
            if (std.mem.startsWith(u8, s, "TERM=")) continue;
            try env_list.append(alloc, entry);
        }
    }
    const term_env = try std.fmt.allocPrintSentinel(alloc, "TERM={s}", .{opts.term}, 0);
    defer alloc.free(term_env);
    try env_list.append(alloc, term_env.ptr);
    try env_list.append(alloc, null);

    // Do not let a write to a dead pty master kill the harness.
    var old_pipe: std.c.Sigaction = undefined;
    const ignore_pipe = std.c.Sigaction{
        .handler = .{ .handler = std.c.SIG.IGN },
        .mask = std.mem.zeroes(std.c.sigset_t),
        .flags = 0,
    };
    std.posix.sigaction(.PIPE, &ignore_pipe, &old_pipe);
    defer std.posix.sigaction(.PIPE, &old_pipe, null);

    const start_ns = nowNs();
    var master: c_int = 0;
    const ws = Winsize{ .row = opts.rows, .col = opts.cols };
    const pid = libc.forkpty(&master, null, null, &ws);
    if (pid < 0) return error.ForkPtyFailed;
    if (pid == 0) {
        _ = libc.execve(
            argv_list.items[0].?,
            @ptrCast(argv_list.items.ptr),
            @ptrCast(env_list.items.ptr),
        );
        libc._exit(127);
    }

    // Parent: release the pre-fork copies and make the master nonblocking.
    for (argv_list.items) |item| {
        if (item) |p| alloc.free(std.mem.span(p));
    }
    argv_list.clearRetainingCapacity();
    env_list.clearRetainingCapacity();
    var flags = libc.fcntl(master, F_GETFL, @as(c_int, 0));
    if (flags >= 0) {
        const nonblock_bits: u32 = @bitCast(@as(std.c.O, .{ .NONBLOCK = true }));
        flags |= @intCast(nonblock_bits);
        _ = libc.fcntl(master, F_SETFL, flags);
    }
    defer _ = libc.close(master);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var buf: [4096]u8 = undefined;

    const deadline_ns = start_ns + @as(u64, opts.timeout_ms) * 1_000_000;
    const idle_grace_ns: u64 = 250 * 1_000_000;

    var status: c_int = 0;
    var reaped = false;
    var child_exit: Exit = .timed_out;
    var master_open = true;
    var reaped_at_ns: u64 = 0;
    var timed_out = false;

    var step_i: usize = 0;
    var rep: u32 = 0;
    var have_send = opts.script.len > 0;
    var ready = opts.ready_marker == null;
    var next_send_ns: u64 = start_ns + (if (have_send and ready) @as(u64, opts.script[0].delay_ms) * 1_000_000 else 0);

    while (true) {
        // Scripted input whose time has come.
        while (have_send and ready and nowNs() >= next_send_ns) {
            const step = opts.script[step_i];
            if (!writeAllDeadline(master, step.bytes, deadline_ns)) {
                have_send = false;
                break;
            }
            rep += 1;
            if (rep >= step.repeat) {
                rep = 0;
                step_i += 1;
                if (step_i >= opts.script.len) {
                    have_send = false;
                } else {
                    next_send_ns = nowNs() + @as(u64, opts.script[step_i].delay_ms) * 1_000_000;
                }
            }
        }

        if (!reaped) {
            const w = libc.waitpid(pid, &status, std.c.W.NOHANG);
            if (w == pid) {
                reaped = true;
                reaped_at_ns = nowNs();
                const st: u32 = @bitCast(status);
                child_exit = if (std.c.W.IFEXITED(st))
                    .{ .exited = std.c.W.EXITSTATUS(st) }
                else if (std.c.W.IFSIGNALED(st))
                    .{ .signaled = @intCast(@backingInt(std.c.W.TERMSIG(st))) }
                else
                    .{ .exited = 255 };
            } else if (w < 0 and errnoOf(w) != .INTR) {
                reaped = true;
                reaped_at_ns = nowNs();
                child_exit = .{ .exited = 255 };
            }
        }

        if (master_open) {
            while (true) {
                const n = libc.read(master, &buf, buf.len);
                if (n > 0) {
                    try out.appendSlice(alloc, buf[0..@intCast(n)]);
                    if (!ready) {
                        if (std.mem.indexOf(u8, out.items, opts.ready_marker.?)) |_| {
                            ready = true;
                            next_send_ns = nowNs() + @as(u64, opts.script[0].delay_ms) * 1_000_000;
                        }
                    }
                } else if (n == 0) {
                    master_open = false;
                    break;
                } else {
                    const e = errnoOf(n);
                    if (e == .INTR) continue;
                    if (e == .AGAIN) break;
                    // EIO (or anything else) means the slave side is gone.
                    master_open = false;
                    break;
                }
            }
        }

        if (reaped and !master_open) break;
        if (reaped and master_open and nowNs() - reaped_at_ns > idle_grace_ns) break;
        if (nowNs() >= deadline_ns) {
            timed_out = true;
            break;
        }

        // Sleep briefly, waking early for the next scripted input byte.
        var wait_ms: i32 = 10;
        const now = nowNs();
        if (have_send and ready and next_send_ns > now) {
            const delta_ms = (next_send_ns - now + 999_999) / 1_000_000;
            wait_ms = @intCast(@min(delta_ms, 10));
        }
        if (master_open) {
            var pfd = [1]std.c.pollfd{.{ .fd = master, .events = std.c.POLL.IN, .revents = 0 }};
            _ = libc.poll(&pfd, 1, wait_ms);
        } else {
            _ = libc.poll(null, 0, wait_ms);
        }
    }

    if (timed_out) {
        _ = libc.kill(-pid, 9);
        _ = libc.kill(pid, 9);
        if (!reaped) {
            while (true) {
                const w = libc.waitpid(pid, &status, 0);
                if (w == pid) break;
                if (w < 0 and errnoOf(w) != .INTR) break;
            }
            reaped = true;
        }
        // Best-effort final drain after the kill.
        if (master_open) {
            while (true) {
                const n = libc.read(master, &buf, buf.len);
                if (n > 0) {
                    try out.appendSlice(alloc, buf[0..@intCast(n)]);
                } else if (n < 0 and errnoOf(n) == .INTR) {
                    continue;
                } else {
                    break;
                }
            }
        }
        child_exit = .timed_out;
    }

    const elapsed_ns = nowNs() - start_ns;
    return .{
        .output = try out.toOwnedSlice(alloc),
        .exit = child_exit,
        .elapsed_ns = elapsed_ns,
    };
}

// ---------------------------------------------------------------------------
// Snapshot comparison and baseline capture

pub const CompareResult = union(enum) {
    match,
    mismatch: struct {
        saved_len: usize,
        actual_len: usize,
        first_diff: usize,
        saved_byte: ?u8,
        actual_byte: ?u8,
    },
};

/// Compare two raw snapshots byte for byte. Follows the `cmp` convention:
/// the first differing offset and both lengths are reported on mismatch.
pub fn compareBytes(saved: []const u8, actual: []const u8) CompareResult {
    const common = @min(saved.len, actual.len);
    var i: usize = 0;
    while (i < common) : (i += 1) {
        if (saved[i] != actual[i]) {
            return .{ .mismatch = .{
                .saved_len = saved.len,
                .actual_len = actual.len,
                .first_diff = i,
                .saved_byte = saved[i],
                .actual_byte = actual[i],
            } };
        }
    }
    if (saved.len != actual.len) {
        return .{ .mismatch = .{
            .saved_len = saved.len,
            .actual_len = actual.len,
            .first_diff = common,
            .saved_byte = if (common < saved.len) saved[common] else null,
            .actual_byte = if (common < actual.len) actual[common] else null,
        } };
    }
    return .match;
}

pub fn readFileAlloc(alloc: Allocator, path: []const u8) ![]u8 {
    const path_z = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(path_z);
    const fd = libc.open(path_z.ptr, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.OpenFailed;
    defer _ = libc.close(fd);

    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(alloc);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = libc.read(fd, &buf, buf.len);
        if (n > 0) {
            try data.appendSlice(alloc, buf[0..@intCast(n)]);
        } else if (n == 0) {
            break;
        } else {
            if (errnoOf(n) == .INTR) continue;
            return error.ReadFailed;
        }
    }
    return data.toOwnedSlice(alloc);
}

pub fn writeFile(path: []const u8, bytes: []const u8) !void {
    var path_buf: [1024]u8 = undefined;
    const path_z = try bufPrintZ(&path_buf, "{s}", .{path});
    const fd = libc.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = libc.close(fd);
    var off: usize = 0;
    while (off < bytes.len) {
        const n = libc.write(fd, bytes.ptr + off, bytes.len - off);
        if (n > 0) {
            off += @intCast(n);
        } else if (n < 0 and errnoOf(n) == .INTR) {
            continue;
        } else {
            return error.WriteFailed;
        }
    }
}

pub fn compareSnapshotFile(alloc: Allocator, saved_path: []const u8, actual: []const u8) !CompareResult {
    const saved = try readFileAlloc(alloc, saved_path);
    defer alloc.free(saved);
    return compareBytes(saved, actual);
}

pub const BaselineMeta = struct {
    scenario: []const u8,
    bytes: usize,
    exit: Exit,
    elapsed_ns: u64,
};

fn exitText(exit: Exit, buf: []u8) []const u8 {
    return switch (exit) {
        .exited => |code| std.fmt.bufPrint(buf, "exited:{d}", .{code}) catch "exited:?",
        .signaled => |sig| std.fmt.bufPrint(buf, "signaled:{d}", .{sig}) catch "signaled:?",
        .timed_out => "timed_out",
    };
}

pub fn writeBaselineMeta(path: []const u8, meta: BaselineMeta) !void {
    var exit_buf: [32]u8 = undefined;
    var buf: [1024]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "scenario={s}\nbytes={d}\nexit={s}\nelapsed_ns={d}\n", .{
        meta.scenario,
        meta.bytes,
        exitText(meta.exit, &exit_buf),
        meta.elapsed_ns,
    });
    try writeFile(path, text);
}

/// Baseline capture path: run under the pty, save raw output to `snapshot_path`
/// and record the output byte count plus exit status and elapsed time in
/// `meta_path`.
pub fn captureBaseline(
    alloc: Allocator,
    opts: RunOptions,
    scenario_name: []const u8,
    snapshot_path: []const u8,
    meta_path: []const u8,
) !RunResult {
    var result = try runPty(alloc, opts);
    errdefer result.deinit(alloc);
    try writeFile(snapshot_path, result.output);
    try writeBaselineMeta(meta_path, .{
        .scenario = scenario_name,
        .bytes = result.output.len,
        .exit = result.exit,
        .elapsed_ns = result.elapsed_ns,
    });
    return result;
}

// ---------------------------------------------------------------------------
// CLI

fn printFd(fd: c_int, comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var off: usize = 0;
    while (off < text.len) {
        const n = libc.write(fd, text.ptr + off, text.len - off);
        if (n > 0) {
            off += @intCast(n);
        } else if (n < 0 and errnoOf(n) == .INTR) {
            continue;
        } else {
            return;
        }
    }
}

fn usage(fd: c_int) void {
    printFd(fd,
        \\usage:
        \\  harness run [--term T] [--rows N] [--cols N] [--scenario S] [--timeout MS] [--out FILE] [--meta FILE] -- CMD [ARGS...]
        \\  harness baseline --scenario S --out FILE --meta FILE [--term T] [--timeout MS] -- CMD [ARGS...]
        \\  harness bench --scenario S [--runs N] [--term T] [--timeout MS] -- CMD [ARGS...]
        \\  harness compare SAVED ACTUAL
        \\
    , .{});
}

fn parseU16(s: []const u8) ?u16 {
    return std.fmt.parseInt(u16, s, 10) catch null;
}

fn parseU32(s: []const u8) ?u32 {
    return std.fmt.parseInt(u32, s, 10) catch null;
}

fn parseId(s: []const u8) ?scenarios_mod.Id {
    const names = [_][]const u8{ "s1", "s2", "s3", "s4", "s5" };
    for (names, 0..) |name, i| {
        if (std.ascii.eqlIgnoreCase(s, name)) return @fromBackingInt(@intCast(i));
    }
    return null;
}

const Parsed = struct {
    term: []const u8 = "xterm-256color",
    rows: ?u16 = null,
    cols: ?u16 = null,
    timeout_ms: u32 = 5000,
    scenario: ?*const scenarios_mod.Scenario = null,
    out_path: ?[]const u8 = null,
    meta_path: ?[]const u8 = null,
    runs: u32 = 5,
    program: []const []const u8 = &.{},
};

fn parseArgs(argv: []const []const u8, err_fd: c_int) ?Parsed {
    var p = Parsed{};
    var i: usize = 2;
    while (i < argv.len) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            p.program = argv[i + 1 ..];
            return p;
        }
        if (i + 1 >= argv.len) {
            printFd(err_fd, "harness: missing value for {s}\n", .{arg});
            return null;
        }
        const val = argv[i + 1];
        if (std.mem.eql(u8, arg, "--term")) {
            p.term = val;
        } else if (std.mem.eql(u8, arg, "--rows")) {
            p.rows = parseU16(val) orelse {
                printFd(err_fd, "harness: bad --rows value: {s}\n", .{val});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--cols")) {
            p.cols = parseU16(val) orelse {
                printFd(err_fd, "harness: bad --cols value: {s}\n", .{val});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            p.timeout_ms = parseU32(val) orelse {
                printFd(err_fd, "harness: bad --timeout value: {s}\n", .{val});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--scenario")) {
            const id = parseId(val) orelse {
                printFd(err_fd, "harness: unknown scenario: {s}\n", .{val});
                return null;
            };
            p.scenario = scenarios_mod.byId(id);
        } else if (std.mem.eql(u8, arg, "--out")) {
            p.out_path = val;
        } else if (std.mem.eql(u8, arg, "--meta")) {
            p.meta_path = val;
        } else if (std.mem.eql(u8, arg, "--runs")) {
            p.runs = parseU32(val) orelse {
                printFd(err_fd, "harness: bad --runs value: {s}\n", .{val});
                return null;
            };
        } else {
            printFd(err_fd, "harness: unknown flag: {s}\n", .{arg});
            return null;
        }
        i += 2;
    }
    printFd(err_fd, "harness: missing -- before command\n", .{});
    return null;
}

fn exitCodeFor(exit: Exit) u8 {
    return switch (exit) {
        .exited => |code| code,
        else => 1,
    };
}

fn runCliTo(alloc: Allocator, argv: []const []const u8, out_fd: c_int, err_fd: c_int) u8 {
    if (argv.len < 2) {
        usage(err_fd);
        return 2;
    }
    const sub = argv[1];

    if (std.mem.eql(u8, sub, "compare")) {
        if (argv.len != 4) {
            printFd(err_fd, "harness: compare needs SAVED and ACTUAL paths\n", .{});
            return 2;
        }
        const actual = readFileAlloc(alloc, argv[3]) catch |e| {
            printFd(err_fd, "harness: compare: cannot read actual {s}: {s}\n", .{ argv[3], @errorName(e) });
            return 2;
        };
        defer alloc.free(actual);
        const result = compareSnapshotFile(alloc, argv[2], actual) catch |e| {
            printFd(err_fd, "harness: compare: cannot read saved {s}: {s}\n", .{ argv[2], @errorName(e) });
            return 2;
        };
        switch (result) {
            .match => {
                printFd(out_fd, "match bytes={d} saved={s} actual={s}\n", .{ actual.len, argv[2], argv[3] });
                return 0;
            },
            .mismatch => |m| {
                printFd(err_fd, "mismatch saved_len={d} actual_len={d} first_diff={d}\n", .{
                    m.saved_len, m.actual_len, m.first_diff,
                });
                return 1;
            },
        }
    }

    if (!std.mem.eql(u8, sub, "run") and !std.mem.eql(u8, sub, "baseline") and !std.mem.eql(u8, sub, "bench")) {
        printFd(err_fd, "harness: unknown subcommand: {s}\n", .{sub});
        usage(err_fd);
        return 2;
    }

    const p = parseArgs(argv, err_fd) orelse return 2;
    if (p.program.len == 0) {
        printFd(err_fd, "harness: no command given after --\n", .{});
        return 2;
    }

    const sc = p.scenario;
    const opts = RunOptions{
        .argv = p.program,
        .term = p.term,
        .rows = p.rows orelse (if (sc) |s| s.rows else 24),
        .cols = p.cols orelse (if (sc) |s| s.cols else 80),
        .script = if (sc) |s| s.script else &.{},
        .timeout_ms = p.timeout_ms,
        .ready_marker = if (sc) |s| s.ready_marker else null,
    };

    if (std.mem.eql(u8, sub, "run")) {
        var result = runPty(alloc, opts) catch |e| {
            printFd(err_fd, "harness: run failed: {s}\n", .{@errorName(e)});
            return 2;
        };
        defer result.deinit(alloc);
        if (p.out_path) |path| {
            writeFile(path, result.output) catch |e| {
                printFd(err_fd, "harness: cannot write snapshot {s}: {s}\n", .{ path, @errorName(e) });
                return 2;
            };
        }
        if (p.meta_path) |path| {
            writeBaselineMeta(path, .{
                .scenario = if (sc) |s| @tagName(s.id) else "custom",
                .bytes = result.output.len,
                .exit = result.exit,
                .elapsed_ns = result.elapsed_ns,
            }) catch |e| {
                printFd(err_fd, "harness: cannot write meta {s}: {s}\n", .{ path, @errorName(e) });
                return 2;
            };
        }
        var exit_buf: [32]u8 = undefined;
        printFd(out_fd, "run scenario={s} term={s} bytes={d} exit={s} elapsed_ms={d:.3}\n", .{
            if (sc) |s| @tagName(s.id) else "custom",
            opts.term,
            result.output.len,
            exitText(result.exit, &exit_buf),
            @as(f64, @floatFromInt(result.elapsed_ns)) / 1_000_000.0,
        });
        return exitCodeFor(result.exit);
    }

    if (std.mem.eql(u8, sub, "baseline")) {
        const sc_required = sc orelse {
            printFd(err_fd, "harness: baseline requires --scenario\n", .{});
            return 2;
        };
        const out_path = p.out_path orelse {
            printFd(err_fd, "harness: baseline requires --out\n", .{});
            return 2;
        };
        const meta_path = p.meta_path orelse {
            printFd(err_fd, "harness: baseline requires --meta\n", .{});
            return 2;
        };
        var result = captureBaseline(alloc, opts, @tagName(sc_required.id), out_path, meta_path) catch |e| {
            printFd(err_fd, "harness: baseline failed: {s}\n", .{@errorName(e)});
            return 2;
        };
        defer result.deinit(alloc);
        var exit_buf: [32]u8 = undefined;
        printFd(out_fd, "baseline scenario={s} term={s} bytes={d} exit={s} elapsed_ms={d:.3} snapshot={s} meta={s}\n", .{
            @tagName(sc_required.id),
            opts.term,
            result.output.len,
            exitText(result.exit, &exit_buf),
            @as(f64, @floatFromInt(result.elapsed_ns)) / 1_000_000.0,
            out_path,
            meta_path,
        });
        return exitCodeFor(result.exit);
    }

    // bench: run the scenario `runs` times and report median elapsed wall time.
    const sc_required = sc orelse {
        printFd(err_fd, "harness: bench requires --scenario\n", .{});
        return 2;
    };
    if (p.runs == 0 or p.runs > 64) {
        printFd(err_fd, "harness: --runs must be 1..64\n", .{});
        return 2;
    }
    var elapsed: [64]u64 = undefined;
    var all_ok = true;
    var last_bytes: usize = 0;
    var run_i: u32 = 0;
    while (run_i < p.runs) : (run_i += 1) {
        var result = runPty(alloc, opts) catch |e| {
            printFd(err_fd, "harness: bench run {d} failed: {s}\n", .{ run_i + 1, @errorName(e) });
            return 2;
        };
        defer result.deinit(alloc);
        elapsed[run_i] = result.elapsed_ns;
        last_bytes = result.output.len;
        if (!result.exit.ok()) all_ok = false;
        var exit_buf: [32]u8 = undefined;
        printFd(out_fd, "bench run={d} bytes={d} exit={s} elapsed_ms={d:.3}\n", .{
            run_i + 1,
            result.output.len,
            exitText(result.exit, &exit_buf),
            @as(f64, @floatFromInt(result.elapsed_ns)) / 1_000_000.0,
        });
    }
    // Insertion sort for the median.
    var a: u32 = 1;
    while (a < p.runs) : (a += 1) {
        const key = elapsed[a];
        var b: u32 = a;
        while (b > 0 and elapsed[b - 1] > key) : (b -= 1) elapsed[b] = elapsed[b - 1];
        elapsed[b] = key;
    }
    const median_ns = if (p.runs % 2 == 1) elapsed[p.runs / 2] else (elapsed[p.runs / 2 - 1] + elapsed[p.runs / 2]) / 2;
    printFd(out_fd, "bench scenario={s} term={s} runs={d} bytes={d} median_ms={d:.3} median_ns={d}\n", .{
        @tagName(sc_required.id),
        opts.term,
        p.runs,
        last_bytes,
        @as(f64, @floatFromInt(median_ns)) / 1_000_000.0,
        median_ns,
    });
    return if (all_ok) 0 else 1;
}

/// Run the harness CLI against `argv` (argv[0] is the program name), writing
/// human output to file descriptors `out_fd` and `err_fd`. Returns the process
/// exit code: 0 match/success, 1 mismatch/child failure, 2 usage or I/O error.
pub fn main(init: std.process.Init) u8 {
    const alloc = init.arena.allocator();
    const args_z = init.minimal.args.toSlice(alloc) catch return 2;
    var args: std.ArrayList([]const u8) = .empty;
    for (args_z) |a| args.append(alloc, a) catch return 2;
    return runCliTo(alloc, args.items, 1, 2);
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    const text = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args);
    buf[text.len] = 0;
    return buf[0..text.len :0];
}

fn tempPath(buf: []u8, suffix: []const u8) ![:0]u8 {
    return bufPrintZ(buf, "/tmp/zcurses-pr004-{d}-{s}", .{ libc.getpid(), suffix });
}

fn appendLog(alloc: Allocator, log_path: []const u8, argv: []const []const u8) !struct { code: u8, log: []u8 } {
    const log_z = try alloc.dupeSentinel(u8, log_path, 0);
    defer alloc.free(log_z);
    const fd = libc.open(log_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    const code = runCliTo(alloc, argv, fd, fd);
    _ = libc.close(fd);
    const log = try readFileAlloc(alloc, log_path);
    return .{ .code = code, .log = log };
}

test "good snapshot passes and corrupted snapshot fails" {
    const alloc = testing.allocator;
    const saved_bytes = "\x1b[Hhello\x1b[2;1Hworld";
    const good_bytes = "\x1b[Hhello\x1b[2;1Hworld";
    const corrupt_bytes = "\x1b[Hhello\x1b[2;1HworlX";

    // Byte-level comparison: exact match, same-length corruption, truncation.
    try testing.expect(compareBytes(saved_bytes, good_bytes) == .match);
    const bad = compareBytes(saved_bytes, corrupt_bytes);
    try testing.expect(bad == .mismatch);
    try testing.expectEqual(saved_bytes.len, bad.mismatch.saved_len);
    try testing.expectEqual(corrupt_bytes.len, bad.mismatch.actual_len);
    try testing.expectEqual(@as(usize, 18), bad.mismatch.first_diff);
    const short = compareBytes(saved_bytes, saved_bytes[0 .. saved_bytes.len - 1]);
    try testing.expect(short == .mismatch);
    try testing.expectEqual(saved_bytes.len - 1, short.mismatch.first_diff);

    // CLI exit codes: 0 on a good snapshot, 1 on a corrupted snapshot.
    var saved_buf: [128]u8 = undefined;
    var good_buf: [128]u8 = undefined;
    var corrupt_buf: [128]u8 = undefined;
    var missing_buf: [128]u8 = undefined;
    var log_buf: [128]u8 = undefined;
    const saved_path = try tempPath(&saved_buf, "saved.snap");
    const good_path = try tempPath(&good_buf, "good.snap");
    const corrupt_path = try tempPath(&corrupt_buf, "corrupt.snap");
    const missing_path = try tempPath(&missing_buf, "missing.snap");
    const log_path = try tempPath(&log_buf, "compare.log");
    defer _ = libc.unlink(saved_path);
    defer _ = libc.unlink(good_path);
    defer _ = libc.unlink(corrupt_path);
    defer _ = libc.unlink(log_path);

    try writeFile(saved_path, saved_bytes);
    try writeFile(good_path, good_bytes);
    try writeFile(corrupt_path, corrupt_bytes);

    const good = try appendLog(alloc, log_path, &.{ "harness", "compare", saved_path, good_path });
    defer alloc.free(good.log);
    try testing.expectEqual(@as(u8, 0), good.code);
    try testing.expect(std.mem.indexOf(u8, good.log, "match") != null);

    const corrupt = try appendLog(alloc, log_path, &.{ "harness", "compare", saved_path, corrupt_path });
    defer alloc.free(corrupt.log);
    try testing.expectEqual(@as(u8, 1), corrupt.code);
    try testing.expect(std.mem.indexOf(u8, corrupt.log, "mismatch") != null);
    try testing.expect(std.mem.indexOf(u8, corrupt.log, "first_diff=18") != null);

    const missing = try appendLog(alloc, log_path, &.{ "harness", "compare", missing_path, good_path });
    defer alloc.free(missing.log);
    try testing.expectEqual(@as(u8, 2), missing.code);
}

test "baseline capture records output byte counts" {
    const alloc = testing.allocator;
    var snap_buf: [128]u8 = undefined;
    var meta_buf: [128]u8 = undefined;
    var log_buf: [128]u8 = undefined;
    const snap_path = try tempPath(&snap_buf, "base.snap");
    const meta_path = try tempPath(&meta_buf, "base.meta");
    const log_path = try tempPath(&log_buf, "base.log");
    defer _ = libc.unlink(snap_path);
    defer _ = libc.unlink(meta_path);
    defer _ = libc.unlink(log_path);

    var result = try captureBaseline(alloc, .{
        .argv = &.{ "/bin/sh", "-c", "printf 'baseline-bytes-12345'" },
        .script = &.{},
        .timeout_ms = 3000,
    }, "custom", snap_path, meta_path);
    defer result.deinit(alloc);

    try testing.expect(result.exit.ok());
    try testing.expectEqual(@as(usize, 20), result.output.len);
    try testing.expect(result.elapsed_ns > 0);

    const snap = try readFileAlloc(alloc, snap_path);
    defer alloc.free(snap);
    try testing.expectEqualStrings("baseline-bytes-12345", snap);

    const meta = try readFileAlloc(alloc, meta_path);
    defer alloc.free(meta);
    try testing.expect(std.mem.indexOf(u8, meta, "scenario=custom\n") != null);
    try testing.expect(std.mem.indexOf(u8, meta, "bytes=20\n") != null);
    try testing.expect(std.mem.indexOf(u8, meta, "exit=exited:0\n") != null);
    try testing.expect(std.mem.indexOf(u8, meta, "elapsed_ns=") != null);

    // CLI baseline path reports the same byte count and snapshot.
    var cli_snap_buf: [128]u8 = undefined;
    var cli_meta_buf: [128]u8 = undefined;
    const cli_snap_path = try tempPath(&cli_snap_buf, "cli-base.snap");
    const cli_meta_path = try tempPath(&cli_meta_buf, "cli-base.meta");
    defer _ = libc.unlink(cli_snap_path);
    defer _ = libc.unlink(cli_meta_path);
    const cli = try appendLog(alloc, log_path, &.{
        "harness",   "baseline", "--scenario", "s2",      "--out", cli_snap_path,           "--meta", cli_meta_path,
        "--timeout", "3000",     "--",         "/bin/sh", "-c",    "printf 'cli-baseline'",
    });
    defer alloc.free(cli.log);
    try testing.expectEqual(@as(u8, 0), cli.code);
    try testing.expect(std.mem.indexOf(u8, cli.log, "bytes=12") != null);
    try testing.expect(std.mem.indexOf(u8, cli.log, "scenario=s2") != null);
    const cli_meta = try readFileAlloc(alloc, cli_meta_path);
    defer alloc.free(cli_meta);
    try testing.expect(std.mem.indexOf(u8, cli_meta, "bytes=12\n") != null);
}

test "pty runner captures output exit code and elapsed time" {
    const alloc = testing.allocator;
    var result = try runPty(alloc, .{
        .argv = &.{ "/bin/sh", "-c", "printf 'hello-pty'; exit 7" },
        .timeout_ms = 3000,
    });
    defer result.deinit(alloc);

    try testing.expectEqualStrings("hello-pty", result.output);
    try testing.expectEqual(Exit{ .exited = 7 }, result.exit);
    try testing.expect(result.elapsed_ns > 0);
    try testing.expect(result.elapsed_ns < 3_000_000_000);
}

test "pty runner reports exec failure as exit 127" {
    const alloc = testing.allocator;
    var result = try runPty(alloc, .{
        .argv = &.{"/nonexistent/zcurses-pr004-binary"},
        .timeout_ms = 3000,
    });
    defer result.deinit(alloc);

    try testing.expectEqual(Exit{ .exited = 127 }, result.exit);
}

test "pty runner sends scripted input bytes and sets TERM" {
    const alloc = testing.allocator;
    // cat echoes and returns the line; Ctrl-D on an empty line ends it.
    var result = try runPty(alloc, .{
        .argv = &.{ "/bin/sh", "-c", "printf 'TERM=%s\\n' \"$TERM\"; cat" },
        .term = "vt100",
        .script = &.{
            .{ .delay_ms = 100, .bytes = "ping\n" },
            .{ .delay_ms = 100, .bytes = "\x04" },
        },
        .timeout_ms = 3000,
    });
    defer result.deinit(alloc);

    try testing.expect(result.exit.ok());
    try testing.expect(std.mem.indexOf(u8, result.output, "TERM=vt100") != null);
    try testing.expect(std.mem.indexOf(u8, result.output, "ping") != null);
}

test "pty runner times out and kills a hung child" {
    const alloc = testing.allocator;
    var result = try runPty(alloc, .{
        .argv = &.{"/bin/cat"},
        .timeout_ms = 200,
    });
    defer result.deinit(alloc);

    try testing.expectEqual(Exit.timed_out, result.exit);
    try testing.expect(result.elapsed_ns >= 180_000_000);
    try testing.expect(result.elapsed_ns < 2_000_000_000);
}

test "repeated script steps are sent back to back" {
    const alloc = testing.allocator;
    var result = try runPty(alloc, .{
        .argv = &.{ "/bin/sh", "-c", "cat; printf 'END'" },
        .script = &.{
            .{ .delay_ms = 80, .bytes = "ab", .repeat = 3 },
            .{ .delay_ms = 80, .bytes = "\x04" },
            .{ .delay_ms = 80, .bytes = "\x04" },
        },
        .timeout_ms = 3000,
    });
    defer result.deinit(alloc);

    try testing.expect(result.exit.ok());
    var count: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, result.output, idx, "ab")) |pos| {
        count += 1;
        idx = pos + 2;
    }
    // Echo plus cat output: at least 3 copies, plus END marker.
    try testing.expect(count >= 3);
    try testing.expect(std.mem.indexOf(u8, result.output, "END") != null);
}

test "live ncurses binary under the pty harness with scenario S1" {
    const alloc = testing.allocator;

    var src_buf: [128]u8 = undefined;
    var bin_buf: [128]u8 = undefined;
    var cmd_buf: [1024]u8 = undefined;
    const src_path = try tempPath(&src_buf, "demo_s1.zig");
    const bin_path = try tempPath(&bin_buf, "demo_s1");
    defer _ = libc.unlink(src_path);
    defer _ = libc.unlink(bin_path);

    try writeFile(src_path, @embedFile("fixtures/demo_s1.zig"));

    // Prefer the Homebrew ncurses static archive (no rpath needed), then the
    // Homebrew dynamic library with a zig-native -rpath, then the system
    // ncurses (-lncurses via the SDK .tbd).
    var built = false;
    const suffixes = [_][]const u8{
        " /opt/homebrew/opt/ncurses/lib/libncursesw.a 2>/dev/null",
        " -L/opt/homebrew/opt/ncurses/lib -lncursesw -rpath /opt/homebrew/opt/ncurses/lib 2>/dev/null",
        " -lncurses 2>/dev/null",
    };
    for (suffixes) |suffix| {
        var off: usize = 0;
        const pieces = [_][]const u8{ "zig build-exe -femit-bin=", bin_path, " ", src_path, suffix };
        for (pieces) |piece| {
            @memcpy(cmd_buf[off .. off + piece.len], piece);
            off += piece.len;
        }
        cmd_buf[off] = 0;
        const cmd: [:0]u8 = cmd_buf[0..off :0];
        if (libc.system(cmd) == 0) {
            built = true;
            break;
        }
    }
    if (!built) return error.SkipZigTest;

    const sc = scenarios_mod.byId(.s1);
    var result = try runPty(alloc, .{
        .argv = &.{bin_path},
        .term = "xterm-256color",
        .rows = sc.rows,
        .cols = sc.cols,
        .script = sc.script,
        .timeout_ms = 5000,
        .ready_marker = sc.ready_marker,
    });
    defer result.deinit(alloc);

    try testing.expectEqual(sc.expect_exit, switch (result.exit) {
        .exited => |code| code,
        else => 255,
    });
    try testing.expect(result.elapsed_ns > 0);
    // Real ncurses emits terminfo escape sequences and the screen text.
    try testing.expect(result.output.len > 100);
    try testing.expect(std.mem.indexOf(u8, result.output, "zcurses PR-004 demo") != null);
    try testing.expect(std.mem.indexOf(u8, result.output, "\x1b[") != null);
    // The scripted edit must have reached the program: after abc, Left, X the
    // buffer is abXc, printed by the fixture after endwin.
    try testing.expect(std.mem.indexOf(u8, result.output, "DEMO-FINAL:abXc") != null);
}

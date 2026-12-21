//! `tset` and `reset`: terminal initialization utilities.
//!
//! Ports the main sequence of ncurses 6.4 `progs/tset.c` over
//! `reset_cmd.zig`, the merged `setupterm` and `termios` modules and
//! `tty_settings.zig`. `run` is the testable core: it parses the command
//! line, resolves the terminal type, computes the tty mode and emits the
//! init strings through an injected environment, writer and settings sink,
//! so tests need no real terminal. `main` wires the core to stderr, stdin
//! and the process tty.

const std = @import("std");
const tt = @import("../tinfo/termtype.zig");
const setup = @import("../tinfo/setup.zig");
const termios = @import("../tty/termios.zig");
const tty_settings = @import("tty_settings.zig");
const reset_cmd = @import("reset_cmd.zig");
const helpers = @import("helpers.zig");

pub const version = "ncurses 6.4.0";
pub const Termios = termios.Termios;
pub const WindowSize = reset_cmd.WindowSize;

/// A diagnostic the core reports instead of exiting like C's `err`.
pub const Message = union(enum) {
    usage,
    /// No terminal settings could be saved or opened.
    no_terminal,
    /// setupterm failed for this terminal type.
    terminal: struct { name: []const u8, err: setup.SetupError },
    unknown_baud: []const u8,
    illegal_mapping: []const u8,
    unsupported_S,

    pub fn write(
        self: Message,
        program: []const u8,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        switch (self) {
            .usage => try writer.print(
                \\Usage: {s} [options] [terminal]
                \\
                \\Options:
                \\  -c          set control characters
                \\  -e ch       erase character
                \\  -I          no initialization strings
                \\  -i ch       interrupt character
                \\  -k ch       kill character
                \\  -m mapping  map identifier to type
                \\  -Q          do not output control key settings
                \\  -q          display term only, do no changes
                \\  -r          display term on stderr
                \\  -s          output TERM set command
                \\  -V          print curses-version
                \\  -w          set window-size
                \\
                \\If neither -c/-w are given, both are assumed.
                \\
            , .{program}),
            .no_terminal => try writer.print("{s}: no terminal attributes available\n", .{program}),
            .terminal => |info| switch (info.err) {
                error.NotFound, error.InvalidName, error.NameTooLong, error.TermNotSet => try writer.print(
                    "{s}: unknown terminal type {s}\n",
                    .{ program, info.name },
                ),
                else => try writer.print(
                    "{s}: can't initialize terminal type {s} ({s})\n",
                    .{ program, info.name, @errorName(info.err) },
                ),
            },
            .unknown_baud => |rate| try writer.print("{s}: unknown baud rate {s}\n", .{ program, rate }),
            .illegal_mapping => |text| try writer.print(
                "{s}: illegal -m option format: {s}\n",
                .{ program, text },
            ),
            .unsupported_S => try writer.print(
                "{s}: The -S option is not supported under terminfo.\n",
                .{program},
            ),
        }
    }
};

/// What the core decided to do, mirroring tset's exit paths. Output that C
/// writes to stdout is flagged for the CLI instead of being written here.
pub const Result = struct {
    code: u8 = 0,
    /// The terminal type the run resolved, when it got that far.
    terminal: ?[]const u8 = null,
    /// -q: print the terminal type on stdout.
    print_term: bool = false,
    /// -s: print the shell command that sets TERM on stdout.
    print_shell_commands: bool = false,
    /// -V: print the curses version on stdout.
    print_version: bool = false,
    message: ?Message = null,
};

pub const SettingsError = tty_settings.SaveError;

/// The termios side effects tset performs, injected so the core runs without
/// a terminal.
pub const Settings = struct {
    context: ?*anyopaque = null,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Capture the current settings (C's save_tty_settings).
        save: *const fn (context: ?*anyopaque) SettingsError!Termios,
        /// Write settings to the terminal (SET_TTY).
        apply: *const fn (context: ?*anyopaque, mode: Termios) void,
        /// Put the saved settings back (restore_tty_settings).
        restore: *const fn (context: ?*anyopaque) void,
        /// Reconcile the kernel window size with the terminfo lines and
        /// columns (set_window_size); null skips the -w step.
        resize: ?*const fn (context: ?*anyopaque, size: WindowSize) WindowSize = null,
    };

    pub fn save(self: Settings) SettingsError!Termios {
        return self.vtable.save(self.context);
    }

    pub fn apply(self: Settings, mode: Termios) void {
        self.vtable.apply(self.context, mode);
    }

    pub fn restore(self: Settings) void {
        self.vtable.restore(self.context);
    }
};

/// Answers tset's "Terminal type?" prompt. It fills `answer` and returns a
/// slice of it (or of `default`), or null at end of input.
pub const Prompter = struct {
    context: ?*anyopaque = null,
    ask: *const fn (
        context: ?*anyopaque,
        default: ?[]const u8,
        answer: []u8,
    ) ?[]const u8,
};

/// Runs the terminal's `init_prog` command, which C hands to system().
pub const ProgramRunner = reset_cmd.ProgramRunner;

/// Waits after the init strings are sent so the terminal can settle, as C's
/// one-second napms does. Tests leave it null.
pub const Settler = struct {
    context: ?*anyopaque = null,
    wait: *const fn (context: ?*anyopaque) void,
};

pub const Options = struct {
    prompter: ?Prompter = null,
    program: ?ProgramRunner = null,
    settle: ?Settler = null,
};

pub const RunError = reset_cmd.InitError || error{OutOfMemory};

// --- baud rate tables ------------------------------------------------------

const Condition = struct {
    const gt: u8 = 0x01;
    const eq: u8 = 0x02;
    const lt: u8 = 0x04;
    const not: u8 = 0x08;
};

const Mapping = struct {
    /// Port type this mapping applies to, or null for any.
    port_type: ?[]const u8 = null,
    terminal_type: []const u8 = "",
    conditional: u8 = 0,
    /// Comparison baud rate in bits per second.
    speed: u32 = 0,
};

const Speed = struct { text: []const u8, baud: u32 };

/// tset.c's speeds[] table, with the baud rate kept numeric so comparisons
/// work on every platform's speed encoding.
const speeds = [_]Speed{
    .{ .text = "0", .baud = 0 },
    .{ .text = "50", .baud = 50 },
    .{ .text = "75", .baud = 75 },
    .{ .text = "110", .baud = 110 },
    .{ .text = "134", .baud = 134 },
    .{ .text = "134.5", .baud = 134 },
    .{ .text = "150", .baud = 150 },
    .{ .text = "200", .baud = 200 },
    .{ .text = "300", .baud = 300 },
    .{ .text = "600", .baud = 600 },
    .{ .text = "1200", .baud = 1200 },
    .{ .text = "1800", .baud = 1800 },
    .{ .text = "2400", .baud = 2400 },
    .{ .text = "4800", .baud = 4800 },
    .{ .text = "9600", .baud = 9600 },
    .{ .text = "19200", .baud = 19200 },
    .{ .text = "38400", .baud = 38400 },
    .{ .text = "57600", .baud = 57600 },
    .{ .text = "76800", .baud = 76800 },
    .{ .text = "115200", .baud = 115200 },
    .{ .text = "230400", .baud = 230400 },
};

/// C's `tbaudrate`: an optional leading 'B' is ignored and the rest is
/// matched case-insensitively against the table.
fn tbaudrate(rate: []const u8) ?u32 {
    const text = if (rate.len > 0 and rate[0] == 'B') rate[1..] else rate;
    for (speeds) |entry| {
        if (std.ascii.eqlIgnoreCase(text, entry.text)) return entry.baud;
    }
    return null;
}

/// Port of `add_mapping` for `-a`, `-d`, `-m` and `-p`:
/// `[port-type][test baudrate]:terminal-type`.
fn addMapping(
    allocator: std.mem.Allocator,
    mappings: *std.ArrayList(Mapping),
    port: ?[]const u8,
    text: []const u8,
) std.mem.Allocator.Error!?Message {
    var mapping: Mapping = .{};

    if (std.mem.indexOfAny(u8, text, "><@=!:")) |delimiter| {
        var at = delimiter;
        if (at > 0) mapping.port_type = text[0..at];

        var conditional: u8 = 0;
        while (at < text.len) : (at += 1) {
            switch (text[at]) {
                '<' => {
                    if (conditional & Condition.gt != 0) return .{ .illegal_mapping = text };
                    conditional |= Condition.lt;
                },
                '>' => {
                    if (conditional & Condition.lt != 0) return .{ .illegal_mapping = text };
                    conditional |= Condition.gt;
                },
                '@', '=' => conditional |= Condition.eq,
                '!' => conditional |= Condition.not,
                else => break,
            }
        }

        if (at < text.len and text[at] == ':') {
            if (conditional != 0) return .{ .illegal_mapping = text };
            at += 1;
        } else {
            const colon = std.mem.indexOfScalarPos(u8, text, at, ':') orelse
                return .{ .illegal_mapping = text };
            const rate = text[at..colon];
            mapping.speed = tbaudrate(rate) orelse return .{ .unknown_baud = rate };
            at = colon + 1;
        }
        mapping.terminal_type = text[at..];
        mapping.conditional = if (conditional & Condition.not != 0)
            ~conditional & (Condition.eq | Condition.gt | Condition.lt)
        else
            conditional;
    } else {
        // [?]term: no port type and no conditionals.
        mapping.terminal_type = text;
    }

    if (port) |value| {
        if (mapping.port_type != null) return .{ .illegal_mapping = text };
        mapping.port_type = value;
    }

    try mappings.append(allocator, mapping);
    return null;
}

/// Port of `mapped`: the first applicable mapping wins, otherwise the given
/// terminal type is kept.
fn mapped(mappings: []const Mapping, terminal: []const u8, ospeed: u32) []const u8 {
    for (mappings) |mapping| {
        if (mapping.port_type) |port| {
            if (!std.mem.eql(u8, port, terminal)) continue;
        }
        const match = switch (mapping.conditional) {
            0 => true,
            Condition.eq => ospeed == mapping.speed,
            Condition.eq | Condition.gt => ospeed >= mapping.speed,
            Condition.gt => ospeed > mapping.speed,
            Condition.eq | Condition.lt => ospeed <= mapping.speed,
            Condition.lt => ospeed < mapping.speed,
            else => false,
        };
        if (match) return mapping.terminal_type;
    }
    return terminal;
}

// --- command line ----------------------------------------------------------

fn argToChar(text: []const u8) u8 {
    if (text.len == 0) return 0;
    if (text[0] == '^' and text.len > 1) {
        return if (text[1] == '?') 0o177 else text[1] & 0x1f;
    }
    return text[0];
}

fn askTerminal(
    options: Options,
    default: ?[]const u8,
    answer: []u8,
) ?[]const u8 {
    const prompter = options.prompter orelse return null;
    return prompter.ask(prompter.context, default, answer);
}

/// Port of tset's main sequence without the process-level exits: returns the
/// exit code and the stdout actions instead.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    env: setup.Env,
    writer: *std.Io.Writer,
    settings: Settings,
    options: Options,
) RunError!Result {
    const program = if (args.len > 0) helpers.rootName(args[0]) else "tset";

    var opt_c = false;
    var opt_w = false;
    var noinit = false;
    var noset = false;
    var quiet = false;
    var sflag = false;
    var Sflag = false;
    var showterm = false;
    var terasechar: ?u8 = null;
    var intrchar: ?u8 = null;
    var tkillchar: ?u8 = null;
    var mappings: std.ArrayList(Mapping) = .empty;
    defer mappings.deinit(allocator);

    var index: usize = 1;
    options_loop: while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (arg.len == 0 or arg[0] != '-') break;
        if (std.mem.eql(u8, arg, "-")) {
            // obsolete() rewrites a lone "-" to "-q".
            noset = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            break;
        }
        var at: usize = 1;
        while (at < arg.len) : (at += 1) {
            const ch = arg[at];
            switch (ch) {
                'a', 'd', 'm', 'p' => {
                    const port: ?[]const u8 = switch (ch) {
                        'a' => "arpanet",
                        'd' => "dialup",
                        'p' => "plugboard",
                        else => null,
                    };
                    var value: []const u8 = undefined;
                    if (at + 1 < arg.len) {
                        value = arg[at + 1 ..];
                    } else {
                        index += 1;
                        if (index >= args.len) return .{ .code = 1, .message = .usage };
                        value = args[index];
                    }
                    if (try addMapping(allocator, &mappings, port, value)) |message| {
                        return .{ .code = 1, .message = message };
                    }
                    continue :options_loop;
                },
                'e', 'i', 'k' => {
                    var value: []const u8 = undefined;
                    if (at + 1 < arg.len) {
                        value = arg[at + 1 ..];
                    } else if (index + 1 < args.len and
                        (args[index + 1].len == 0 or args[index + 1][0] != '-'))
                    {
                        // obsolete() supplies the default argument when the
                        // next word is not an option.
                        value = switch (ch) {
                            'e' => "^H",
                            'i' => "^C",
                            else => "^U",
                        };
                    } else {
                        index += 1;
                        if (index >= args.len) return .{ .code = 1, .message = .usage };
                        value = args[index];
                    }
                    const character = argToChar(value);
                    switch (ch) {
                        'e' => terasechar = character,
                        'i' => intrchar = character,
                        else => tkillchar = character,
                    }
                    continue :options_loop;
                },
                'c' => opt_c = true,
                'I' => noinit = true,
                'q' => noset = true,
                'Q' => quiet = true,
                'r' => showterm = true,
                'S' => Sflag = true,
                's' => sflag = true,
                'w' => opt_w = true,
                'V' => return .{ .print_version = true },
                else => return .{ .code = 1, .message = .usage },
            }
        }
    }

    if (args.len -| index > 1) return .{ .code = 1, .message = .usage };
    const userarg: ?[]const u8 = if (index < args.len) args[index] else null;

    if (!opt_c and !opt_w) {
        opt_c = true;
        opt_w = true;
    }

    const original = settings.save() catch |err| switch (err) {
        error.NoTerminal => return .{ .code = 1, .message = .no_terminal },
    };
    errdefer settings.restore();

    var old_mode = original;
    var mode = original;
    const ospeed = reset_cmd.outputSpeed(original);
    const is_reset = helpers.sameProgram(program, "reset");
    if (is_reset) {
        mode = reset_cmd.resetMode(mode);
        if (!noset) settings.apply(mode);
    }

    // Resolve the terminal type: explicit argument, else TERM through the
    // obsolete port mappings, else "unknown".
    var term_name: []const u8 = undefined;
    if (userarg) |name| {
        term_name = name;
    } else {
        term_name = mapped(mappings.items, env.get("TERM") orelse "unknown", ospeed);
    }

    var entry: tt.Termtype = undefined;
    var last_failure: ?Message = null;
    var answer_buffer: [256]u8 = undefined;
    while (true) {
        if (term_name.len > 0 and term_name[0] == '?') {
            const default: ?[]const u8 = if (term_name.len > 1) term_name[1..] else null;
            const answer = askTerminal(options, default, &answer_buffer) orelse {
                settings.restore();
                return .{ .code = 1, .message = last_failure orelse .usage };
            };
            term_name = try allocator.dupe(u8, answer);
        }
        entry = setup.setupTerm(allocator, io, env, term_name) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            last_failure = .{ .terminal = .{ .name = term_name, .err = err } };
            const answer = askTerminal(options, term_name, &answer_buffer) orelse {
                settings.restore();
                return .{ .code = 1, .message = last_failure };
            };
            term_name = try allocator.dupe(u8, answer);
            continue;
        };
        break;
    }

    var result: Result = .{ .terminal = term_name };
    var lines: i32 = reset_cmd.capNumber(&entry, "lines") orelse 24;
    var columns: i32 = reset_cmd.capNumber(&entry, "columns") orelse 80;

    if (!noset) {
        if (opt_w) {
            if (settings.vtable.resize) |resize| {
                const size = resize(settings.context, .{ .rows = lines, .cols = columns });
                lines = size.rows;
                columns = size.cols;
            }
        }
        if (opt_c) {
            mode = reset_cmd.controlCharsTransform(
                &entry,
                mode,
                terasechar,
                intrchar,
                tkillchar,
            );
            mode = reset_cmd.conversionsTransform(&entry, mode);

            if (!noinit) {
                if (reset_cmd.preInitMode(old_mode)) |adjusted| {
                    old_mode = adjusted;
                    settings.apply(adjusted);
                }
                const sent = try reset_cmd.sendInitStrings(allocator, io, &entry, .{
                    .reset = is_reset,
                    .baud_rate = ospeed,
                    .pad_char = reset_cmd.padCharacter(&entry),
                    .columns = columns,
                    .program = options.program,
                }, writer);
                if (sent) {
                    try writer.writeByte('\r');
                    // C flushes stderr before napping so the terminal has
                    // received the init strings.
                    try writer.flush();
                    if (options.settle) |settle| settle.wait(settle.context);
                }
            }
            if (!std.mem.eql(u8, std.mem.asBytes(&old_mode), std.mem.asBytes(&mode))) {
                settings.apply(mode);
            }
        }
    }

    if (noset) {
        result.print_term = true;
    } else {
        if (showterm) try writer.print("Terminal type is {s}.\n", .{term_name});
        if (!quiet) try reset_cmd.printTtyChars(&entry, old_mode, mode, writer);
    }

    if (Sflag) {
        settings.restore();
        result.code = 1;
        result.message = .unsupported_S;
        return result;
    }
    if (sflag) result.print_shell_commands = true;
    return result;
}

/// Port of `print_shell_commands`: csh gets setenv, other shells an
/// assignment.
pub fn writeShellCommand(
    writer: *std.Io.Writer,
    shell: []const u8,
    terminal: []const u8,
) std.Io.Writer.Error!void {
    const leaf = helpers.rootName(shell);
    if (leaf.len >= 3 and std.mem.eql(u8, leaf[leaf.len - 3 ..], "csh")) {
        try writer.print("set noglob;\nsetenv TERM {s};\nunset noglob;\n", .{terminal});
    } else {
        try writer.print("TERM={s};\n", .{terminal});
    }
}

// --- real terminal wiring --------------------------------------------------

const real_vtable: Settings.VTable = .{
    .save = realSave,
    .apply = realApply,
    .restore = realRestore,
    .resize = realResize,
};

fn ttyOf(context: ?*anyopaque) *tty_settings.TtySettings {
    return @ptrCast(@alignCast(context.?));
}

fn realSave(context: ?*anyopaque) SettingsError!Termios {
    const tty = ttyOf(context);
    _ = try tty.save(true);
    return tty.original;
}

fn realApply(context: ?*anyopaque, mode: Termios) void {
    termios.apply(ttyOf(context).fd, mode) catch {};
}

fn realRestore(context: ?*anyopaque) void {
    ttyOf(context).restore();
}

fn realResize(context: ?*anyopaque, size: WindowSize) WindowSize {
    return reset_cmd.windowSize(ttyOf(context).fd, size);
}

const PromptState = struct {
    io: std.Io,
    reader: *std.Io.Reader,
};

fn realAsk(
    context: ?*anyopaque,
    default: ?[]const u8,
    answer: []u8,
) ?[]const u8 {
    const state: *PromptState = @ptrCast(@alignCast(context.?));
    var buffer: [256]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), state.io, &buffer);
    const writer = &stderr.interface;
    if (default) |value| {
        writer.print("Terminal type? [{s}] ", .{value}) catch {};
    } else {
        writer.writeAll("Terminal type? ") catch {};
    }
    writer.flush() catch {};

    const line = state.reader.takeDelimiterExclusive('\n') catch return default;
    const text = std.mem.trimEnd(u8, line, "\r");
    if (text.len == 0) return default;
    const length = @min(text.len, answer.len);
    @memcpy(answer[0..length], text[0..length]);
    return answer[0..length];
}

const ProgramState = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
};

/// C's `system(init_prog)`: run the command through the shell.
fn runProgram(context: ?*anyopaque, command: []const u8) void {
    const state: *ProgramState = @ptrCast(@alignCast(context.?));
    const result = std.process.run(state.allocator, state.io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
    }) catch return;
    state.allocator.free(result.stdout);
    state.allocator.free(result.stderr);
}

const SettleState = struct { io: std.Io };

fn realSettle(context: ?*anyopaque) void {
    const state: *SettleState = @ptrCast(@alignCast(context.?));
    std.Io.sleep(state.io, .fromMilliseconds(1000), .awake) catch {};
}

fn fail(io: std.Io, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &buffer);
    stderr.interface.print("tset: " ++ format ++ "\n", args) catch {};
    stderr.interface.flush() catch {};
    std.process.exit(1);
}

/// Thin CLI wrapper: `tset [-c] [-e ch] [-I] [-i ch] [-k ch] [-m mapping]
/// [-Q] [-q] [-r] [-s] [-V] [-w] [terminal]`, also invoked as `reset`.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var tty: tty_settings.TtySettings = .{};
    var stdin_buffer: [1024]u8 = undefined;
    var stdin_reader: std.Io.File.Reader = .init(.stdin(), io, &stdin_buffer);
    var prompt_state: PromptState = .{ .io = io, .reader = &stdin_reader.interface };
    var program_state: ProgramState = .{ .io = io, .allocator = arena };
    var settle_state: SettleState = .{ .io = io };

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    const writer = &stderr_writer.interface;

    const result = run(
        arena,
        io,
        args,
        .{ .map = init.environ_map },
        writer,
        .{ .context = &tty, .vtable = &real_vtable },
        .{
            .prompter = .{ .context = &prompt_state, .ask = realAsk },
            .program = .{ .context = &program_state, .exec = runProgram },
            .settle = .{ .context = &settle_state, .wait = realSettle },
        },
    ) catch |err| {
        writer.flush() catch {};
        fail(io, "{s}", .{@errorName(err)});
    };

    const program = if (args.len > 0) helpers.rootName(args[0]) else "tset";
    if (result.message) |message| {
        message.write(program, writer) catch {};
    }
    try writer.flush();

    var stdout_buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout.interface;
    if (result.print_version) try out.print("{s}\n", .{version});
    if (result.print_term) {
        if (result.terminal) |terminal| try out.print("{s}\n", .{terminal});
    }
    if (result.print_shell_commands) {
        if (result.terminal) |terminal| {
            const shell = init.environ_map.get("SHELL") orelse "";
            try writeShellCommand(out, shell, terminal);
        }
    }
    try out.flush();

    std.process.exit(result.code);
}

const testing = std.testing;

const xterm_env: setup.Env = .{ .pairs = &.{
    .{ .name = "TERM", .value = "xterm-256color" },
} };

/// In-memory settings sink: returns a fixed original mode and records writes.
const FakeTty = struct {
    original: Termios = std.mem.zeroes(Termios),
    applied: [8]Termios = @splat(std.mem.zeroes(Termios)),
    applied_count: usize = 0,
    restored: bool = false,

    fn save(context: ?*anyopaque) SettingsError!Termios {
        const self: *FakeTty = @ptrCast(@alignCast(context.?));
        return self.original;
    }

    fn apply(context: ?*anyopaque, mode: Termios) void {
        const self: *FakeTty = @ptrCast(@alignCast(context.?));
        if (self.applied_count < self.applied.len) {
            self.applied[self.applied_count] = mode;
            self.applied_count += 1;
        }
    }

    fn restore(context: ?*anyopaque) void {
        const self: *FakeTty = @ptrCast(@alignCast(context.?));
        self.restored = true;
    }

    fn settings(self: *FakeTty) Settings {
        return .{ .context = self, .vtable = &.{
            .save = save,
            .apply = apply,
            .restore = restore,
        } };
    }
};

/// Fixed answer for the terminal-type prompt.
const Answer = struct {
    text: []const u8,

    fn ask(context: ?*anyopaque, default: ?[]const u8, buffer: []u8) ?[]const u8 {
        _ = default;
        const self: *Answer = @ptrCast(@alignCast(context.?));
        if (self.text.len > buffer.len) return null;
        @memcpy(buffer[0..self.text.len], self.text);
        return buffer[0..self.text.len];
    }

    fn prompter(self: *Answer) Prompter {
        return .{ .context = self, .ask = ask };
    }
};

/// Owned copy of a run's observable effects, so the run's arena can be
/// released when the helper returns.
const Capture = struct {
    result: Result,
    output: [8192]u8 = undefined,
    output_len: usize = 0,
    terminal: [64]u8 = undefined,
    terminal_len: usize = 0,
    applied: [8]Termios = @splat(std.mem.zeroes(Termios)),
    applied_count: usize = 0,
    restored: bool = false,

    fn written(self: *const Capture) []const u8 {
        return self.output[0..self.output_len];
    }

    fn terminalName(self: *const Capture) []const u8 {
        return self.terminal[0..self.terminal_len];
    }
};

fn capture(result: Result, bytes: []const u8, fake: *const FakeTty) Capture {
    var captured: Capture = .{ .result = result };
    captured.output_len = @min(bytes.len, captured.output.len);
    @memcpy(captured.output[0..captured.output_len], bytes[0..captured.output_len]);
    if (result.terminal) |terminal| {
        captured.terminal_len = @min(terminal.len, captured.terminal.len);
        @memcpy(
            captured.terminal[0..captured.terminal_len],
            terminal[0..captured.terminal_len],
        );
    }
    captured.applied = fake.applied;
    captured.applied_count = fake.applied_count;
    captured.restored = fake.restored;
    return captured;
}

fn runCapture(
    args: []const []const u8,
    env: setup.Env,
    prompter: ?Prompter,
) !Capture {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fake: FakeTty = .{};
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    const result = try run(
        arena,
        testing.io,
        args,
        env,
        &out.writer,
        fake.settings(),
        .{ .prompter = prompter },
    );
    return capture(result, out.written(), &fake);
}

test "argv0 reset dispatches to the reset strings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entry = try setup.setupTerm(arena, testing.io, .empty, "xterm-256color");

    const is1 = reset_cmd.capString(&entry, "init_1string");
    const is2 = reset_cmd.capString(&entry, "init_2string").?;
    const is3 = reset_cmd.capString(&entry, "init_3string");
    const rs1 = reset_cmd.capString(&entry, "reset_1string").?;
    const rs2 = reset_cmd.capString(&entry, "reset_2string").?;
    const rs3 = reset_cmd.capString(&entry, "reset_3string") orelse (is3 orelse "");

    // tputs reproduces a capability byte for byte only without padding.
    for ([_][]const u8{ is2, rs1, rs2 }) |text| {
        if (std.mem.indexOf(u8, text, "$<") != null) return error.SkipZigTest;
    }

    const tset = try runCapture(&.{ "tset", "-Q" }, xterm_env, null);
    try testing.expectEqual(@as(u8, 0), tset.result.code);
    const expected_init = try std.mem.concat(testing.allocator, u8, &.{
        is1 orelse "", is2, is3 orelse "", "\r",
    });
    defer testing.allocator.free(expected_init);
    try testing.expectEqualStrings(expected_init, tset.written());

    const reset = try runCapture(&.{ "reset", "-Q" }, xterm_env, null);
    try testing.expectEqual(@as(u8, 0), reset.result.code);
    const expected_reset = try std.mem.concat(testing.allocator, u8, &.{
        rs1, rs2, rs3, "\r",
    });
    defer testing.allocator.free(expected_reset);
    try testing.expectEqualStrings(expected_reset, reset.written());
    try testing.expect(!std.mem.eql(u8, tset.written(), reset.written()));
}

test "terminal-only, shell-command and version modes set their flags" {
    const quiet = try runCapture(&.{ "tset", "-q" }, xterm_env, null);
    try testing.expectEqual(@as(u8, 0), quiet.result.code);
    try testing.expect(quiet.result.print_term);
    try testing.expectEqual(@as(usize, 0), quiet.written().len);
    try testing.expectEqual(@as(usize, 0), quiet.applied_count);

    const shell = try runCapture(&.{ "tset", "-s" }, xterm_env, null);
    try testing.expect(shell.result.print_shell_commands);
    try testing.expect(!shell.result.print_term);

    const shown = try runCapture(&.{ "tset", "-V" }, .empty, null);
    try testing.expect(shown.result.print_version);
    try testing.expectEqual(@as(u8, 0), shown.result.code);
}

test "an unknown terminal reports the typed setup error" {
    const env: setup.Env = .{ .pairs = &.{
        .{ .name = "TERM", .value = "zz-no-such-terminal" },
    } };
    const failure = try runCapture(&.{"tset"}, env, null);
    try testing.expectEqual(@as(u8, 1), failure.result.code);
    const message = failure.result.message.?.terminal;
    try testing.expectEqualStrings("zz-no-such-terminal", message.name);
    try testing.expectEqual(error.NotFound, message.err);
    try testing.expect(failure.restored);
}

test "a prompter retries an unknown terminal" {
    var answer: Answer = .{ .text = "xterm" };
    const env: setup.Env = .{ .pairs = &.{
        .{ .name = "TERM", .value = "zz-no-such-terminal" },
    } };
    const retried = try runCapture(&.{ "tset", "-q" }, env, answer.prompter());
    try testing.expectEqual(@as(u8, 0), retried.result.code);
    try testing.expectEqualStrings("xterm", retried.terminalName());
}

test "a leading question mark prompts for the terminal type" {
    var answer: Answer = .{ .text = "xterm" };
    const env: setup.Env = .{ .pairs = &.{
        .{ .name = "TERM", .value = "?vt100" },
    } };
    const prompted = try runCapture(&.{ "tset", "-q" }, env, answer.prompter());
    try testing.expectEqual(@as(u8, 0), prompted.result.code);
    try testing.expectEqualStrings("xterm", prompted.terminalName());
}

test "-m maps the terminal type by baud rate" {
    // The fixture tty is zeroed, so ospeed is baud 0.
    const mapped_result = try runCapture(&.{ "tset", "-q", "-m", "=0:vt100" }, xterm_env, null);
    try testing.expectEqual(@as(u8, 0), mapped_result.result.code);
    try testing.expectEqualStrings("vt100", mapped_result.terminalName());
}

test "-m rejects an unknown baud rate and an illegal format" {
    const baud = try runCapture(&.{ "tset", "-m", ">9999:xterm" }, xterm_env, null);
    try testing.expectEqual(@as(u8, 1), baud.result.code);
    try testing.expectEqualStrings("9999", baud.result.message.?.unknown_baud);

    const illegal = try runCapture(&.{ "tset", "-m", "<>xterm" }, xterm_env, null);
    try testing.expectEqual(@as(u8, 1), illegal.result.code);
    try testing.expectEqualStrings("<>xterm", illegal.result.message.?.illegal_mapping);
}

test "the settings sink receives the converted mode" {
    const tset = try runCapture(&.{"tset"}, xterm_env, null);
    try testing.expectEqual(@as(usize, 1), tset.applied_count);
    const applied = tset.applied[0];
    try testing.expect(applied.oflag.ONLCR);
    try testing.expect(applied.iflag.ICRNL);
    try testing.expect(applied.lflag.ECHO);
    try testing.expect(applied.lflag.ECHOE);
    try testing.expect(applied.lflag.ECHOK);
}

test "reset applies the reset mode before the conversions" {
    const reset = try runCapture(&.{"reset"}, xterm_env, null);
    try testing.expectEqual(@as(usize, 2), reset.applied_count);
    const reset_mode = reset.applied[0];
    try testing.expect(reset_mode.iflag.BRKINT);
    try testing.expect(reset_mode.iflag.ICRNL);
    try testing.expect(reset_mode.oflag.OPOST);
    try testing.expect(reset_mode.lflag.ISIG);
    try testing.expect(reset_mode.lflag.ICANON);
    try testing.expect(reset_mode.lflag.ECHO);
}

test "write failures propagate and restore the terminal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fake: FakeTty = .{};
    var tiny: [4]u8 = undefined;
    var failing = std.Io.Writer.fixed(&tiny);
    try testing.expectError(error.WriteFailed, run(
        arena,
        testing.io,
        &.{"tset"},
        xterm_env,
        &failing,
        fake.settings(),
        .{},
    ));
    try testing.expect(fake.restored);
}

test "obsolete -e forms match the C preprocessing" {
    // "-e xterm": the default argument is supplied and xterm stays the
    // terminal argument.
    const supplied = try runCapture(&.{ "tset", "-q", "-e", "xterm" }, .empty, null);
    try testing.expectEqual(@as(u8, 0), supplied.result.code);
    try testing.expectEqualStrings("xterm", supplied.terminalName());

    // "-e -q": the next word looks like an option, so getopt takes it as the
    // erase character instead.
    const consumed = try runCapture(&.{ "tset", "-e", "-q" }, xterm_env, null);
    try testing.expectEqual(@as(u8, 0), consumed.result.code);
    try testing.expect(!consumed.result.print_term);
    try testing.expectEqual(@as(std.c.cc_t, '-'), consumed.applied[0].cc[@backingInt(std.c.V.ERASE)]);
}

test "writeShellCommand formats sh and csh commands" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeShellCommand(&out.writer, "/bin/sh", "xterm");
    try testing.expectEqualStrings("TERM=xterm;\n", out.written());

    var csh_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer csh_out.deinit();
    try writeShellCommand(&csh_out.writer, "/bin/tcsh", "xterm");
    try testing.expectEqualStrings(
        "set noglob;\nsetenv TERM xterm;\nunset noglob;\n",
        csh_out.written(),
    );
}

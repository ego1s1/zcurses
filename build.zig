const std = @import("std");

pub const version: std.SemanticVersion = .{ .major = 6, .minor = 4, .patch = 0 };

/// menu.h and form.h include <eti.h>, which ncurses installs beside them.
/// This tree vendors both headers, so the shared error-code header is
/// installed too.
const eti_h_source =
    \\/* Error codes shared by the ncurses form and menu libraries (eti.h). */
    \\#ifndef NCURSES_ETI_H_incl
    \\#define NCURSES_ETI_H_incl 1
    \\
    \\#define E_OK (0)
    \\#define E_SYSTEM_ERROR (-1)
    \\#define E_BAD_ARGUMENT (-2)
    \\#define E_POSTED (-3)
    \\#define E_CONNECTED (-4)
    \\#define E_BAD_STATE (-5)
    \\#define E_NO_ROOM (-6)
    \\#define E_NOT_POSTED (-7)
    \\#define E_UNKNOWN_COMMAND (-8)
    \\#define E_NO_MATCH (-9)
    \\#define E_NOT_SELECTABLE (-10)
    \\#define E_NOT_CONNECTED (-11)
    \\#define E_REQUEST_DENIED (-12)
    \\#define E_INVALID_FIELD (-13)
    \\#define E_CURRENT (-14)
    \\
    \\#endif
;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const wide = b.option(bool, "wide", "Build wide-character support") orelse true;
    const ext_colors = b.option(bool, "ext-colors", "Build extended color support") orelse true;
    const trace = b.option(bool, "trace", "Build tracing support") orelse false;
    const sigwinch = b.option(bool, "sigwinch", "Build SIGWINCH resize support") orelse true;

    const build_options = b.addOptions();
    build_options.addOption(bool, "wide", wide);
    build_options.addOption(bool, "ext_colors", ext_colors);
    build_options.addOption(bool, "trace", trace);
    build_options.addOption(bool, "sigwinch", sigwinch);

    const caps_exe = b.addExecutable(.{
        .name = "caps_gen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gen/caps_gen.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const caps_run = b.addRunArtifact(caps_exe);
    caps_run.setName("caps_gen");
    const term_h = caps_run.addOutputFileArg2("term.h", .{ .prefix = "--term-h=" });
    const caps_zig = caps_run.addOutputFileArg2("caps.zig", .{});
    caps_run.addFileArg(b.path("src/gen/caps/Caps"));
    caps_run.addFileArg(b.path("src/gen/caps/Caps-ncurses"));

    const gen_step = b.step("gen", "Generate the capability table and term.h header from Caps");
    gen_step.dependOn(&caps_run.step);

    const install_term_h = b.addInstallHeaderFile(term_h, "term.h");
    b.getInstallStep().dependOn(&install_term_h.step);

    const mod = b.addModule("zcurses", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        // The programs and the C ABI shim reach libc through std.c (termios,
        // ioctl, getenv); Linux only resolves those when the module links it.
        .link_libc = true,
    });
    mod.addOptions("build_options", build_options);
    mod.addAnonymousImport("caps_table", .{
        .root_source_file = caps_zig,
        .target = target,
        .optimize = optimize,
    });

    // The C ABI shim is the root of the ncursesw-compatible library. Every
    // symbol it exports today is a stub; see src/cabi.zig.
    const cabi_mod = b.createModule(.{
        .root_source_file = b.path("src/cabi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const static_lib = b.addLibrary(.{
        .name = "ncursesw",
        .linkage = .static,
        .root_module = cabi_mod,
        .version = version,
    });
    b.installArtifact(static_lib);

    const dynamic_lib = b.addLibrary(.{
        .name = "ncursesw",
        .linkage = .dynamic,
        .root_module = cabi_mod,
        .version = version,
    });
    // The self-hosted x86_64 backend does not implement @cVaArg inside
    // functions using the auto calling convention (ziglang/zig#24692); the
    // C ABI shim reads varargs through such helpers. LLVM implements it.
    const x86_64_linux = target.result.cpu.arch == .x86_64 and target.result.os.tag == .linux;
    if (x86_64_linux) {
        static_lib.use_llvm = true;
        dynamic_lib.use_llvm = true;
    }
    if (target.result.os.tag == .macos) {
        // Match the conventional ncursesw install name so programs link
        // against libncursesw.6.dylib (the symlink installed next to the
        // versioned file) instead of the unversioned name.
        dynamic_lib.install_name = "@rpath/libncursesw.6.dylib";
    }
    b.installArtifact(dynamic_lib);

    // The panel C API lives in its own library, as in ncurses: libpanelw over
    // the merged panel implementation, linked against libncursesw for the
    // WINDOW layer it refreshes through. Panel symbols are never part of
    // libncursesw.
    const panel_mod = b.createModule(.{
        .root_source_file = b.path("src/cabi/panel.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zcurses", .module = mod },
        },
    });
    panel_mod.addOptions("build_options", build_options);
    panel_mod.addAnonymousImport("caps_table", .{
        .root_source_file = caps_zig,
        .target = target,
        .optimize = optimize,
    });

    const panel_static_lib = b.addLibrary(.{
        .name = "panelw",
        .linkage = .static,
        .root_module = panel_mod,
        .version = version,
    });
    b.installArtifact(panel_static_lib);

    const panel_dynamic_lib = b.addLibrary(.{
        .name = "panelw",
        .linkage = .dynamic,
        .root_module = panel_mod,
        .version = version,
    });
    // Resolve wnoutrefresh and the WINDOW layer at run time from the
    // ncursesw library this one extends, never by copying it in.
    panel_dynamic_lib.root_module.linkLibrary(dynamic_lib);
    if (target.result.os.tag == .macos) {
        panel_dynamic_lib.install_name = "@rpath/libpanelw.6.dylib";
    }
    b.installArtifact(panel_dynamic_lib);

    // The menu C API is its own library too, as in ncurses: libmenuw over the
    // merged menu implementation, linked against libncursesw for the WINDOW
    // layer it posts into. Menu symbols are never part of libncursesw.
    const menu_mod = b.createModule(.{
        .root_source_file = b.path("src/cabi/menu.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zcurses", .module = mod },
        },
    });
    menu_mod.addOptions("build_options", build_options);
    menu_mod.addAnonymousImport("caps_table", .{
        .root_source_file = caps_zig,
        .target = target,
        .optimize = optimize,
    });

    const menu_static_lib = b.addLibrary(.{
        .name = "menuw",
        .linkage = .static,
        .root_module = menu_mod,
        .version = version,
    });
    b.installArtifact(menu_static_lib);

    const menu_dynamic_lib = b.addLibrary(.{
        .name = "menuw",
        .linkage = .dynamic,
        .root_module = menu_mod,
        .version = version,
    });
    // Resolve the WINDOW layer at run time from the ncursesw library this one
    // extends, never by copying it in.
    menu_dynamic_lib.root_module.linkLibrary(dynamic_lib);
    if (target.result.os.tag == .macos) {
        menu_dynamic_lib.install_name = "@rpath/libmenuw.6.dylib";
    }
    b.installArtifact(menu_dynamic_lib);

    // The form C API is its own library too, as in ncurses: libformw over the
    // merged form implementation, linked against libncursesw for the WINDOW
    // layer it posts into. Form symbols are never part of libncursesw.
    const form_mod = b.createModule(.{
        .root_source_file = b.path("src/cabi/form.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zcurses", .module = mod },
        },
    });
    form_mod.addOptions("build_options", build_options);
    form_mod.addAnonymousImport("caps_table", .{
        .root_source_file = caps_zig,
        .target = target,
        .optimize = optimize,
    });

    const form_static_lib = b.addLibrary(.{
        .name = "formw",
        .linkage = .static,
        .root_module = form_mod,
        .version = version,
    });
    b.installArtifact(form_static_lib);

    const form_dynamic_lib = b.addLibrary(.{
        .name = "formw",
        .linkage = .dynamic,
        .root_module = form_mod,
        .version = version,
    });
    // Resolve the WINDOW layer at run time from the ncursesw library this one
    // extends, never by copying it in.
    form_dynamic_lib.root_module.linkLibrary(dynamic_lib);
    if (target.result.os.tag == .macos) {
        form_dynamic_lib.install_name = "@rpath/libformw.6.dylib";
    }
    b.installArtifact(form_dynamic_lib);

    // Public headers: term.h is generated above, the rest are vendored from
    // the C ncurses 6.4 build so applications compile against the same API.
    for ([_][]const u8{ "curses.h", "ncurses_dll.h", "unctrl.h", "panel.h", "menu.h", "form.h", "eti.h" }) |header| {
        const install_header = b.addInstallHeaderFile(b.path(b.fmt("include/{s}", .{header})), header);
        b.getInstallStep().dependOn(&install_header.step);
    }

    const eti_headers = b.addWriteFiles();
    const eti_h = eti_headers.add("eti.h", eti_h_source);
    const install_eti_h = b.addInstallHeaderFile(eti_h, "eti.h");
    b.getInstallStep().dependOn(&install_eti_h.step);

    // pkgconfig file and ncursesw6-config script. Both are relocatable, so
    // they are installed verbatim instead of being substituted per prefix.
    const install_pc = b.addInstallFileWithDir(
        b.path("misc/ncursesw6.pc.in"),
        .{ .custom = "lib/pkgconfig" },
        "ncursesw6.pc",
    );
    b.getInstallStep().dependOn(&install_pc.step);

    const install_config = b.addInstallFileWithDir(
        b.path("misc/ncursesw6-config.in"),
        .bin,
        "ncursesw6-config",
    );
    b.getInstallStep().dependOn(&install_config.step);

    const exe = b.addExecutable(.{
        .name = "zcurses",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zcurses", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    // Installable programs. The progs sources live under src/progs and import
    // their siblings by relative path, which a module rooted at src/progs
    // cannot reach upward. Each executable therefore gets a generated wrapper
    // inside the zcurses module (rooted at src/) that re-exports the program's
    // `main`. `reset` reuses tset's main: its argv0 dispatch selects reset.
    const programs = [_]struct { name: []const u8, main: []const u8 }{
        .{ .name = "tic", .main = "tic" },
        .{ .name = "toe", .main = "toe" },
        .{ .name = "clear", .main = "clear" },
        .{ .name = "tabs", .main = "tabs" },
        .{ .name = "tput", .main = "tput" },
        .{ .name = "tset", .main = "tset" },
        .{ .name = "infocmp", .main = "infocmp" },
        .{ .name = "captoinfo", .main = "captoinfo" },
        .{ .name = "reset", .main = "tset" },
    };
    const wrappers = b.addWriteFiles();
    for (programs) |program| {
        const wrapper = wrappers.add(
            b.fmt("prog_{s}.zig", .{program.name}),
            b.fmt("const progs = @import(\"zcurses\").progs;\n\npub const main = progs.{s}.main;\n", .{program.main}),
        );
        const program_exe = b.addExecutable(.{
            .name = program.name,
            .root_module = b.createModule(.{
                .root_source_file = wrapper,
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "zcurses", .module = mod },
                },
            }),
        });
        b.installArtifact(program_exe);
    }

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const cabi_tests = b.addTest(.{
        .root_module = cabi_mod,
    });
    if (x86_64_linux) cabi_tests.use_llvm = true;
    const run_cabi_tests = b.addRunArtifact(cabi_tests);

    const harness_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/harness.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_harness_tests = b.addRunArtifact(harness_tests);

    const caps_gen_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gen/caps_gen.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_caps_gen_tests = b.addRunArtifact(caps_gen_tests);

    // Symbol diff gate: every function exported by the shim must exist in the
    // measured system ncursesw baseline, and stubs are counted separately.
    const diff_step = b.step("symbol-diff", "Diff shim exports against the system ncursesw baseline");
    const diff_cmd = addSymbolDiff(b, dynamic_lib);
    diff_step.dependOn(&diff_cmd.step);

    const diff_quiet = addSymbolDiff(b, dynamic_lib);
    diff_quiet.addArg("--list");
    diff_quiet.addArg("none");

    // Panel library gate: its own baseline, and no stub table because panel
    // symbols are implemented in libpanelw, not in the ncursesw shim.
    const panel_diff = addSymbolDiff(b, panel_dynamic_lib);
    panel_diff.addArg("--baseline");
    panel_diff.addFileArg(b.path("tools/baseline/libpanelw6-homebrew-macos-arm64.txt"));
    panel_diff.addArg("--no-stubs");
    diff_step.dependOn(&panel_diff.step);

    const panel_diff_quiet = addSymbolDiff(b, panel_dynamic_lib);
    panel_diff_quiet.addArg("--baseline");
    panel_diff_quiet.addFileArg(b.path("tools/baseline/libpanelw6-homebrew-macos-arm64.txt"));
    panel_diff_quiet.addArg("--no-stubs");
    panel_diff_quiet.addArg("--list");
    panel_diff_quiet.addArg("none");

    // Menu library gate: its own baseline, and no stub table because menu
    // symbols are implemented in libmenuw, not in the ncursesw shim.
    const menu_diff = addSymbolDiff(b, menu_dynamic_lib);
    menu_diff.addArg("--baseline");
    menu_diff.addFileArg(b.path("tools/baseline/libmenuw6-homebrew-macos-arm64.txt"));
    menu_diff.addArg("--no-stubs");
    diff_step.dependOn(&menu_diff.step);

    const menu_diff_quiet = addSymbolDiff(b, menu_dynamic_lib);
    menu_diff_quiet.addArg("--baseline");
    menu_diff_quiet.addFileArg(b.path("tools/baseline/libmenuw6-homebrew-macos-arm64.txt"));
    menu_diff_quiet.addArg("--no-stubs");
    menu_diff_quiet.addArg("--list");
    menu_diff_quiet.addArg("none");

    // Form library gate: its own baseline, and no stub table because form
    // symbols are implemented in libformw, not in the ncursesw shim.
    const form_diff = addSymbolDiff(b, form_dynamic_lib);
    form_diff.addArg("--baseline");
    form_diff.addFileArg(b.path("tools/baseline/libformw6-homebrew-macos-arm64.txt"));
    form_diff.addArg("--no-stubs");
    diff_step.dependOn(&form_diff.step);

    const form_diff_quiet = addSymbolDiff(b, form_dynamic_lib);
    form_diff_quiet.addArg("--baseline");
    form_diff_quiet.addFileArg(b.path("tools/baseline/libformw6-homebrew-macos-arm64.txt"));
    form_diff_quiet.addArg("--no-stubs");
    form_diff_quiet.addArg("--list");
    form_diff_quiet.addArg("none");

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_cabi_tests.step);
    test_step.dependOn(&run_harness_tests.step);
    test_step.dependOn(&run_caps_gen_tests.step);
    test_step.dependOn(&diff_quiet.step);
    test_step.dependOn(&panel_diff_quiet.step);
    test_step.dependOn(&menu_diff_quiet.step);
    test_step.dependOn(&form_diff_quiet.step);
}

fn addSymbolDiff(b: *std.Build, lib: *std.Build.Step.Compile) *std.Build.Step.Run {
    const cmd = b.addSystemCommand(&.{"python3"});
    cmd.addFileArg(b.path("tools/symbol_diff.py"));
    cmd.addArg("--lib");
    cmd.addFileArg(lib.getEmittedBin());
    return cmd;
}

const std = @import("std");

pub const version: std.SemanticVersion = .{ .major = 6, .minor = 4, .patch = 0 };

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
    });
    mod.addOptions("build_options", build_options);
    mod.addAnonymousImport("caps_table", .{
        .root_source_file = caps_zig,
        .target = target,
        .optimize = optimize,
    });

    const static_lib = b.addLibrary(.{
        .name = "zcurses",
        .linkage = .static,
        .root_module = mod,
        .version = version,
    });
    b.installArtifact(static_lib);

    const dynamic_lib = b.addLibrary(.{
        .name = "zcurses",
        .linkage = .dynamic,
        .root_module = mod,
        .version = version,
    });
    b.installArtifact(dynamic_lib);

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

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_harness_tests.step);
    test_step.dependOn(&run_caps_gen_tests.step);
}

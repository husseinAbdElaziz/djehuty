const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version = b.option([]const u8, "version", "Version shown by `djehuty version`") orelse "0.1.0";
    // The Apple model only exists on a Mac.
    const with_helper = b.option(bool, "apple-helper", "Build the Swift helper for the Apple on-device model") orelse
        (target.result.os.tag == .macos);

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = if (optimize == .debug) null else true,
        // macOS always links libc, Linux has to be told.
        .link_libc = true,
    });
    mod.addOptions("build_options", options);
    addPlugins(b, mod, target);
    const exe = b.addExecutable(.{ .name = "djehuty", .root_module = mod });
    b.installArtifact(exe);

    if (with_helper) {
        // The Apple model has a Swift-only API, so a tiny Swift program talks to it.
        const arch = switch (target.result.cpu.arch) {
            .aarch64 => "arm64",
            .x86_64 => "x86_64",
            else => @panic("djehuty only builds for macOS on arm64 or x86_64"),
        };
        const swift = b.addSystemCommand(&.{ "swiftc", "-O", "-target" });
        swift.addArg(b.fmt("{s}-apple-macos26.0", .{arch}));
        swift.addArg("-o");
        const helper = swift.addOutputFileArg("djehuty-apple");
        swift.addFileArg(b.path("helper/apple/main.swift"));
        const install_helper = b.addInstallBinFile(helper, "djehuty-apple");
        b.getInstallStep().dependOn(&install_helper.step);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run djehuty").dependOn(&run_cmd.step);

    // Every name.test.zig must be listed in src/tests.zig, or it never runs.
    const test_mod = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    test_mod.addOptions("build_options", options);
    addPlugins(b, test_mod, target);
    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);

    // End-to-end: a real daemon and a real zsh.
    const e2e = b.addSystemCommand(&.{ "zsh", "test/e2e.zsh" });
    e2e.addArtifactArg(exe);
    e2e.has_side_effects = true;
    b.step("e2e", "Run end-to-end tests").dependOn(&e2e.step);

    const bench = b.addSystemCommand(&.{ "zsh", "test/bench.zsh" });
    bench.addArtifactArg(exe);
    bench.has_side_effects = true;
    b.step("bench", "Measure suggestion and startup speed").dependOn(&bench.step);

    // Checks the grey text against a real history: zig build replay -- ~/.zsh_history
    const replay_mod = b.createModule(.{ .root_source_file = b.path("src/replay.zig"), .target = target, .optimize = .fast });
    const replay = b.addRunArtifact(b.addExecutable(.{ .name = "djehuty-replay", .root_module = replay_mod }));
    replay.addPassthruArgs();
    b.step("replay", "Measure how many key presses the grey text saves on a real history").dependOn(&replay.step);
}

/// The shell plugins that go inside the program.
fn addPlugins(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .windows) {
        mod.addAnonymousImport("djehuty.ps1", .{ .root_source_file = b.path("shell/djehuty.ps1") });
        return;
    }
    mod.addAnonymousImport("djehuty.zsh", .{ .root_source_file = b.path("shell/djehuty.zsh") });
    mod.addAnonymousImport("djehuty.bash", .{ .root_source_file = b.path("shell/djehuty.bash") });
    mod.addAnonymousImport("live.so", .{ .root_source_file = liveModule(b, target) });
}

/// The library bash loads for live suggestions.
fn liveModule(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    var query = target.query;
    const linux = target.result.os.tag == .linux;
    if (linux) {
        // Don't link libc. bash already has one, and it can be glibc or musl.
        query.os_tag = .linux;
        query.cpu_arch = target.result.cpu.arch;
        query.abi = .none;
        query.glibc_version = null;
    }
    const lib = b.addLibrary(.{
        .name = "djehuty-live",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/live.zig"),
            .target = b.resolveTargetQuery(query),
            // With safety checks a bug turns off the suggestions instead of crashing the shell.
            .optimize = .safe,
            .strip = true,
            .pic = true,
            .link_libc = !linux,
        }),
    });
    // The missing symbols come from bash.
    lib.linker_allow_shlib_undefined = true;
    return lib.getEmittedBin();
}

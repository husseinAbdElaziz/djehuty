const std = @import("std");

pub fn build(b: *std.Build) void {
    var target = b.standardTargetOptions(.{});
    // Built from a Mac or Linux, Zig aims at the first Windows 10, which has no unix sockets.
    // They came in version 1803.
    if (target.result.os.tag == .windows and target.result.os.version_range.windows.isAtLeast(.win10_rs4) != true) {
        var query = target.query;
        query.os_version_min = .{ .windows = .win10_rs4 };
        target = b.resolveTargetQuery(query);
    }
    const optimize = b.standardOptimizeOption(.{});

    const version = b.option([]const u8, "version", "Version shown by `djehuty version`") orelse "0.1.0";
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
    if (target.result.os.tag == .windows) addDetails(b, mod, version);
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

    // The tests are in the code files. A new file must be listed in src/tests.zig, or its tests never run.
    const test_mod = b.createModule(.{ .root_source_file = b.path("src/tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    test_mod.addOptions("build_options", options);
    addPlugins(b, test_mod, target);
    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);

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

/// What Windows shows in the "Details" tab of the program and in the Task Manager.
/// An antivirus trusts a program without them less.
fn addDetails(b: *std.Build, mod: *std.Build.Module, version: []const u8) void {
    // CI builds have the version "ci", and Windows wants numbers.
    const v = std.SemanticVersion.parse(version) catch std.SemanticVersion{ .major = 0, .minor = 0, .patch = 0 };
    const text = b.fmt(
        \\1 VERSIONINFO
        \\FILEVERSION {d},{d},{d},0
        \\PRODUCTVERSION {d},{d},{d},0
        \\FILEOS 0x40004
        \\FILETYPE 1
        \\{{
        \\  BLOCK "StringFileInfo" {{
        \\    BLOCK "040904b0" {{
        \\      VALUE "CompanyName", "The Djehuty authors"
        \\      VALUE "FileDescription", "Djehuty shell assistant"
        \\      VALUE "FileVersion", "{s}"
        \\      VALUE "InternalName", "djehuty"
        \\      VALUE "LegalCopyright", "Copyright (c) 2026 The Djehuty authors. MIT License."
        \\      VALUE "OriginalFilename", "djehuty.exe"
        \\      VALUE "ProductName", "Djehuty"
        \\      VALUE "ProductVersion", "{s}"
        \\    }}
        \\  }}
        \\  BLOCK "VarFileInfo" {{ VALUE "Translation", 0x409, 1200 }}
        \\}}
        \\
    , .{ v.major, v.minor, v.patch, v.major, v.minor, v.patch, version, version });
    mod.addWin32ResourceFile(.{ .file = b.addWriteFiles().add("djehuty.rc", text) });
}

fn addPlugins(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (target.result.os.tag == .windows) {
        mod.addAnonymousImport("djehuty.ps1", .{ .root_source_file = b.path("shell/djehuty.ps1") });
        // PowerShell compiles the C# part of its plugin. No sh on Windows, the one of Git Bash sometimes hangs.
        const on_windows = b.graph.host.result.os.tag == .windows;
        const compile = b.addSystemCommand(if (on_windows)
            &.{ "powershell", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File" }
        else
            &.{"sh"});
        compile.setCwd(b.path("."));
        compile.addFileArg(b.path(if (on_windows) "scripts/predictor.ps1" else "scripts/predictor.sh"));
        mod.addAnonymousImport("predictor.dll", .{ .root_source_file = compile.addOutputFileArg("predictor.dll") });
        for ([_][]const u8{ "predictor.cs", "menu.cs" }) |name| compile.addFileArg(b.path(b.fmt("helper/powershell/{s}", .{name})));
        return;
    }
    for ([_][]const u8{ "start", "menu", "ask", "keys" }) |part| {
        mod.addAnonymousImport(b.fmt("zsh/{s}.zsh", .{part}), .{ .root_source_file = b.path(b.fmt("shell/zsh/{s}.zsh", .{part})) });
    }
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

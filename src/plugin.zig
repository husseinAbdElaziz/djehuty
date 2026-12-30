//! The shell plugins. They are inside the binary, and we copy them to disk for the shells.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const paths_mod = @import("paths.zig");
const Paths = paths_mod.Paths;
const Shell = @import("shell.zig").Shell;
const platform = @import("platform.zig");

/// The zsh plugin is in four files, and the shell gets them as one.
const zsh = @embedFile("zsh/start.zsh") ++ @embedFile("zsh/menu.zsh") ++ @embedFile("zsh/ask.zsh") ++ @embedFile("zsh/keys.zsh");

pub fn script(shell: Shell) []const u8 {
    if (platform.is_windows) return powershell;
    return switch (shell) {
        .zsh => zsh,
        .bash => @embedFile("djehuty.bash"),
    };
}

/// The library for live suggestions in bash.
const live = if (platform.is_windows) "" else @embedFile("live.so");

/// The C# part of the PowerShell plugin.
const predictor = if (platform.is_windows) @embedFile("predictor.dll") else "";

/// A new DLL gets a new name, because Windows can't replace one that PowerShell loaded.
const predictor_name = name: {
    @setEvalBranchQuota(1_000_000);
    break :name std.fmt.comptimePrint("predictor-{x:0>16}.dll", .{std.hash.Wyhash.hash(0, predictor)});
};

const powershell = text: {
    @setEvalBranchQuota(1_000_000);
    const raw = @embedFile("djehuty.ps1");
    const mark = "@PREDICTOR@";
    const at = std.mem.indexOf(u8, raw, mark).?;
    break :text raw[0..at] ++ predictor_name ++ raw[at + mark.len ..];
};

/// Updates the copies on disk, so the next shell gets the new plugin after an upgrade.
pub fn write(io: Io, paths: *const Paths, gpa: Allocator) !void {
    // Shells source these files, so the folder must be ours.
    try paths.makeStateDir(io);
    // Goes first, because the bash plugin loads it.
    if (!platform.is_windows) try writeOne(io, paths.live_file, live, gpa);
    if (platform.is_windows) {
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ paths.state_dir, predictor_name });
        defer gpa.free(path);
        try writeOne(io, path, predictor, gpa);
    }
    for (std.enums.values(Shell)) |shell| try writeOne(io, paths.pluginFile(shell), script(shell), gpa);
    if (platform.is_windows) deleteOldPredictors(io, paths.state_dir) catch {};
}

/// One that's still in use can't be deleted. It goes away later.
fn deleteOldPredictors(io: Io, state_dir: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, state_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "predictor-") or std.mem.eql(u8, entry.name, predictor_name)) continue;
        dir.deleteFile(io, entry.name) catch {};
    }
}

/// Writes only when the text changed.
pub fn writeOne(io: Io, path: []const u8, text: []const u8, gpa: Allocator) !void {
    const cwd = Io.Dir.cwd();
    if (cwd.readFileAlloc(io, path, gpa, .limited(1 << 20))) |current| {
        defer gpa.free(current);
        if (std.mem.eql(u8, current, text)) return;
    } else |_| {}
    var file = try cwd.createFileAtomic(io, path, .{
        .replace = true,
        .permissions = paths_mod.private_file,
    });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, text, 0);
    // Sync before the rename, so a power cut can't leave half a file.
    try file.file.sync(io);
    try file.replace(io);
}

test "the plugin and its DLL are written together" {
    if (!platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(arena);
    try env.put("USERPROFILE", platform.plainSlashes(try tmp.dir.realPathFileAlloc(io, ".", arena)));
    const paths = try Paths.init(arena, &env);
    const cwd = Io.Dir.cwd();

    try paths.makeStateDir(io);
    // An older version left this one.
    const old = try std.fmt.allocPrint(arena, "{s}/predictor-7.4-0A1B.dll", .{paths.state_dir});
    try cwd.writeFile(io, .{ .sub_path = old, .data = "old" });
    try write(io, &paths, testing.allocator);
    try testing.expectError(error.FileNotFound, cwd.access(io, old, .{}));

    // The plugin has the name of the DLL that's there.
    const text = try cwd.readFileAlloc(io, paths.plugin_file, arena, .limited(1 << 20));
    try testing.expectEqualStrings(script(.powershell), text);
    const start = std.mem.indexOf(u8, text, "$dir/predictor-").? + "$dir/".len;
    const name = text[start..std.mem.indexOfScalarPos(u8, text, start, '"').?];
    const dll = try cwd.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ paths.state_dir, name }), arena, .limited(1 << 20));
    try testing.expectEqualStrings("MZ", dll[0..2]);
}

//! The shell plugins. They are inside the binary, and we copy them to disk for the shells.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const paths_mod = @import("paths.zig");
const Paths = paths_mod.Paths;
const Shell = @import("shell.zig").Shell;
const platform = @import("platform.zig");

pub fn script(shell: Shell) []const u8 {
    if (platform.is_windows) return @embedFile("djehuty.ps1");
    return switch (shell) {
        .zsh => @embedFile("djehuty.zsh"),
        .bash => @embedFile("djehuty.bash"),
    };
}

/// The library for live suggestions in bash.
const live = if (platform.is_windows) "" else @embedFile("live.so");

/// Updates the copies on disk, so the next shell gets the new plugin after an upgrade.
pub fn write(io: Io, paths: *const Paths, gpa: Allocator) !void {
    // Shells source these files, so the folder must be ours.
    try paths.makeStateDir(io);
    // Goes first, because the bash plugin loads it.
    if (!platform.is_windows) try writeOne(io, paths.live_file, live, gpa);
    for (std.enums.values(Shell)) |shell| try writeOne(io, paths.pluginFile(shell), script(shell), gpa);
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

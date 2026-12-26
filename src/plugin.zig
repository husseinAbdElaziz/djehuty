//! The shell plugins. They are built into the program and copied to disk for the shells.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const paths_mod = @import("paths.zig");
const Paths = paths_mod.Paths;
const Shell = @import("shell.zig").Shell;

pub fn script(shell: Shell) []const u8 {
    return switch (shell) {
        .zsh => @embedFile("djehuty.zsh"),
        .bash => @embedFile("djehuty.bash"),
    };
}

/// The library for live suggestions in bash. Empty on a Mac.
const live = @embedFile("live.so");
pub const has_live = live.len > 0;

/// Keep the copies on disk the same as the ones inside this program.
/// After an upgrade the next shell gets the new plugin.
pub fn write(io: Io, paths: *const Paths, gpa: Allocator) !void {
    // Shells source these files. Never write them into a folder that is not ours.
    try paths.makeStateDir(io);
    // Before the bash plugin, which loads it.
    if (has_live) try writeOne(io, paths.live_file, live, gpa);
    for (std.enums.values(Shell)) |shell| try writeOne(io, paths.pluginFile(shell), script(shell), gpa);
}

fn writeOne(io: Io, path: []const u8, text: []const u8, gpa: Allocator) !void {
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
    // On the disk before it gets its name: a power cut must not leave half a file.
    try file.file.sync(io);
    try file.replace(io);
}

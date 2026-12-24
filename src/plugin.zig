//! The zsh plugin. It is built into the program and copied to disk for the shell.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const paths_mod = @import("paths.zig");
const Paths = paths_mod.Paths;

pub const script = @embedFile("djehuty.zsh");

/// Keep the copy on disk the same as the one inside this program.
/// After an upgrade the next shell gets the new plugin.
pub fn write(io: Io, paths: *const Paths, gpa: Allocator) !void {
    const cwd = Io.Dir.cwd();
    // Shells source this file. Never write it into a folder that is not ours.
    try paths.makeStateDir(io);
    if (cwd.readFileAlloc(io, paths.plugin_file, gpa, .limited(1 << 20))) |current| {
        defer gpa.free(current);
        if (std.mem.eql(u8, current, script)) return;
    } else |_| {}
    var file = try cwd.createFileAtomic(io, paths.plugin_file, .{
        .replace = true,
        .permissions = paths_mod.private_file,
    });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, script, 0);
    try file.replace(io);
}

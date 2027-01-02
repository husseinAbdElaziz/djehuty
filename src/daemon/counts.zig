//! The stats file: what the user accepted, per day. Only numbers.

const std = @import("std");
const Io = std.Io;

const Daemon = @import("../daemon.zig").Daemon;
const stats = @import("../stats.zig");
const files = @import("../files.zig");

/// Starts from zero when the file is missing or broken.
pub fn load(d: *Daemon) void {
    const text = Io.Dir.cwd().readFileAlloc(d.io, d.paths.stats_file, d.gpa, .limited(1 << 20)) catch return;
    defer d.gpa.free(text);
    d.stats = stats.Stats.parse(d.gpa, text) catch return;
}

/// The shell ran a command. It sends the length of the line and what we typed of it.
pub fn onCounts(d: *Daemon, letters: []const u8, counts: []const u8) error{OutOfMemory}!void {
    const io = d.io;
    d.stats_mutex.lockUncancelable(io);
    defer d.stats_mutex.unlock(io);
    try d.stats.add(d.gpa, stats.today(io), letters, counts);
    const text = try d.stats.write(d.gpa);
    defer d.gpa.free(text);
    // The file is small, one line per day. No sync, because this runs after every command.
    files.writePrivate(io, d.paths.stats_file, text, false) catch {};
}

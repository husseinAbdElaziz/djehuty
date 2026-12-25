//! The counts on disk: what the user took from djehuty, per day. Numbers only.

const std = @import("std");
const Io = std.Io;

const Daemon = @import("../daemon.zig").Daemon;
const stats = @import("../stats.zig");
const store = @import("store.zig");

/// Read the file at start. No file, or a broken one: start from zero.
pub fn load(d: *Daemon) void {
    const text = Io.Dir.cwd().readFileAlloc(d.io, d.paths.stats_file, d.gpa, .limited(1 << 20)) catch return;
    defer d.gpa.free(text);
    d.stats = stats.Stats.parse(d.gpa, text) catch return;
}

/// The shell ran a command. It says how long the line was and what it took from us.
pub fn onCounts(d: *Daemon, letters: []const u8, counts: []const u8) error{OutOfMemory}!void {
    const io = d.io;
    d.stats_mutex.lockUncancelable(io);
    defer d.stats_mutex.unlock(io);
    try d.stats.add(d.gpa, stats.today(io), letters, counts);
    const text = try d.stats.write(d.gpa);
    defer d.gpa.free(text);
    // The file is small: at most one line per day.
    store.rewrite(io, d.paths.stats_file, text) catch {};
}

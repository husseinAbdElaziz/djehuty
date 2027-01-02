const std = @import("std");
const history = @import("../history.zig");
const History = history.History;

/// The grey text for `prefix`, or "" when there is none.
pub fn guess(h: *History, prefix: []const u8, q: history.Query) []const u8 {
    return h.predict(prefix, q) orelse "";
}

pub fn run(h: *History, cmd: []const u8, cwd: []const u8) !?u32 {
    return h.record(.{ .cmd = cmd, .cwd = cwd });
}

/// Runs the commands in one shell.
pub fn runAll(h: *History, cmds: []const []const u8) !?u32 {
    var prev: ?u32 = null;
    for (cmds) |cmd| prev = try h.record(.{ .cmd = cmd, .prev = prev });
    return prev;
}

/// A check that refuses every line with "docs" in it.
pub fn noDocs(_: *anyopaque, line: []const u8) bool {
    return std.mem.indexOf(u8, line, "docs") == null;
}

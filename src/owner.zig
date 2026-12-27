//! Don't trust a file that belongs to another user.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform.zig");
const windows = @import("windows.zig");

/// Follows links. False when we can't check the file.
pub fn isMine(path: []const u8) bool {
    if (platform.is_windows) return windows.isMine(path);
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = buf[0..path.len :0];
    const me = std.c.geteuid();
    if (builtin.os.tag == .linux) {
        var st: std.os.linux.Statx = undefined;
        if (std.c.statx(std.os.linux.AT.FDCWD, z, 0, .{ .UID = true }, &st) != 0) return false;
        return st.uid == me;
    }
    var st: std.c.Stat = undefined;
    if (std.c.stat(z, &st) != 0) return false;
    return st.uid == me;
}

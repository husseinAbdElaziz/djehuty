//! "git status" for the drop-down list, without slowing typing down.
//! We wait a short time only, and keep the answer for two seconds.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const timeout = @import("../timeout.zig");

const max_wait_ms = 250;
const keep_ms = 2000;

/// The last answer. Typing a file name asks for it on every key.
pub const Cache = struct {
    mutex: Io.Mutex = .init,
    cwd: []u8 = &.{},
    text: []u8 = &.{},
    at: ?Io.Timestamp = null,

    pub fn deinit(self: *Cache, gpa: Allocator) void {
        gpa.free(self.cwd);
        gpa.free(self.text);
    }

    /// The status of the repo around `cwd`, or null. The result lives in `arena`.
    pub fn get(self: *Cache, gpa: Allocator, arena: Allocator, io: Io, cwd: []const u8) ?[]const u8 {
        if (cwd.len == 0 or cwd[0] != '/') return null;
        if (self.fresh(arena, io, cwd)) |text| return text;
        const text = (timeout.run(io, max_wait_ms, runGit, .{ arena, io, cwd }) catch return null) orelse return null;
        self.put(gpa, io, cwd, text);
        return text;
    }

    fn fresh(self: *Cache, arena: Allocator, io: Io, cwd: []const u8) ?[]const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const at = self.at orelse return null;
        if (!std.mem.eql(u8, self.cwd, cwd) or at.untilNow(io, .awake).toMilliseconds() >= keep_ms) return null;
        return arena.dupe(u8, self.text) catch null;
    }

    fn put(self: *Cache, gpa: Allocator, io: Io, cwd: []const u8, text: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const cwd_copy = gpa.dupe(u8, cwd) catch return;
        const text_copy = gpa.dupe(u8, text) catch return gpa.free(cwd_copy);
        self.deinit(gpa);
        self.cwd = cwd_copy;
        self.text = text_copy;
        self.at = Io.Clock.awake.now(io);
    }
};

fn runGit(arena: Allocator, io: Io, cwd: []const u8) ?[]u8 {
    const res = std.process.run(arena, io, .{
        .argv = &.{ "git", "--no-optional-locks", "-C", cwd, "status", "--porcelain", "-z" },
        .stdout_limit = .limited(512 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return null;
    return switch (res.term) {
        .exited => |code| if (code == 0) res.stdout else null,
        else => null,
    };
}

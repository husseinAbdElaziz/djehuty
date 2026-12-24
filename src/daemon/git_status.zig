//! "git status" for the drop-down list, without slowing typing down.
//! git runs in the background. A key press waits for it only a short time,
//! and an answer is used again for two seconds.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// A key press waits this long for git.
const max_wait_ms = 250;
/// An answer is used again for this long.
const keep_ms = 2000;
/// A git that runs longer than this is stopped. A huge repo can take seconds.
const give_up_s = 10;

pub const Cache = struct {
    mutex: Io.Mutex = .init,
    /// The folder of the last answer.
    cwd: []u8 = &.{},
    /// The last answer. Null when git failed there: not a repo, or too slow.
    text: ?[]u8 = null,
    at: ?Io.Timestamp = null,
    /// The folder git is running for right now. Null when no git runs.
    asked: ?[]const u8 = null,
    done: Io.Condition = .init,
    tasks: Io.Group = .init,
    /// Asks git. A test puts its own function here.
    run: *const fn (Allocator, Io, []const u8) ?[]u8 = runGit,

    pub fn deinit(self: *Cache, gpa: Allocator, io: Io) void {
        self.tasks.cancel(io);
        gpa.free(self.cwd);
        if (self.text) |t| gpa.free(t);
        self.* = .{};
    }

    /// The status of the repo around `cwd`, or null. The result lives in `arena`.
    pub fn get(self: *Cache, gpa: Allocator, arena: Allocator, io: Io, cwd: []const u8) ?[]const u8 {
        if (cwd.len == 0 or cwd[0] != '/') return null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (!self.fresh(io, cwd) and !self.runsFor(cwd) and self.start(gpa, io, cwd)) {
            // We started git, so we wait for it. But not for long.
            const deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(max_wait_ms), .clock = .awake }) };
            while (self.runsFor(cwd)) {
                self.done.waitTimeout(io, &self.mutex, deadline) catch |err| {
                    // A stop request is given only once. Hand it back to our caller.
                    if (err == error.Canceled) io.recancel();
                    break;
                };
            }
        }
        // git may still be at work in a slow repo. Then the last answer has to do.
        if (!std.mem.eql(u8, self.cwd, cwd)) return null;
        return arena.dupe(u8, self.text orelse return null) catch null;
    }

    fn fresh(self: *const Cache, io: Io, cwd: []const u8) bool {
        const at = self.at orelse return false;
        return std.mem.eql(u8, self.cwd, cwd) and at.untilNow(io, .awake).toMilliseconds() < keep_ms;
    }

    fn runsFor(self: *const Cache, cwd: []const u8) bool {
        return if (self.asked) |folder| std.mem.eql(u8, folder, cwd) else false;
    }

    /// Run git in the background. False when that is not possible now.
    fn start(self: *Cache, gpa: Allocator, io: Io, cwd: []const u8) bool {
        const copy = gpa.dupe(u8, cwd) catch return false;
        self.tasks.concurrent(io, refresh, .{ self, gpa, io, copy }) catch {
            gpa.free(copy);
            return false;
        };
        // A git that still runs for another folder is not stopped. Its answer is dropped.
        self.asked = copy;
        return true;
    }

    /// Takes `cwd`. A failure is stored too, so git is not asked again on every key.
    fn refresh(self: *Cache, gpa: Allocator, io: Io, cwd: []u8) void {
        const text = self.run(gpa, io, cwd);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // The shell went to another folder while git ran. Nobody wants this answer now.
        if (self.asked == null or self.asked.?.ptr != cwd.ptr) {
            gpa.free(cwd);
            if (text) |t| gpa.free(t);
            return;
        }
        gpa.free(self.cwd);
        if (self.text) |old| gpa.free(old);
        self.cwd = cwd;
        self.text = text;
        self.at = Io.Clock.awake.now(io);
        self.asked = null;
        self.done.broadcast(io);
    }
};

fn runGit(gpa: Allocator, io: Io, cwd: []const u8) ?[]u8 {
    const res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "--no-optional-locks", "-C", cwd, "status", "--porcelain", "-z" },
        .stdout_limit = .limited(512 * 1024),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(give_up_s), .clock = .awake }) },
    }) catch return null;
    gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) return res.stdout,
        else => {},
    }
    gpa.free(res.stdout);
    return null;
}

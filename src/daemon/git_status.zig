//! "git status" for the menu, without slowing down typing.
//! git runs in the background, and a key press only waits a short time for it.
//! We reuse an answer for two seconds. After that git runs again, and we show
//! the old answer if it's not done in time.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const safe_git = @import("safe_git.zig");
const platform = @import("../platform.zig");

/// A key press waits this long for git when there's nothing to show yet.
const max_wait_ms = 250;
/// With an old answer it only waits this long, too short to notice.
const short_wait_ms = 40;
/// We reuse an answer for this long.
const keep_ms = 2000;
/// Don't show an answer older than this.
const too_old_ms = 60_000;
/// Stop git after this. A huge repo can take seconds.
const give_up_s = 10;

pub const Cache = struct {
    mutex: Io.Mutex = .init,
    /// The folder of the last answer.
    cwd: []u8 = &.{},
    /// Null when git failed: not a repo, or too slow.
    text: ?[]u8 = null,
    at: ?Io.Timestamp = null,
    /// The folder git is running in now, or null.
    asked: ?[]const u8 = null,
    /// A key press already waited for this run. Once is enough.
    waited: bool = false,
    done: Io.Condition = .init,
    tasks: Io.Group = .init,
    /// Tests put a fake here.
    run: *const fn (Allocator, Io, []const u8) ?[]u8 = runGit,

    pub fn deinit(self: *Cache, gpa: Allocator, io: Io) void {
        self.tasks.cancel(io);
        gpa.free(self.cwd);
        if (self.text) |t| gpa.free(t);
        self.* = .{};
    }

    /// The result lives in `arena`.
    pub fn get(self: *Cache, gpa: Allocator, arena: Allocator, io: Io, cwd: []const u8) ?[]const u8 {
        if (!platform.isFullPath(cwd)) return null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const age = self.ageOf(io, cwd);
        if (age >= keep_ms and !self.runsFor(cwd)) _ = self.start(gpa, io, cwd);
        // Wait a short time, and only once per run.
        if (self.runsFor(cwd) and !self.waited) {
            self.waited = true;
            const wait_ms: i64 = if (age >= too_old_ms) max_wait_ms else short_wait_ms;
            const deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake }) };
            while (self.runsFor(cwd)) {
                self.done.waitTimeout(io, &self.mutex, deadline) catch |err| {
                    // Cancel is only reported once, so put it back for the caller.
                    if (err == error.Canceled) io.recancel();
                    break;
                };
            }
        }
        // git can still be busy in a slow repo. Use the last answer then.
        if (self.ageOf(io, cwd) >= too_old_ms) return null;
        return arena.dupe(u8, self.text orelse return null) catch null;
    }

    /// Starts git early, so the answer is there when the user gets to "git add ".
    pub fn warm(self: *Cache, gpa: Allocator, io: Io, cwd: []const u8) void {
        if (!platform.isFullPath(cwd)) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.ageOf(io, cwd) >= keep_ms and !self.runsFor(cwd)) _ = self.start(gpa, io, cwd);
    }

    /// In milliseconds. Very big when there's no answer for `cwd`.
    fn ageOf(self: *const Cache, io: Io, cwd: []const u8) i64 {
        const at = self.at orelse return std.math.maxInt(i64);
        if (!std.mem.eql(u8, self.cwd, cwd)) return std.math.maxInt(i64);
        return at.untilNow(io, .awake).toMilliseconds();
    }

    fn runsFor(self: *const Cache, cwd: []const u8) bool {
        return if (self.asked) |folder| std.mem.eql(u8, folder, cwd) else false;
    }

    /// False when we can't start it now.
    fn start(self: *Cache, gpa: Allocator, io: Io, cwd: []const u8) bool {
        const copy = gpa.dupe(u8, cwd) catch return false;
        self.tasks.concurrent(io, refresh, .{ self, gpa, io, copy }) catch {
            gpa.free(copy);
            return false;
        };
        // Don't stop a git that runs for another folder, we just drop its answer.
        self.asked = copy;
        self.waited = false;
        return true;
    }

    /// Owns `cwd`. Stores failures too, so we don't start git on every key.
    fn refresh(self: *Cache, gpa: Allocator, io: Io, cwd: []u8) void {
        const text = self.run(gpa, io, cwd);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // The shell moved to another folder while git ran, so drop the answer.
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
    const args = [_][]const u8{ "status", "--porcelain", "-z", safe_git.no_submodules };
    return safe_git.run(gpa, io, cwd, &args, 512 * 1024, .fromSeconds(give_up_s)) catch null;
}

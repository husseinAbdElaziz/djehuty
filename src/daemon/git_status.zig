//! "git status" for the menu, without slowing down typing.
//! git runs in the background, and a key press only waits a short time for it.
//! We reuse an answer for two seconds. After that git runs again, and we show
//! the old answer if it's not done in time.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const safe_git = @import("safe_git.zig");
const platform = @import("../platform.zig");

/// A key press waits this long for git when there's nothing to show yet.
const max_wait_ms = 250;
/// With an old answer it only waits this long, too short to notice.
const short_wait_ms = 40;
const keep_ms = 2000;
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

/// A fake git that answers with the folder name.
/// "/none" fails, and "/slow" hangs until `release` is set.
const Fake = struct {
    var runs: std.atomic.Value(usize) = .init(0);
    var release: Io.Event = .unset;

    fn git(gpa: Allocator, io: Io, cwd: []const u8) ?[]u8 {
        _ = runs.fetchAdd(1, .monotonic);
        if (std.mem.eql(u8, cwd, "/none")) return null;
        if (std.mem.eql(u8, cwd, "/slow")) release.wait(io) catch return null;
        return gpa.dupe(u8, cwd) catch null;
    }
};

/// Asks until git is done, because a busy machine can be slower than one wait.
fn ask(cache: *Cache, arena: Allocator, cwd: []const u8) ?[]const u8 {
    const io = testing.io;
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        if (cache.get(testing.allocator, arena, io, cwd)) |text| return text;
        {
            cache.mutex.lockUncancelable(io);
            defer cache.mutex.unlock(io);
            // git is done, so the stored text is the answer.
            if (cache.asked == null) return arena.dupe(u8, cache.text orelse return null) catch null;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch return null;
    }
    return null;
}

test "an answer is kept, and a failure too" {
    if (platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cache: Cache = .{ .run = Fake.git };
    defer cache.deinit(testing.allocator, io);
    Fake.runs.store(0, .monotonic);

    try testing.expectEqualStrings("/a", ask(&cache, arena, "/a").?);
    try testing.expectEqualStrings("/a", cache.get(testing.allocator, arena, io, "/a").?);
    try testing.expectEqual(1, Fake.runs.load(.monotonic));

    // A failure is cached too, so the next key doesn't start git again.
    try testing.expect(ask(&cache, arena, "/none") == null);
    try testing.expect(cache.get(testing.allocator, arena, io, "/none") == null);
    try testing.expectEqual(2, Fake.runs.load(.monotonic));

    // Relative paths never go to git.
    try testing.expect(cache.get(testing.allocator, arena, io, "relative") == null);
    try testing.expectEqual(2, Fake.runs.load(.monotonic));
}

test "a slow git in one folder does not hold up another folder" {
    if (platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cache: Cache = .{ .run = Fake.git };
    defer cache.deinit(testing.allocator, io);
    Fake.release.reset();

    // git hangs in "/slow". The key press gives up after a short wait.
    try testing.expect(cache.get(testing.allocator, arena, io, "/slow") == null);
    // Another folder gets its own git right away.
    try testing.expectEqualStrings("/fast", ask(&cache, arena, "/fast").?);

    // The slow git ends late, and must not replace the newer answer.
    Fake.release.set(io);
    try cache.tasks.await(io);
    try testing.expectEqualStrings("/fast", cache.cwd);
    try testing.expectEqualStrings("/fast", cache.text.?);
}

test "the real git is asked the right way" {
    const io = testing.io;
    // Set inside a git hook, and then git would use another repo.
    if (std.c.getenv("GIT_DIR") != null or std.c.getenv("GIT_INDEX_FILE") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = platform.plainSlashes(buf[0..try tmp.dir.realPath(io, &buf)]);

    // This test needs a real git. Skip it where there is none.
    const made = std.process.run(testing.allocator, io, .{ .argv = &.{ "git", "-C", root, "init", "-q" } }) catch return error.SkipZigTest;
    testing.allocator.free(made.stdout);
    testing.allocator.free(made.stderr);
    // Staged, because a git config can hide new files.
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "x" });
    const added = try std.process.run(testing.allocator, io, .{ .argv = &.{ "git", "-C", root, "add", "new.txt" } });
    testing.allocator.free(added.stdout);
    testing.allocator.free(added.stderr);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var cache: Cache = .{};
    defer cache.deinit(testing.allocator, io);

    const status = ask(&cache, arena_state.allocator(), root) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("A  new.txt\x00", status);
}

fn gitDo(root: []const u8, args: []const []const u8) bool {
    var argv: [12][]const u8 = undefined;
    argv[0] = "git";
    argv[1] = "-C";
    argv[2] = root;
    @memcpy(argv[3..][0..args.len], args);
    const res = std.process.run(testing.allocator, testing.io, .{ .argv = argv[0 .. 3 + args.len] }) catch return false;
    testing.allocator.free(res.stdout);
    testing.allocator.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

test "a program named in the repo's settings is not run" {
    const io = testing.io;
    if (std.c.getenv("GIT_DIR") != null or std.c.getenv("GIT_INDEX_FILE") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = platform.plainSlashes(buf[0..try tmp.dir.realPath(io, &buf)]);
    if (!gitDo(root, &.{ "init", "-q" })) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "x" });
    try testing.expect(gitDo(root, &.{ "add", "new.txt" }));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Planted in the repo's config. git would run it on every "git status".
    const planted = try std.fmt.allocPrint(arena, "touch '{s}/ran' #", .{root});
    try testing.expect(gitDo(root, &.{ "config", "core.fsmonitor", planted }));
    {
        var cache: Cache = .{};
        defer cache.deinit(testing.allocator, io);
        const status = ask(&cache, arena, root) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("A  new.txt\x00", status);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ran", .{}));
    }

    // We can't turn a filter off, so git must not start at all.
    try testing.expect(gitDo(root, &.{ "config", "filter.x.clean", planted }));
    {
        var cache: Cache = .{};
        defer cache.deinit(testing.allocator, io);
        try testing.expect(ask(&cache, arena, root) == null);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ran", .{}));
    }
}

test "settings that can start a program are found" {
    const namesProgram = @import("safe_git.zig").namesProgram;
    try testing.expect(!namesProgram("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = x\n"));
    try testing.expect(namesProgram("[core]\n\tbare = false\n[filter \"lfs\"]\n\tclean = git-lfs clean\n"));
    try testing.expect(namesProgram("  [ Filter \"x\"]\n"));
    try testing.expect(namesProgram("[includeIf \"gitdir:~/work/\"]\n\tpath = x\n"));

    const namesShare = @import("safe_git.zig").namesShare;
    try testing.expect(!namesShare("[core]\n\texcludesFile = ~/.gitignore\n[remote \"origin\"]\n\turl = https://example.com/a.git\n"));
    try testing.expect(namesShare("[core]\n\texcludesFile = //server/share/x\n"));
    try testing.expect(namesShare("[core]\r\n\tattributesFile = \"\\\\server\\share\\x\"\r\n"));
    // The alternates file has only paths.
    try testing.expect(namesShare("//server/share/objects\n"));
    try testing.expect(namesShare("/\\server\\share\\objects\n"));
    try testing.expect(namesShare("[core]\n\texcludesFile = \\/server/share/x\n"));
    try testing.expect(!namesShare("/home/me/other/.git/objects\n"));
    try testing.expect(namesProgram("[include]\n\tpath = /tmp/evil\n"));
    // git also accepts two sections on one line, and a "\r" or a BOM before the "[".
    try testing.expect(namesProgram("[core][filter \"x\"]\n\tclean = evil\n"));
    try testing.expect(namesProgram("\r[filter \"x\"]\n\tclean = evil\n"));
    try testing.expect(namesProgram("\xEF\xBB\xBF[filter \"x\"]\n\tclean = evil\n"));
    try testing.expect(!namesProgram("[remote \"origin\"]\n\turl = ssh://[::1]/filter\n"));
}

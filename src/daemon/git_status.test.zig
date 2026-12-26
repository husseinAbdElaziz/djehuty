const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Cache = @import("git_status.zig").Cache;

/// A git that is not real, so these tests do not depend on the machine.
/// Its answer is the folder name. "/none" fails. "/slow" hangs until `release` is set.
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

/// Ask until git is done. A busy machine can make it slower than one key press waits.
fn ask(cache: *Cache, arena: Allocator, cwd: []const u8) ?[]const u8 {
    const io = testing.io;
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        if (cache.get(testing.allocator, arena, io, cwd)) |text| return text;
        {
            cache.mutex.lockUncancelable(io);
            defer cache.mutex.unlock(io);
            // git is done. What is stored now is the answer, also when git ended a moment ago.
            if (cache.asked == null) return arena.dupe(u8, cache.text orelse return null) catch null;
        }
        io.sleep(.fromMilliseconds(50), .awake) catch return null;
    }
    return null;
}

test "an answer is kept, and a failure too" {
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

    // "No status here" is stored too, so the next key does not start git again.
    try testing.expect(ask(&cache, arena, "/none") == null);
    try testing.expect(cache.get(testing.allocator, arena, io, "/none") == null);
    try testing.expectEqual(2, Fake.runs.load(.monotonic));

    // A path that is not absolute is never passed to git.
    try testing.expect(cache.get(testing.allocator, arena, io, "relative") == null);
    try testing.expectEqual(2, Fake.runs.load(.monotonic));
}

test "a slow git in one folder does not hold up another folder" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cache: Cache = .{ .run = Fake.git };
    defer cache.deinit(testing.allocator, io);
    Fake.release.reset();

    // git hangs in "/slow". The key press gives up after a short wait.
    try testing.expect(cache.get(testing.allocator, arena, io, "/slow") == null);
    // Another folder gets its own git at once.
    try testing.expectEqualStrings("/fast", ask(&cache, arena, "/fast").?);

    // The slow git ends late. Its answer must not replace the newer one.
    Fake.release.set(io);
    try cache.tasks.await(io);
    try testing.expectEqualStrings("/fast", cache.cwd);
    try testing.expectEqualStrings("/fast", cache.text.?);
}

test "the real git is asked the right way" {
    const io = testing.io;
    // Inside a git hook these point git at another repo. Nothing to check then.
    if (std.c.getenv("GIT_DIR") != null or std.c.getenv("GIT_INDEX_FILE") != null) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];

    // This test needs a real git. Skip it where there is none.
    const made = std.process.run(testing.allocator, io, .{ .argv = &.{ "git", "-C", root, "init", "-q" } }) catch return error.SkipZigTest;
    testing.allocator.free(made.stdout);
    testing.allocator.free(made.stderr);
    // A staged file shows up with every git config. A file git does not know can be hidden.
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

/// Run git in `root` for a test. False when it failed.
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
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    if (!gitDo(root, &.{ "init", "-q" })) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "new.txt", .data = "x" });
    try testing.expect(gitDo(root, &.{ "add", "new.txt" }));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Someone else wrote this repo's settings: git would run this on every "git status".
    const planted = try std.fmt.allocPrint(arena, "touch '{s}/ran' #", .{root});
    try testing.expect(gitDo(root, &.{ "config", "core.fsmonitor", planted }));
    {
        var cache: Cache = .{};
        defer cache.deinit(testing.allocator, io);
        const status = ask(&cache, arena, root) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("A  new.txt\x00", status);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ran", .{}));
    }

    // A filter can not be switched off from outside. Then git is not started at all.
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
    try testing.expect(namesProgram("[include]\n\tpath = /tmp/evil\n"));
    // Git reads these too: two parts on one line, a "\r" or a byte order mark before the "[".
    try testing.expect(namesProgram("[core][filter \"x\"]\n\tclean = evil\n"));
    try testing.expect(namesProgram("\r[filter \"x\"]\n\tclean = evil\n"));
    try testing.expect(namesProgram("\xEF\xBB\xBF[filter \"x\"]\n\tclean = evil\n"));
    try testing.expect(!namesProgram("[remote \"origin\"]\n\turl = ssh://[::1]/filter\n"));
}

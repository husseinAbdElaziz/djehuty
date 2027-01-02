//! How the daemon runs git.
//!
//! It runs git while you type, and the folder can come from anyone: a clone, an unpacked
//! archive. Its git config can name programs, and git would run them. So we:
//!   - tell git which repo to use, so it doesn't look for one,
//!   - turn off the settings that start a program,
//!   - don't let it fetch, because that starts programs too,
//!   - don't run git at all when we can't do this, or when the repo isn't ours.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const files = @import("../files.zig");
const menu_git = @import("../menu/git.zig");
const owner = @import("../owner.zig");
const platform = @import("../platform.zig");
const windows = @import("../windows.zig");

/// A git config that is bigger than this isn't read, and git doesn't run.
const max_config = 1 << 20;

/// Goes before "git". In a partial clone git fetches missing objects by itself,
/// with a program from the repo's config. The first setting blocks every way to fetch,
/// and the second one tells a newer git not to try.
/// Windows has no "env", see `run`.
const no_fetch = if (platform.is_windows) [_][]const u8{} else [_][]const u8{
    "/usr/bin/env",
    "GIT_ALLOW_PROTOCOL=",
    "GIT_NO_LAZY_FETCH=1",
};

/// Goes before the git sub-command.
const fixed = [_][]const u8{
    "--no-pager",
    // Don't refresh the index. That writes to the repo and can run a hook.
    "--no-optional-locks",
    // A program that git asks which files changed.
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    // Otherwise "git log" starts gpg to check signed commits.
    "-c",
    "log.showSignature=false",
    // A folder inside a clone can look like its own repo, with its own config.
    "-c",
    "safe.bareRepository=explicit",
    "-c",
    "core.quotepath=off",
};

/// For "status" and "diff". A submodule has its own config, so don't run git in it.
pub const no_submodules = "--ignore-submodules=dirty";

/// Runs git in the repo around `cwd`. Caller frees the output.
/// Null when git failed, was too slow, or must not run in this folder.
pub fn run(gpa: Allocator, io: Io, cwd: []const u8, args: []const []const u8, limit: usize, give_up: Io.Duration) Io.Cancelable!?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    if (platform.is_windows) {
        // The same two settings as in `no_fetch`. No protocol has the name "none".
        windows.setEnv("GIT_ALLOW_PROTOCOL", "none");
        windows.setEnv("GIT_NO_LAZY_FETCH", "1");
    }
    const line = (argv(arena_state.allocator(), io, cwd, args) catch return null) orelse return null;
    const res = std.process.run(gpa, io, .{
        .argv = line,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = give_up, .clock = .awake }) },
    }) catch |err| return if (err == error.Canceled) error.Canceled else null;
    gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) return res.stdout,
        else => {},
    }
    gpa.free(res.stdout);
    return null;
}

/// The full command line. Null when git must not run in this folder.
fn argv(arena: Allocator, io: Io, cwd: []const u8, rest: []const []const u8) Allocator.Error!?[]const []const u8 {
    const repo = try menu_git.findRepo(arena, .{ .io = io, .cwd = cwd, .home = "" }, cwd) orelse return null;
    if (!try safeConfig(arena, io, repo)) return null;

    var out: std.ArrayList([]const u8) = .empty;
    try out.ensureTotalCapacity(arena, no_fetch.len + fixed.len + rest.len + 5);
    out.appendSliceAssumeCapacity(&no_fetch);
    out.appendAssumeCapacity("git");
    out.appendAssumeCapacity(try std.fmt.allocPrint(arena, "--git-dir={s}", .{repo.git}));
    out.appendAssumeCapacity(try std.fmt.allocPrint(arena, "--work-tree={s}", .{repo.root}));
    out.appendSliceAssumeCapacity(&.{ "-C", cwd });
    out.appendSliceAssumeCapacity(&fixed);
    out.appendSliceAssumeCapacity(rest);
    return out.items;
}

/// False when the repo's config can start a program that we can't turn off.
fn safeConfig(arena: Allocator, io: Io, repo: menu_git.Repo) Allocator.Error!bool {
    // A ".git" file can point anywhere, so these folders must be ours too.
    if (!owner.isMine(repo.git) or !owner.isMine(repo.common)) return false;
    const configs = [_][]const u8{
        try std.fs.path.join(arena, &.{ repo.common, "config" }),
        try std.fs.path.join(arena, &.{ repo.git, "config.worktree" }),
    };
    for (configs) |path| {
        const text = files.readPlain(arena, io, path, max_config) catch |err| switch (err) {
            error.FileNotFound => continue,
            // Too big or not readable, so we can't tell. Don't run git.
            else => return false,
        };
        if (namesProgram(text)) return false;
        if (platform.is_windows and namesShare(text)) return false;
    }
    if (platform.is_windows) {
        // More places for git to read objects from, one path per line.
        const path = try std.fs.path.join(arena, &.{ repo.common, "objects", "info", "alternates" });
        if (files.readPlain(arena, io, path, max_config)) |text| {
            if (namesShare(text)) return false;
        } else |err| if (err != error.FileNotFound) return false;
    }
    return true;
}

/// True when a line names a network share, like "excludesFile = //server/x".
/// Windows logs in to that server by itself, so the server learns who you are.
fn namesShare(text: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const value = if (std.mem.indexOfScalar(u8, line, '=')) |eq| line[eq + 1 ..] else line;
        for ([_][]const u8{ line, value }) |part| {
            const path = std.mem.trimStart(u8, part, " \t\"");
            // Windows takes any two of them as the start of a share, also "/\\".
            if (path.len >= 2 and isSlash(path[0]) and isSlash(path[1])) return true;
        }
    }
    return false;
}

fn isSlash(c: u8) bool {
    return c == '/' or c == '\\';
}

/// True when the config has something we can't turn off: a filter (a program git runs
/// on each changed file), or an include of another config.
fn namesProgram(config: []const u8) bool {
    // Check every "[", because git also takes "[core][filter "x"]" on one line.
    var rest = config;
    while (std.mem.findScalar(u8, rest, '[')) |at| {
        rest = std.mem.trimStart(u8, rest[at + 1 ..], " \t\r\n");
        if (std.ascii.startsWithIgnoreCase(rest, "filter") or std.ascii.startsWithIgnoreCase(rest, "include")) return true;
    }
    return false;
}

test "settings that can start a program are found" {
    try std.testing.expect(!namesProgram("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = x\n"));
    try std.testing.expect(namesProgram("[core]\n\tbare = false\n[filter \"lfs\"]\n\tclean = git-lfs clean\n"));
    try std.testing.expect(namesProgram("  [ Filter \"x\"]\n"));
    try std.testing.expect(namesProgram("[includeIf \"gitdir:~/work/\"]\n\tpath = x\n"));

    try std.testing.expect(!namesShare("[core]\n\texcludesFile = ~/.gitignore\n[remote \"origin\"]\n\turl = https://example.com/a.git\n"));
    try std.testing.expect(namesShare("[core]\n\texcludesFile = //server/share/x\n"));
    try std.testing.expect(namesShare("[core]\r\n\tattributesFile = \"\\\\server\\share\\x\"\r\n"));
    // The alternates file has only paths.
    try std.testing.expect(namesShare("//server/share/objects\n"));
    try std.testing.expect(namesShare("/\\server\\share\\objects\n"));
    try std.testing.expect(namesShare("[core]\n\texcludesFile = \\/server/share/x\n"));
    try std.testing.expect(!namesShare("/home/me/other/.git/objects\n"));
    try std.testing.expect(namesProgram("[include]\n\tpath = /tmp/evil\n"));
    // git also accepts two sections on one line, and a "\r" or a BOM before the "[".
    try std.testing.expect(namesProgram("[core][filter \"x\"]\n\tclean = evil\n"));
    try std.testing.expect(namesProgram("\r[filter \"x\"]\n\tclean = evil\n"));
    try std.testing.expect(namesProgram("\xEF\xBB\xBF[filter \"x\"]\n\tclean = evil\n"));
    try std.testing.expect(!namesProgram("[remote \"origin\"]\n\turl = ssh://[::1]/filter\n"));
}

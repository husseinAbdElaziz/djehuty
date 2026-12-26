//! How the daemon starts git.
//!
//! The daemon runs git while the user types, before Enter. The folder can come from
//! anyone: an unpacked archive, a clone. Its git settings can name programs, and git
//! would run them. So:
//!   - git is told which repo to use. It does not look for one itself.
//!   - the settings that start a program are switched off.
//!   - git is not started at all where that is not possible, or the repo is not ours.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const menu_git = @import("../menu/git.zig");
const owner = @import("../owner.zig");

/// Goes before the git sub-command.
const fixed = [_][]const u8{
    "--no-pager",
    // Do not write to the repo: no index refresh, so no hook after it either.
    "--no-optional-locks",
    // A program that git asks which files changed.
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    // "git log" would start gpg to check a signed commit.
    "-c",
    "log.showSignature=false",
    // A folder inside a clone can look like a repo of its own, with its own settings.
    "-c",
    "safe.bareRepository=explicit",
    "-c",
    "core.quotepath=off",
};

/// For "status" and "diff": do not start git inside a submodule. It has settings of its own.
pub const no_submodules = "--ignore-submodules=dirty";

/// The whole command line: git, the repo around `cwd`, the safe settings, then `rest`.
/// Null when git must not run in this folder.
pub fn argv(arena: Allocator, io: Io, cwd: []const u8, rest: []const []const u8) Allocator.Error!?[]const []const u8 {
    const repo = try menu_git.findRepo(arena, .{ .io = io, .cwd = cwd, .home = "" }, cwd) orelse return null;
    if (!try safeConfig(arena, io, repo)) return null;

    var out: std.ArrayList([]const u8) = .empty;
    try out.ensureTotalCapacity(arena, fixed.len + rest.len + 5);
    out.appendAssumeCapacity("git");
    out.appendAssumeCapacity(try std.fmt.allocPrint(arena, "--git-dir={s}", .{repo.git}));
    out.appendAssumeCapacity(try std.fmt.allocPrint(arena, "--work-tree={s}", .{repo.root}));
    out.appendSliceAssumeCapacity(&.{ "-C", cwd });
    out.appendSliceAssumeCapacity(&fixed);
    out.appendSliceAssumeCapacity(rest);
    return out.items;
}

/// False when the repo's own settings can start a program that we can not switch off.
fn safeConfig(arena: Allocator, io: Io, repo: menu_git.Repo) Allocator.Error!bool {
    // The repo's folders must be ours too. A ".git" file can point anywhere.
    if (!owner.isMine(repo.git) or !owner.isMine(repo.common)) return false;
    const files = [_][]const u8{
        try std.fs.path.join(arena, &.{ repo.common, "config" }),
        try std.fs.path.join(arena, &.{ repo.git, "config.worktree" }),
    };
    for (files) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => continue,
            // Too big or not readable: we can not tell, so git stays off.
            else => return false,
        };
        if (namesProgram(text)) return false;
    }
    return true;
}

/// True when git settings hold a part that we can not switch off from outside:
/// a filter (a program that git runs on each changed file), or more settings from another file.
pub fn namesProgram(config: []const u8) bool {
    var lines = std.mem.splitScalar(u8, config, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t");
        if (line.len == 0 or line[0] != '[') continue;
        const section = std.mem.trimStart(u8, line[1..], " \t");
        if (std.ascii.startsWithIgnoreCase(section, "filter") or std.ascii.startsWithIgnoreCase(section, "include")) return true;
    }
    return false;
}

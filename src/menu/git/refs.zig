//! The branch and tag names of a repo, read from the files in .git.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sources = @import("../base.zig").Sources;

/// Anyone can write these names, so check them before you use one.
pub const Refs = struct {
    /// Your own branches, sorted by name.
    heads: []const []const u8 = &.{},
    /// Branches of the remotes, like "origin/main". Not sorted.
    remotes: []const []const u8 = &.{},
    tags: []const []const u8 = &.{},
};

const kinds = [_][]const u8{ "heads", "remotes", "tags" };
/// Max folders we read for one repo. A repo from someone else can have any number of them.
const max_folders = 500;

/// `common` is the .git folder that all worktrees share.
pub fn load(arena: Allocator, src: Sources, common: []const u8) Allocator.Error!Refs {
    var lists: [kinds.len]std.ArrayList([]const u8) = @splat(.empty);
    var folders_left: usize = max_folders;
    for (kinds, &lists) |kind, *list| {
        try collect(arena, src, try std.fs.path.join(arena, &.{ common, "refs", kind }), "", 0, list, &folders_left);
    }
    if (src.read(arena, try std.fs.path.join(arena, &.{ common, "packed-refs" }))) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            // A line is "<hash> refs/heads/main".
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const ref = std.mem.trim(u8, line[space + 1 ..], " \r");
            if (!std.mem.startsWith(u8, ref, "refs/")) continue;
            const rest = ref["refs/".len..];
            for (kinds, &lists) |kind, *list| {
                if (rest.len <= kind.len + 1 or rest[kind.len] != '/' or !std.mem.startsWith(u8, rest, kind)) continue;
                try list.append(arena, rest[kind.len + 1 ..]);
                break;
            }
        }
    }
    sort(lists[0].items);
    return .{ .heads = lists[0].items, .remotes = lists[1].items, .tags = lists[2].items };
}

pub fn sort(names: [][]const u8) void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lt);
}

fn collect(arena: Allocator, src: Sources, refs_dir: []const u8, sub: []const u8, depth: usize, out: *std.ArrayList([]const u8), folders_left: *usize) Allocator.Error!void {
    if (depth > 6 or out.items.len > 2000 or folders_left.* == 0) return;
    folders_left.* -= 1;
    const path = try std.fs.path.join(arena, &.{ refs_dir, sub });
    const entries = src.list(arena, path) orelse return;
    for (entries) |entry| {
        if (entry.name[0] == '.') continue;
        const name = if (sub.len > 0) try std.fmt.allocPrint(arena, "{s}/{s}", .{ sub, entry.name }) else entry.name;
        if (entry.is_dir) {
            try collect(arena, src, refs_dir, name, depth + 1, out, folders_left);
        } else if (!std.mem.endsWith(u8, name, ".lock")) {
            try out.append(arena, name);
        }
    }
}

//! Files and folders.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const List = base.List;
const Sources = base.Sources;
const extends = base.extends;
const words = @import("shell_words.zig");
const platform = @import("../platform.zig");

/// The shell expands "$HOME/x", "*.txt" and "$(...)", so we can't list them.
const expands = if (platform.is_windows) "$*?" else "$*?`";

pub fn addPaths(list: *List, src: Sources, partial: []const u8, folders_only: bool) Allocator.Error!void {
    const arena = list.arena;
    if (std.mem.indexOfAny(u8, partial, expands) != null) return;
    if (std.mem.eql(u8, partial, "~")) return;

    const slash = platform.findLastSlash(partial);
    const typed_dir = if (slash) |i| partial[0 .. i + 1] else "";
    const prefix = try words.unescape(arena, if (slash) |i| partial[i + 1 ..] else partial);
    const plain_dir = platform.plainSlashes(try words.unescape(arena, typed_dir));

    const real_dir = if (std.mem.startsWith(u8, plain_dir, "~/"))
        try std.fs.path.join(arena, &.{ src.home, plain_dir[2..] })
    else if (platform.isFullPath(plain_dir))
        plain_dir
    else if (src.cwd.len > 0)
        try std.fs.path.join(arena, &.{ src.cwd, plain_dir })
    else
        return;
    if (!platform.isFullPath(real_dir)) return;

    const entries = src.list(arena, real_dir) orelse return;
    const Found = base.DirItem;
    var found: std.ArrayList(Found) = .empty;
    for (entries) |entry| {
        const name = entry.name;
        // Only show hidden files after a dot.
        if (name[0] == '.' and (prefix.len == 0 or prefix[0] != '.')) continue;
        if (!std.ascii.startsWithIgnoreCase(name, prefix)) continue;
        if (words.hasControl(name)) continue;
        if (folders_only and !entry.is_dir) continue;
        try found.append(arena, entry);
    }
    std.mem.sort(Found, found.items, {}, struct {
        fn lt(_: void, a: Found, b: Found) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lt);

    for (found.items) |f| {
        if (list.full()) break;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, typed_dir);
        if (typed_dir.len == 0) try words.escapeHere(arena, &text, f.name) else try words.escape(arena, &text, f.name);
        if (f.is_dir) try text.append(arena, platform.slashFor(typed_dir));
        // Already typed in full.
        if (std.mem.eql(u8, text.items, partial)) {
            list.whole = true;
            continue;
        }
        const display = if (f.is_dir) try std.fmt.allocPrint(arena, "{s}/", .{f.name}) else f.name;
        try list.add(.{ .kind = if (f.is_dir) .folder else .file, .text = text.items, .display = display, .desc = if (f.is_dir) "folder" else "file" });
    }
}

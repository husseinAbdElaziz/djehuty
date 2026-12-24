//! Files and folders.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const List = base.List;
const Sources = base.Sources;
const extends = base.extends;
const words = @import("shell_words.zig");

pub fn addPaths(list: *List, src: Sources, partial: []const u8, folders_only: bool) Allocator.Error!void {
    const arena = list.arena;
    // "$HOME/x", "*.txt", "$(...)": the shell changes these. We can not know the result.
    if (std.mem.indexOfAny(u8, partial, "$*?`") != null) return;
    if (std.mem.eql(u8, partial, "~")) return;

    const slash = std.mem.lastIndexOfScalar(u8, partial, '/');
    const typed_dir = if (slash) |i| partial[0 .. i + 1] else "";
    const prefix = try words.unescape(arena, if (slash) |i| partial[i + 1 ..] else partial);
    const plain_dir = try words.unescape(arena, typed_dir);

    const real_dir = if (std.mem.startsWith(u8, plain_dir, "~/"))
        try std.fs.path.join(arena, &.{ src.home, plain_dir[2..] })
    else if (plain_dir.len > 0 and plain_dir[0] == '/')
        plain_dir
    else if (src.cwd.len > 0)
        try std.fs.path.join(arena, &.{ src.cwd, plain_dir })
    else
        return;
    if (real_dir.len == 0 or real_dir[0] != '/') return;

    var dir = Io.Dir.cwd().openDir(src.io, real_dir, .{ .iterate = true }) catch return;
    defer dir.close(src.io);

    const Found = struct { name: []const u8, is_dir: bool };
    var found: std.ArrayList(Found) = .empty;
    var it = dir.iterate();
    var count: usize = 0;
    while (it.next(src.io) catch null) |entry| {
        count += 1;
        if (count > base.max_dir_entries) break;
        const name = entry.name;
        // Hidden files show only when the user asks for them with a dot.
        if (name.len == 0 or (name[0] == '.' and (prefix.len == 0 or prefix[0] != '.'))) continue;
        if (!std.ascii.startsWithIgnoreCase(name, prefix)) continue;
        if (words.hasControl(name)) continue;
        var is_dir = entry.kind == .directory;
        if (entry.kind == .sym_link) {
            // A link to a folder acts like a folder.
            if (dir.statFile(src.io, name, .{})) |st| is_dir = st.kind == .directory else |_| {}
        }
        if (folders_only and !is_dir) continue;
        try found.append(arena, .{ .name = try arena.dupe(u8, name), .is_dir = is_dir });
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
        try words.escape(arena, &text, f.name);
        if (f.is_dir) try text.append(arena, '/');
        // Typed in full already: nothing to add.
        if (std.mem.eql(u8, text.items, partial)) continue;
        const display = if (f.is_dir) try std.fmt.allocPrint(arena, "{s}/", .{f.name}) else f.name;
        try list.add(.{ .kind = if (f.is_dir) .folder else .file, .text = text.items, .display = display, .desc = if (f.is_dir) "folder" else "file" });
    }
}

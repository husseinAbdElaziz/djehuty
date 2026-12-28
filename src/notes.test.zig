const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const notes = @import("notes.zig");
const platform = @import("platform.zig");

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try f.tmp.dir.realPath(testing.io, &buf);
        f.root = try f.arena.allocator().dupe(u8, platform.plainSlashes(buf[0..n]));
        try f.tmp.dir.createDirPath(testing.io, "repo/.git");
        try f.tmp.dir.createDirPath(testing.io, "repo/src/deep");
        return f;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn expect(self: *Fixture, want: []const u8, dir: []const u8) !void {
        const arena = self.arena.allocator();
        const cwd = try std.fs.path.join(arena, &.{ self.root, dir });
        try testing.expectEqualStrings(want, try notes.read(arena, testing.io, platform.plainSlashes(cwd), true));
    }
};

test "the nearest notes in the project win" {
    var f = try Fixture.init();
    defer f.deinit();
    // Above the project, so never read.
    try f.write("CLAUDE.md", "outside");
    try f.expect("", "repo/src/deep");
    try f.write("repo/CLAUDE.md", "claude\n");
    try f.expect("claude", "repo/src/deep");
    try f.write("repo/AGENTS.md", "agents");
    try f.expect("agents", "repo");
    try f.write("repo/src/CLAUDE.md", "near");
    try f.expect("near", "repo/src/deep");
}

test "a link out of the project is not read" {
    // Windows needs a special right to make links.
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("private", "my key");
    try f.tmp.dir.symLink(testing.io, "../private", "repo/AGENTS.md", .{});
    try f.expect("", "repo");
    // A link inside the project is fine, many projects link the two files.
    try f.write("repo/notes.txt", "shared");
    try f.tmp.dir.symLink(testing.io, "notes.txt", "repo/CLAUDE.md", .{});
    try f.expect("shared", "repo");
}

test "long notes are cut, and secrets are gone before that" {
    var f = try Fixture.init();
    defer f.deinit();
    const arena = f.arena.allocator();
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(arena, "password=hunter2hunter2\n");
    for (0..400) |_| try long.appendSlice(arena, "a line of notes\n");
    try f.write("repo/AGENTS.md", long.items);
    const text = try notes.read(arena, testing.io, try std.fs.path.join(arena, &.{ f.root, "repo" }), true);
    try testing.expect(text.len <= notes.max_told and text.len > notes.max_told - 20);
    try testing.expect(std.mem.endsWith(u8, text, "a line of notes"));
    try testing.expect(std.mem.indexOf(u8, text, "hunter2") == null);
}

test "the section about commits" {
    const text =
        \\# Project
        \\Build it.
        \\```sh
        \\# commit everything
        \\```
        \\## Commit messages
        \\Use a ticket.
        \\### Types
        \\fix, feat
        \\## Docs
        \\Short.
    ;
    try testing.expectEqualStrings("Use a ticket.\n### Types\nfix, feat", notes.section(text, "commit"));
    try testing.expectEqualStrings("Short.", notes.section(text, "docs"));
    try testing.expectEqualStrings("", notes.section(text, "branch"));
    try testing.expectEqualStrings("", notes.section("## Commits", "commit"));
}

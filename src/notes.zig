//! The notes a project keeps for AI tools: AGENTS.md or CLAUDE.md.
//! Only read when privacy.project_notes is on.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const menu_git = @import("menu/git.zig");
const owner = @import("owner.zig");
const platform = @import("platform.zig");
const redact = @import("redact.zig");
const sanitize = @import("sanitize.zig");
const TestDir = @import("test_dir.zig").TestDir;

/// Max text for the model. It's small, and slow with long text.
pub const max_told = 4000;
/// The rules for commit messages are short, and more text makes the message worse.
const max_commit_rules = 1000;
/// A bigger file isn't notes.
const max_file = 1 << 20;
/// In one folder the first one wins.
const names = [_][]const u8{ "AGENTS.md", "CLAUDE.md" };

/// The start of the notes. Empty when there are none.
/// `hide` removes secrets from the text.
pub fn read(arena: Allocator, io: Io, cwd: []const u8, hide: bool) Allocator.Error![]const u8 {
    return cutAtLine(try load(arena, io, cwd, hide), max_told);
}

/// Only the part about commit messages. Empty when there's none.
pub fn commitRules(arena: Allocator, io: Io, cwd: []const u8, hide: bool) Allocator.Error![]const u8 {
    return cutAtLine(section(try load(arena, io, cwd, hide), "commit"), max_commit_rules);
}

/// Looks in `cwd` first, then up to the top folder of the git project.
fn load(arena: Allocator, io: Io, cwd: []const u8, hide: bool) Allocator.Error![]const u8 {
    if (!platform.isFullPath(cwd)) return "";
    const root = menu_git.projectRoot(io, cwd);
    const top = if (root.len > 0) root else cwd;
    var at = cwd;
    while (true) {
        for (names) |name| {
            const text = try readFile(arena, io, top, try std.fs.path.join(arena, &.{ at, name })) orelse continue;
            // Hide secrets before any cut. Half a secret is hard to find.
            const safe = if (hide) try redact.redact(arena, text) else text;
            return std.mem.trim(u8, safe, " \t\r\n");
        }
        if (at.len <= top.len) return "";
        at = std.fs.path.dirname(at) orelse return "";
    }
}

/// Null when the file isn't there or we shouldn't read it.
fn readFile(arena: Allocator, io: Io, top: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    const dir = Io.Dir.cwd();
    const st = dir.statFile(io, path, .{}) catch return null;
    // Reading a named pipe would wait forever.
    if (st.kind != .file or st.size > max_file) return null;
    // A link in a clone can point to any file of yours, like a key.
    // So the real file must be in the project too.
    const real = dir.realPathFileAlloc(io, path, arena) catch return null;
    const real_top = dir.realPathFileAlloc(io, top, arena) catch return null;
    if (platform.below(real, real_top) == null or !owner.isMine(real)) return null;
    const text = dir.readFileAlloc(io, real, arena, .limited(max_file + 1)) catch return null;
    return sanitize.inPlace(text);
}

/// The text under the first heading that has `word` in it, up to the next heading
/// of the same level. Without the heading.
pub fn section(text: []const u8, word: []const u8) []const u8 {
    var from: ?usize = null;
    var level: usize = 0;
    // A "#" in a block of code is a comment.
    var in_code = false;
    var at: usize = 0;
    while (at < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        const line = text[at..end];
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) in_code = !in_code;
        const depth = if (in_code) 0 else headingLevel(line);
        if (depth > 0) {
            if (from) |start| {
                if (depth <= level) return std.mem.trim(u8, text[start..at], " \t\r\n");
            } else if (hasWord(line, word)) {
                from = @min(end + 1, text.len);
                level = depth;
            }
        }
        at = end + 1;
    }
    return if (from) |start| std.mem.trim(u8, text[start..], " \t\r\n") else "";
}

/// True when a word of `line` starts with `word`. "Pre-commit hooks" is not about commits.
fn hasWord(line: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(line, from, word)) |at| : (from = at + 1) {
        if (at == 0 or !(std.ascii.isAlphanumeric(line[at - 1]) or line[at - 1] == '-')) return true;
    }
    return false;
}

/// 2 for "## Commits", 0 for other lines.
fn headingLevel(line: []const u8) usize {
    const n = std.mem.indexOfNone(u8, line, "#") orelse return 0;
    return if (n <= 6 and line[n] == ' ') n else 0;
}

/// Cuts after a full line, when there is one.
fn cutAtLine(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    const part = sanitize.cut(text, max);
    return part[0 .. std.mem.lastIndexOfScalar(u8, part, '\n') orelse part.len];
}

const Fixture = struct {
    dir: TestDir,

    fn init() !Fixture {
        var dir: TestDir = try .init();
        try dir.tmp.dir.createDirPath(testing.io, "repo/.git");
        try dir.tmp.dir.createDirPath(testing.io, "repo/src/deep");
        return .{ .dir = dir };
    }

    fn deinit(self: *Fixture) void {
        self.dir.deinit();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.dir.write(path, data);
    }

    fn expect(self: *Fixture, want: []const u8, dir: []const u8) !void {
        const cwd = try self.dir.path(dir);
        try testing.expectEqualStrings(want, try read(self.dir.arena.allocator(), testing.io, cwd, true));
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
    try f.dir.tmp.dir.symLink(testing.io, "../private", "repo/AGENTS.md", .{});
    try f.expect("", "repo");
    // A link inside the project is fine, many projects link the two files.
    try f.write("repo/notes.txt", "shared");
    try f.dir.tmp.dir.symLink(testing.io, "notes.txt", "repo/CLAUDE.md", .{});
    try f.expect("shared", "repo");
}

test "long notes are cut, and secrets are gone before that" {
    var f = try Fixture.init();
    defer f.deinit();
    const arena = f.dir.arena.allocator();
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(arena, "password=hunter2hunter2\n");
    for (0..400) |_| try long.appendSlice(arena, "a line of notes\n");
    try f.write("repo/AGENTS.md", long.items);
    const text = try read(arena, testing.io, try f.dir.path("repo"), true);
    try testing.expect(text.len <= max_told and text.len > max_told - 20);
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
    try testing.expectEqualStrings("Use a ticket.\n### Types\nfix, feat", section(text, "commit"));
    try testing.expectEqualStrings("Short.", section(text, "docs"));
    try testing.expectEqualStrings("", section(text, "branch"));
    try testing.expectEqualStrings("", section("## Commits", "commit"));
    try testing.expectEqualStrings("Short.", section("## Pre-commit hooks\nRun lint.\n## Commit messages\nShort.", "commit"));
}

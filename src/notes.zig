//! The notes a project keeps for AI tools: AGENTS.md or CLAUDE.md.
//! Only read when privacy.project_notes is on.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const menu_git = @import("menu/git.zig");
const owner = @import("owner.zig");
const platform = @import("platform.zig");
const redact = @import("redact.zig");
const sanitize = @import("sanitize.zig");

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
    if (!inside(real, real_top) or !owner.isMine(real)) return null;
    const text = dir.readFileAlloc(io, real, arena, .limited(max_file + 1)) catch return null;
    return sanitize.inPlace(text);
}

fn inside(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir) or path.len <= dir.len) return false;
    return platform.isSlash(path[dir.len]) or platform.isSlash(dir[dir.len - 1]);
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
            } else if (std.ascii.findIgnoreCase(line, word) != null) {
                from = @min(end + 1, text.len);
                level = depth;
            }
        }
        at = end + 1;
    }
    return if (from) |start| std.mem.trim(u8, text[start..], " \t\r\n") else "";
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

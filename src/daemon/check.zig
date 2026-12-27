//! Checks if a guess from the history can work in this folder.
//! What worked in another folder is often wrong here:
//!   "cd src" when there is no "src" here,
//!   "cat notes.md" from another project,
//!   "git checkout old-branch" after that branch is gone,
//!   "git push origin X" when the repo is on another branch,
//!   "npm run deploy" when this package.json has no such script.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const history = @import("../history.zig");
const menu = @import("../menu.zig");
const specs = @import("../specs.zig");
const shell_words = @import("../menu/shell_words.zig");
const platform = @import("../platform.zig");
const inList = @import("../menu/base.zig").inList;

pub const Checker = struct {
    arena: Allocator,
    src: menu.Sources,
    /// The alias at the start of the line and what it stands for, like "v" and "nvim".
    /// Both are empty when there's no alias.
    alias: []const u8 = "",
    alias_text: []const u8 = "",
    /// The shell has a cdpath, or zoxide in place of "cd".
    /// Then "cd name" can go to a folder that isn't here.
    cd_anywhere: bool = false,
    /// Max disk lookups per key press.
    budget: u8 = 24,
    /// The last rows we looked up. Many guesses need the same ones.
    memo_head: []const u8 = "",
    memo: menu.Menu = .{},

    pub fn check(self: *Checker) history.Check {
        return .{ .ctx = self, .func = ok };
    }

    /// `buffer` is the line as typed, `expanded` is the same line with the alias replaced.
    pub fn setAlias(self: *Checker, buffer: []const u8, expanded: []const u8) void {
        const word = buffer[0 .. std.mem.indexOfAny(u8, buffer, " \t") orelse buffer.len];
        const rest = buffer[word.len..];
        if (word.len == 0 or expanded.len <= rest.len or !std.mem.endsWith(u8, expanded, rest)) return;
        self.alias = word;
        self.alias_text = expanded[0 .. expanded.len - rest.len];
    }

    fn ok(ctx: *anyopaque, line_typed: []const u8) bool {
        const self: *Checker = @ptrCast(@alignCast(ctx));
        var line = line_typed;
        // "v notes.md" is "nvim notes.md" for this user.
        if (self.alias.len > 0 and std.mem.startsWith(u8, line, self.alias) and
            (line.len == self.alias.len or line[self.alias.len] == ' '))
        {
            line = std.mem.concat(self.arena, u8, &.{ self.alias_text, line[self.alias.len..] }) catch return true;
        }
        const c = specs.contextIn(self.src.spec_list, line);
        if (c.where != .argument) return true;
        const word = c.partial;
        if (word.len == 0 or word[0] == '-') return true;
        // The shell expands these, so we can't check them.
        if (std.mem.indexOfAny(u8, word, "$*?[]{}`\"'=<>()") != null) return true;

        const wants_folder = inList(&.{ "cd", "pushd", "rmdir" }, c.root);
        if (self.cd_anywhere and wants_folder and !std.mem.eql(u8, c.root, "rmdir")) return true;
        const is_git = std.mem.eql(u8, c.root, "git") and c.cmd != null;
        if (!wants_folder and !is_git and !inList(&readers, c.root) and !menu.isNodeTool(c.root)) return true;
        if (self.budget == 0) return true;
        self.budget -= 1;
        if (is_git or menu.isNodeTool(c.root)) return self.knownHere(line, c) catch true;
        return self.pathIsThere(line, word, wants_folder);
    }

    /// A file that a tool should read has to exist.
    fn pathIsThere(self: *Checker, line: []const u8, word: []const u8, wants_folder: bool) bool {
        if (word[0] == '~' and !std.mem.startsWith(u8, word, "~/") and !(platform.is_windows and std.mem.startsWith(u8, word, "~\\"))) return true;
        // "\folder" is on the drive you're on, and "\\server\x" is on another computer.
        if (platform.is_windows and platform.isSlash(word[0])) return true;
        if (!wants_folder) {
            // Only check words that look like a path. In "head -n 20 file", 20 isn't a file.
            if (std.mem.indexOfAny(u8, word, if (platform.is_windows) "/\\." else "/.") == null) return true;
            // "https://site" and "notes.md:12" aren't plain paths.
            if (std.mem.indexOfScalar(u8, word, ':') != null) return true;
            // "--theme one.dark": the word can be the value of the flag before it.
            if (afterLongFlag(line[0 .. line.len - word.len])) return true;
        }

        const cwd = self.src.cwd;
        const plain = platform.plainSlashes(shell_words.unescape(self.arena, word) catch return true);
        const path = if (std.mem.startsWith(u8, plain, "~/"))
            std.fs.path.join(self.arena, &.{ self.src.home, plain[2..] }) catch return true
        else if (if (platform.is_windows) platform.isFullPath(plain) else plain[0] == '/')
            plain
        else if (platform.isFullPath(cwd))
            std.fs.path.join(self.arena, &.{ cwd, plain }) catch return true
        else
            return true;
        const st = Io.Dir.cwd().statFile(self.src.io, path, .{}) catch return false;
        return !wants_folder or st.kind == .directory;
    }

    /// Branches, remotes and npm scripts have to exist in this project.
    fn knownHere(self: *Checker, line: []const u8, c: specs.Context) Allocator.Error!bool {
        const word = c.partial;
        // Git reads these in its own way: "main..dev", "HEAD~2", "v1.2", "a:b".
        if (std.mem.indexOfAny(u8, word, ":~^@.") != null) return true;
        // "HEAD" and commit hashes are fine too.
        if (std.mem.endsWith(u8, word, "HEAD") or looksLikeCommit(word)) return true;
        if (c.cmd != null and c.args == 1 and std.mem.eql(u8, c.root, "git") and std.mem.eql(u8, c.cmd.?.name, "push")) {
            // In "git push origin X", X is nearly always the current branch.
            const current = try menu.currentBranch(self.arena, self.src);
            return current.len == 0 or std.mem.startsWith(u8, current, word);
        }
        const head = line[0 .. line.len - word.len];
        if (!std.mem.eql(u8, head, self.memo_head)) {
            self.memo = try menu.build(self.arena, self.src, head);
            self.memo_head = try self.arena.dupe(u8, head);
        }
        // We don't know all the names here, so let it pass.
        if (!self.memo.exact) return true;
        if (hasWord(self.memo.items, word)) return true;
        // Not in the first rows, so search for the word itself. This also finds files for "git checkout".
        const near = try menu.build(self.arena, self.src, line[0 .. line.len - 1]);
        return near.items.len >= menu.max_items or hasWord(near.items, word);
    }
};

/// True when a row is `word`, or starts with it.
fn hasWord(items: []const menu.Item, word: []const u8) bool {
    for (items) |item| {
        if (std.mem.startsWith(u8, item.text, word)) return true;
    }
    return false;
}

/// True when the last word of `head` is a flag like "--name".
fn afterLongFlag(head: []const u8) bool {
    const text = std.mem.trimEnd(u8, head, " \t");
    const at = if (std.mem.lastIndexOfAny(u8, text, " \t")) |i| i + 1 else 0;
    return std.mem.startsWith(u8, text[at..], "--");
}

/// True for text like "3f2a9c1", the start of a commit hash.
fn looksLikeCommit(word: []const u8) bool {
    if (word.len < 7 or word.len > 40) return false;
    for (word) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

/// Tools that only read files, so the file has to exist.
/// "open" isn't here because it also takes apps and links, and "unzip" can create a folder.
const readers = [_][]const u8{
    "ls",     "ll", "la",   "eza", "lsd",  "tree", "cat",  "bat",  "less", "more", "head", "tail", "wc",
    "file",   "du", "stat", "vim", "nvim", "vi",   "nano", "code", "subl", "zed",  "rm",   "diff", "chmod",
    "source",
};

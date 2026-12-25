//! Says if a guess from the history can work where the user is right now.
//! A command that was right in another folder or another project is often wrong here:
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

pub const Checker = struct {
    arena: Allocator,
    src: menu.Sources,
    /// The alias the line starts with and what it stands for: "v" and "nvim".
    /// Both empty when the line starts with a real command.
    alias: []const u8 = "",
    alias_text: []const u8 = "",
    /// "cd name" can go to a folder that is not here: the shell has a cdpath,
    /// or zoxide stands in for "cd". The shell tells us.
    cd_anywhere: bool = false,
    /// At most this many looks at the disk for one key press.
    budget: u8 = 24,
    /// The rows for the place that was asked about last. Many guesses share one place.
    memo_head: []const u8 = "",
    memo: menu.Menu = .{},

    pub fn check(self: *Checker) history.Check {
        return .{ .ctx = self, .func = ok };
    }

    /// The alias part of a line, when the shell told us what the line means.
    /// `buffer` is the line as typed, `expanded` is the same with the alias written out.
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
        // The shell changes these words before the tool sees them. We can not know the result.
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

    /// A file or folder a tool is asked to read must be there.
    fn pathIsThere(self: *Checker, line: []const u8, word: []const u8, wants_folder: bool) bool {
        if (word[0] == '~' and !std.mem.startsWith(u8, word, "~/")) return true;
        if (!wants_folder) {
            // "head -n 20 file": 20 is not a file. Only a word that looks like a path is checked.
            if (std.mem.indexOfAny(u8, word, "/.") == null) return true;
            // "https://site" and "notes.md:12" are more than a path.
            if (std.mem.indexOfScalar(u8, word, ':') != null) return true;
            // "--theme one.dark": the word can be the value of the flag before it.
            if (afterLongFlag(line[0 .. line.len - word.len])) return true;
        }

        const cwd = self.src.cwd;
        const plain = shell_words.unescape(self.arena, word) catch return true;
        const path = if (std.mem.startsWith(u8, plain, "~/"))
            std.fs.path.join(self.arena, &.{ self.src.home, plain[2..] }) catch return true
        else if (plain[0] == '/')
            plain
        else if (cwd.len > 0 and cwd[0] == '/')
            std.fs.path.join(self.arena, &.{ cwd, plain }) catch return true
        else
            return true;
        const st = Io.Dir.cwd().statFile(self.src.io, path, .{}) catch return false;
        return !wants_folder or st.kind == .directory;
    }

    /// A name that comes from the project must be a name of this project:
    /// a branch to switch to, a remote, an npm script.
    fn knownHere(self: *Checker, line: []const u8, c: specs.Context) Allocator.Error!bool {
        const word = c.partial;
        // Git reads these in its own way: "main..dev", "HEAD~2", "v1.2", "a:b".
        if (std.mem.indexOfAny(u8, word, ":~^@.") != null) return true;
        // No branch names, and still fine: "HEAD", and the number of a commit.
        if (std.mem.endsWith(u8, word, "HEAD") or looksLikeCommit(word)) return true;
        if (c.cmd != null and c.args == 1 and std.mem.eql(u8, c.root, "git") and std.mem.eql(u8, c.cmd.?.name, "push")) {
            // "git push origin X": X is the branch the repo is on, nearly always.
            const current = try menu.currentBranch(self.arena, self.src);
            return current.len == 0 or std.mem.startsWith(u8, current, word);
        }
        const head = line[0 .. line.len - word.len];
        if (!std.mem.eql(u8, head, self.memo_head)) {
            self.memo = try menu.build(self.arena, self.src, head);
            self.memo_head = try self.arena.dupe(u8, head);
        }
        // Nothing is known about this place.
        if (!self.memo.exact) return true;
        if (hasWord(self.memo.items, word)) return true;
        // Not among the first rows. Look closer. This also finds a file for "git checkout".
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

/// True for text like "3f2a9c1": the start of the number of a commit.
fn looksLikeCommit(word: []const u8) bool {
    if (word.len < 7 or word.len > 40) return false;
    for (word) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

/// Tools that read the files they are given. A file that is not there is no use to them.
/// Not "open": it also takes apps and links. Not "unzip": it can name a folder to make.
const readers = [_][]const u8{
    "ls",     "ll", "la",   "eza", "lsd",  "tree", "cat",  "bat",  "less", "more", "head", "tail", "wc",
    "file",   "du", "stat", "vim", "nvim", "vi",   "nano", "code", "subl", "zed",  "rm",   "diff", "chmod",
    "source",
};

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

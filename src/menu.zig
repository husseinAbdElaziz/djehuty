//! The drop-down list under the cursor.
//! It collects what could come next: commands, sub-commands, flags,
//! files, git branches and package.json scripts.
//! Everything is read from this machine. Nothing here talks to a model.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const specs = @import("specs.zig");
const History = @import("history.zig").History;
const base = @import("menu/base.zig");
const commands = @import("menu/commands.zig");
const files = @import("menu/files.zig");
const git = @import("menu/git.zig");
const project = @import("menu/project.zig");

pub const max_items = base.max_items;
pub const Kind = base.Kind;
pub const Item = base.Item;
pub const Sources = base.Sources;
pub const CommandIndex = commands.CommandIndex;
const List = base.List;
const inList = base.inList;
const extends = base.extends;

pub const Menu = struct {
    items: []Item = &.{},
    /// Length of the word under the cursor. The picked item replaces it.
    token_len: usize = 0,
    /// The first item is a sure guess, like the current branch after "git push origin".
    /// It stays first and is also shown as grey text.
    strong: bool = false,
};

/// True when the list for this line wants to show changed files ("git add ").
pub fn needsGitStatus(spec_list: []const specs.Cmd, buffer: []const u8) bool {
    const ctx = specs.contextIn(spec_list, buffer);
    if (ctx.where != .argument or !std.mem.eql(u8, ctx.root, "git")) return false;
    const cmd = ctx.cmd orelse return false;
    if (ctx.partial.len > 0 and ctx.partial[0] == '-') return false;
    return git.showsChanged(cmd.name);
}

pub fn build(arena: Allocator, src: Sources, buffer: []const u8) Allocator.Error!Menu {
    const ctx = specs.contextIn(src.spec_list, buffer);
    const partial = ctx.partial;
    var list: List = .{ .arena = arena };
    var strong = false;

    switch (ctx.where) {
        .nothing => return .{},
        .command => {
            if (partial.len == 0) return .{};
            if (looksLikePath(partial)) {
                try files.addPaths(&list, src, partial, false);
            } else {
                try commands.addCommands(&list, src, partial);
            }
        },
        .flag_value => if (partial.len > 0) try files.addPaths(&list, src, partial, false),
        .argument => {
            if (partial.len > 0 and partial[0] == '-') {
                if (ctx.cmd) |cmd| try commands.addFlags(&list, cmd, partial);
            } else {
                const root = ctx.root;
                const leaf = if (ctx.cmd) |c| c.name else root;
                const has_subs = if (ctx.cmd) |c| c.subs.len > 0 else false;
                if (ctx.cmd) |cmd| {
                    if (ctx.args == 0) {
                        for (cmd.subs) |*s| {
                            if (extends(s.name, partial))
                                try list.add(.{ .kind = .sub, .text = s.name, .desc = s.desc });
                        }
                    }
                }
                // Places where a file name makes no sense.
                var no_files = false;
                if (std.mem.eql(u8, root, "git") and ctx.cmd != null) {
                    no_files = try git.addGit(&list, src, leaf, ctx.args, partial, &strong);
                } else if (isNodeTool(root) and ctx.args == 0 and
                    (std.mem.eql(u8, leaf, "run") or (std.mem.eql(u8, leaf, root) and !std.mem.eql(u8, root, "npm"))))
                {
                    try project.addScripts(&list, src, partial);
                } else if (std.mem.eql(u8, root, "ssh") and ctx.args == 0) {
                    try project.addSshHosts(&list, src, partial);
                    no_files = true;
                } else if (std.mem.eql(u8, root, "make")) {
                    try project.addMakeTargets(&list, src, partial);
                }

                // A file list that pops up after every space is noise.
                // Show it when the tool works on files, or when the user started a name.
                const show_files = if (looksLikePath(partial))
                    true
                else if (no_files or has_subs)
                    false
                else if (ctx.cmd != null)
                    partial.len > 0
                else
                    partial.len > 0 or takesFiles(root);
                if (show_files) try files.addPaths(&list, src, partial, wantsFolder(root));
            }
        },
    }
    return .{ .items = list.items.items, .token_len = partial.len, .strong = strong and list.items.items.len > 0 };
}

/// Put what the user really uses on top:
/// whole lines from the history first, then the items by last use.
pub fn applyHistory(arena: Allocator, m: *Menu, history: *const History, buffer: []const u8) Allocator.Error!void {
    if (m.token_len > buffer.len) return;
    const head = buffer[0 .. buffer.len - m.token_len];
    const pinned: usize = if (m.strong) 1 else 0;

    // Newest use first. Items never used keep their order.
    const texts = try arena.alloc([]const u8, m.items.len);
    const scores = try arena.alloc(u64, m.items.len);
    for (m.items, texts) |it, *t| t.* = std.mem.trimEnd(u8, it.text, "/");
    @memset(scores, 0);
    history.lastUse(head, texts, scores);
    var i: usize = pinned + 1;
    while (i < m.items.len) : (i += 1) {
        const item = m.items[i];
        const score = scores[i];
        var j = i;
        while (j > pinned and scores[j - 1] < score) : (j -= 1) {
            m.items[j] = m.items[j - 1];
            scores[j] = scores[j - 1];
        }
        m.items[j] = item;
        scores[j] = score;
    }

    var lines: [3][]const u8 = undefined;
    const n = history.newest(buffer, &lines);
    var rows: std.ArrayList(Item) = .empty;
    try rows.appendSlice(arena, m.items[0..pinned]);
    for (lines[0..n]) |cmd| {
        if (cmd.len > 200 or std.mem.indexOfScalar(u8, cmd, '\n') != null) continue;
        const text = cmd[head.len..];
        // The same as a plain item: that item is enough.
        var dup = false;
        for (m.items) |it| {
            if (std.mem.eql(u8, it.text, text)) dup = true;
        }
        if (dup) continue;
        try rows.append(arena, .{ .kind = .history, .text = text, .display = cmd, .desc = "history" });
    }
    if (rows.items.len == pinned) return;
    try rows.appendSlice(arena, m.items[pinned..]);
    m.items = rows.items;
}

fn looksLikePath(word: []const u8) bool {
    if (word.len == 0) return false;
    return word[0] == '.' or word[0] == '~' or std.mem.indexOfScalar(u8, word, '/') != null;
}

fn isNodeTool(root: []const u8) bool {
    return inList(&.{ "npm", "pnpm", "yarn", "bun" }, root);
}

fn wantsFolder(root: []const u8) bool {
    return inList(&.{ "cd", "pushd", "rmdir", "mkdir" }, root);
}

/// Tools that are nearly always followed by a file or folder name.
fn takesFiles(root: []const u8) bool {
    return wantsFolder(root) or inList(&.{
        "cat",  "ls",    "ll",  "la",    "vim",  "nvim",  "vi",    "nano",   "code",    "open", "less", "more",
        "head", "tail",  "rm",  "cp",    "mv",   "touch", "chmod", "chown",  "source",  "bat",  "wc",   "diff",
        "tar",  "unzip", "zip", "file",  "stat", "du",    "tree",  "python", "python3", "node", "sh",   "bash",
        "zsh",  "ln",    "scp", "rsync", "eza",  "lsd",   "subl",  "zed",
    }, root);
}

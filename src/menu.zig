//! The drop-down list under the cursor.
//! It collects what could come next: commands, sub-commands, flags,
//! files, git branches and package.json scripts.
//! Everything is read from this machine. Nothing here talks to a model.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const specs = @import("specs.zig");
const history = @import("history.zig");
const History = history.History;
const base = @import("menu/base.zig");
const commands = @import("menu/commands.zig");
const files = @import("menu/files.zig");
const git = @import("menu/git.zig");
const project = @import("menu/project.zig");
const shell_words = @import("menu/shell_words.zig");

pub const max_items = base.max_items;
pub const Kind = base.Kind;
pub const Item = base.Item;
pub const Sources = base.Sources;
pub const CommandIndex = commands.CommandIndex;
pub const projectRoot = git.projectRoot;
pub const isSafeRef = git.isSafeRef;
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
    /// Words the user typed at this place before may be added as rows.
    /// False where the list is complete by itself, like the branches of this repo.
    open: bool = false,
    /// "cd" to a folder somewhere else: the letters to look for in its name.
    /// Empty when a jump makes no sense here.
    jump: []const u8 = "",
    /// The rows are all that fits here, like the branches of this repo.
    /// A word that is not one of them is wrong at this place.
    exact: bool = false,
};

/// At most this many rows come from words the user typed before.
const max_learned = 6;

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
    var open = false;
    var exact = false;
    var jump: []const u8 = "";

    switch (ctx.where) {
        .nothing => return .{},
        .command => {
            if (partial.len == 0) return .{};
            if (looksLikePath(partial)) {
                try files.addPaths(&list, src, partial, false);
            } else {
                try commands.addCommands(&list, src, partial);
                // Aliases and shell functions are not in PATH. The history knows them.
                open = true;
            }
        },
        .flag_value => {
            if (partial.len > 0) try files.addPaths(&list, src, partial, false);
            open = !looksLikePath(partial);
        },
        .argument => {
            if (partial.len > 0 and partial[0] == '-') {
                if (ctx.cmd) |cmd| try commands.addFlags(&list, cmd, partial);
                // A tool we have no spec for: the flags used before are all we know.
                open = ctx.cmd == null;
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
                // True where the rows come from this project. Words from other places do not fit.
                var closed = false;
                if (std.mem.eql(u8, root, "git") and ctx.cmd != null) {
                    const before = list.items.items.len;
                    no_files = try git.addGit(&list, src, leaf, ctx.args, partial, &strong);
                    const found = list.items.items.len > before;
                    closed = no_files or found;
                    // We read the names from the repo itself, so the list is complete.
                    exact = found and ctx.args == 0 and inList(&.{ "checkout", "switch", "push", "pull", "fetch" }, leaf);
                } else if (isNodeTool(root) and ctx.args == 0 and
                    (std.mem.eql(u8, leaf, "run") or (std.mem.eql(u8, leaf, root) and !std.mem.eql(u8, root, "npm"))))
                {
                    const before = list.items.items.len;
                    try project.addScripts(&list, src, partial);
                    // After "run" only a script of this project fits.
                    // Without "run" the tool's own commands fit too, and we do not know them all.
                    closed = std.mem.eql(u8, leaf, "run");
                    exact = closed and list.items.items.len > before;
                } else if (std.mem.eql(u8, root, "ssh") and ctx.args == 0) {
                    try project.addSshHosts(&list, src, partial);
                    no_files = true;
                } else if (std.mem.eql(u8, root, "make")) {
                    try project.addMakeTargets(&list, src, partial);
                    closed = true;
                }
                // File names come from the folder, not from the past.
                open = !closed and !isFileTool(root) and !looksLikePath(partial);
                if (wantsJump(root) and ctx.args == 0 and partial.len >= 2 and partial[0] != '-' and !looksLikePath(partial)) jump = partial;

                // A file list that pops up after every space is noise.
                // Show it when the tool works on files, or when the user started a name.
                const show_files = if (looksLikePath(partial))
                    true
                else if (no_files or has_subs)
                    false
                else if (ctx.cmd != null)
                    partial.len > 0
                else
                    partial.len > 0 or isFileTool(root);
                if (show_files) try files.addPaths(&list, src, partial, wantsFolder(root));
            }
        },
    }
    return .{
        .items = list.items.items,
        .token_len = partial.len,
        .strong = strong and list.items.items.len > 0,
        .open = open,
        .jump = jump,
        .exact = exact,
    };
}

/// The branch of the repo around the folder in `src`. Empty when there is none.
pub fn currentBranch(arena: Allocator, src: Sources) Allocator.Error![]const u8 {
    const repo = try git.findRepo(arena, src, src.cwd) orelse return "";
    return git.currentBranch(arena, src, repo);
}

/// "cd dje" can go to a folder somewhere else that the user works in a lot.
/// `spots` are such folders, best first. They get their own rows, after the folders here.
pub fn addJumps(arena: Allocator, m: *Menu, src: Sources, spots: []const history.Spot) Allocator.Error!void {
    var out: std.ArrayList(Item) = .empty;
    try out.ensureTotalCapacity(arena, m.items.len + spots.len);
    out.appendSliceAssumeCapacity(m.items);
    for (spots) |spot| {
        if (out.items.len >= max_items) break;
        if (std.mem.eql(u8, spot.path, src.cwd) or shell_words.hasControl(spot.path)) continue;
        // It may be gone by now.
        const st = Io.Dir.cwd().statFile(src.io, spot.path, .{}) catch continue;
        if (st.kind != .directory) continue;

        const parent = std.fs.path.dirname(spot.path) orelse continue;
        const name = std.fs.path.basename(spot.path);
        var text: std.ArrayList(u8) = .empty;
        if (std.mem.eql(u8, parent, src.cwd)) {
            // Right below us: the short name is enough.
        } else if (below(spot.path, src.home)) |rest| {
            try text.appendSlice(arena, "~/");
            try shell_words.escape(arena, &text, rest[0 .. rest.len - name.len]);
        } else {
            try shell_words.escape(arena, &text, spot.path[0 .. spot.path.len - name.len]);
        }
        try shell_words.escape(arena, &text, name);
        try text.append(arena, '/');
        var dup = false;
        for (out.items) |item| {
            if (std.mem.eql(u8, item.text, text.items)) dup = true;
        }
        if (dup) continue;
        const where = if (below(parent, src.home)) |rest| try std.fmt.allocPrint(arena, "~/{s}", .{rest}) else parent;
        out.appendAssumeCapacity(.{
            .kind = .jump,
            .text = text.items,
            .display = try std.fmt.allocPrint(arena, "{s}/", .{name}),
            .desc = where,
        });
    }
    m.items = out.items;
}

/// The part of `path` after `dir` and its slash. Null when `path` is not inside `dir`.
fn below(path: []const u8, dir: []const u8) ?[]const u8 {
    if (dir.len < 2 or path.len <= dir.len + 1) return null;
    if (!std.mem.startsWith(u8, path, dir) or path[dir.len] != '/') return null;
    return path[dir.len + 1 ..];
}

/// Put what the user really uses on top, and add what only the history knows.
/// Whole lines come first, then the rows by how much they are used at this place.
pub fn applyHistory(arena: Allocator, m: *Menu, hist: *History, buffer: []const u8, q: history.Query) Allocator.Error!void {
    if (m.token_len > buffer.len) return;
    const head = buffer[0 .. buffer.len - m.token_len];
    const pinned: usize = if (m.strong) 1 else 0;

    // Find a row by its text. "src/" and "src" are the same use.
    var by_text: std.StringHashMapUnmanaged(u32) = .empty;
    try by_text.ensureTotalCapacity(arena, @intCast(m.items.len));
    for (m.items, 0..) |item, i| {
        const slot = by_text.getOrPutAssumeCapacity(std.mem.trimEnd(u8, item.text, "/"));
        if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
    }
    var rows: std.ArrayList(Item) = .empty;
    try rows.ensureTotalCapacity(arena, m.items.len + max_learned);
    rows.appendSliceAssumeCapacity(m.items);
    const weights = try arena.alloc(f32, m.items.len + max_learned);
    @memset(weights, 0);

    var learned: [max_learned]history.Word = undefined;
    var n_learned: usize = 0;
    var it = hist.words(buffer, head.len, q);
    while (it.next()) |word| {
        if (rowFor(&by_text, word.text)) |i| {
            weights[i] += word.w;
            continue;
        }
        // A word typed once can be a typo. Twice is a habit.
        if (!m.open or word.uses < 2) continue;
        if (word.text.len <= m.token_len or word.text.len > 60 or !shell_words.isSafe(word.text)) continue;
        if (n_learned == max_learned and word.w <= learned[n_learned - 1].w) continue;
        var at: usize = @min(n_learned, max_learned - 1);
        while (at > 0 and learned[at - 1].w < word.w) : (at -= 1) learned[at] = learned[at - 1];
        learned[at] = word;
        if (n_learned < max_learned) n_learned += 1;
    }
    for (learned[0..n_learned]) |word| {
        weights[rows.items.len] = word.w;
        // A copy: the history can change once its lock is let go.
        rows.appendAssumeCapacity(.{ .kind = .learned, .text = try arena.dupe(u8, word.text), .desc = "history" });
    }

    // Most used first. Rows never used keep their order.
    const items = rows.items;
    var i: usize = pinned + 1;
    while (i < items.len) : (i += 1) {
        const item = items[i];
        const w = weights[i];
        var j = i;
        while (j > pinned and weights[j - 1] < w) : (j -= 1) {
            items[j] = items[j - 1];
            weights[j] = weights[j - 1];
        }
        items[j] = item;
        weights[j] = w;
    }

    var line_buf: [history.WordIter.max_lines][]const u8 = undefined;
    const lines = it.lines(&line_buf);
    var out: std.ArrayList(Item) = .empty;
    try out.ensureTotalCapacity(arena, items.len + lines.len);
    out.appendSliceAssumeCapacity(items[0..pinned]);
    for (lines) |line| {
        if (line.len > 200 or std.mem.indexOfScalar(u8, line, '\n') != null) continue;
        // The same as a plain row: that row is enough.
        var dup = false;
        for (items) |item| {
            if (std.mem.eql(u8, item.text, line[head.len..])) dup = true;
        }
        if (dup) continue;
        // A line that can not work here, like "cd" to a folder that is not here, is left out.
        if (q.check) |check| {
            if (!check.ok(line)) continue;
        }
        const cmd = try arena.dupe(u8, line);
        out.appendAssumeCapacity(.{ .kind = .history, .text = cmd[head.len..], .display = cmd, .desc = "history" });
    }
    out.appendSliceAssumeCapacity(items[pinned..]);
    m.items = out.items;
}

/// The row a word from the history counts for.
/// "src/menu.zig" in the history also counts for the folder row "src/".
fn rowFor(by_text: *const std.StringHashMapUnmanaged(u32), word: []const u8) ?u32 {
    if (by_text.get(std.mem.trimEnd(u8, word, "/"))) |i| return i;
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, word, from, '/')) |slash| : (from = slash + 1) {
        if (by_text.get(word[0..slash])) |i| return i;
    }
    return null;
}

/// The part that all rows share after what was typed. Null when there is none.
/// "cat src/me" with the rows "src/menu/" and "src/menu.zig" gives "nu".
/// Rows from the history and jump rows do not count: they are guesses, not the full set.
pub fn commonRest(m: *const Menu, typed: []const u8) ?[]const u8 {
    // A cut list does not show all there is.
    if (m.items.len >= max_items) return null;
    // "." and ".." are whole words: the folder here, the folder above.
    // "git add ." must not get a grey "git" from ".git/" and ".gitignore".
    if (std.mem.eql(u8, typed, ".") or std.mem.eql(u8, typed, "..")) return null;
    var common: ?[]const u8 = null;
    for (m.items) |item| {
        switch (item.kind) {
            .history, .learned, .jump => continue,
            else => {},
        }
        if (!std.mem.startsWith(u8, item.text, typed)) return null;
        const so_far = common orelse {
            common = item.text;
            continue;
        };
        common = so_far[0 .. std.mem.indexOfDiff(u8, so_far, item.text) orelse so_far.len];
    }
    const text = common orelse return null;
    return if (text.len > typed.len) text[typed.len..] else null;
}

fn looksLikePath(word: []const u8) bool {
    if (word.len == 0) return false;
    return word[0] == '.' or word[0] == '~' or std.mem.indexOfScalar(u8, word, '/') != null;
}

pub fn isNodeTool(root: []const u8) bool {
    return inList(&.{ "npm", "pnpm", "yarn", "bun" }, root);
}

fn wantsFolder(root: []const u8) bool {
    return inList(&.{ "cd", "pushd", "rmdir", "mkdir" }, root);
}

fn wantsJump(root: []const u8) bool {
    return inList(&.{ "cd", "pushd" }, root);
}

/// Tools that are nearly always followed by a file or folder name.
fn isFileTool(root: []const u8) bool {
    return wantsFolder(root) or inList(&.{
        "cat",  "ls",    "ll",  "la",    "vim",  "nvim",  "vi",    "nano",   "code",    "open", "less", "more",
        "head", "tail",  "rm",  "cp",    "mv",   "touch", "chmod", "chown",  "source",  "bat",  "wc",   "diff",
        "tar",  "unzip", "zip", "file",  "stat", "du",    "tree",  "python", "python3", "node", "sh",   "bash",
        "zsh",  "ln",    "scp", "rsync", "eza",  "lsd",   "subl",  "zed",
    }, root);
}

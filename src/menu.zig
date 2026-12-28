//! The menu under the cursor: commands, sub-commands, flags, files, git branches
//! and package.json scripts. All of it comes from this machine, without a model.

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
const urls = @import("history/urls.zig");
const platform = @import("platform.zig");

/// What a path on the line can end with.
const slashes = if (platform.is_windows) "/\\" else "/";

pub const max_items = base.max_items;
pub const Kind = base.Kind;
pub const Item = base.Item;
pub const Sources = base.Sources;
pub const CommandIndex = commands.CommandIndex;
pub const projectRoot = git.projectRoot;
pub const isSafeRef = git.isSafeRef;
const List = base.List;
pub const inList = base.inList;
const extends = base.extends;

pub const Menu = struct {
    items: []Item = &.{},
    /// Length of the word under the cursor. The picked item replaces it.
    token_len: usize = 0,
    /// The first item is a sure guess, like the current branch after "git push origin".
    /// It stays first and is also the grey text.
    strong: bool = false,
    /// We can add words you typed here before.
    /// False when the menu already has everything, like the branches of this repo.
    open: bool = false,
    /// For "cd" to a folder in another place: the letters to look for in its name.
    /// Empty when that makes no sense here.
    jump: []const u8 = "",
    /// The word under the cursor, when it can be the start of a URL. See addUrls.
    url: []const u8 = "",
    /// The rows are everything that's valid here, like the branches of this repo.
    /// Any other word is wrong.
    exact: bool = false,
    /// The typed word is already a full name, like "git" next to "git-shell".
    whole: bool = false,
};

/// Max rows from words you typed before.
const max_learned = 6;

/// True for lines like "git add ", where the menu shows changed files.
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
    // After "https://" only a URL fits. The rows come later, from the history.
    if (ctx.where != .command and std.mem.indexOf(u8, partial, "://") != null and urls.startsUrl(partial))
        return .{ .token_len = partial.len, .url = partial };

    switch (ctx.where) {
        .nothing => return .{},
        .command => {
            if (partial.len == 0) return .{};
            if (looksLikePath(partial)) {
                try files.addPaths(&list, src, partial, false);
            } else {
                try commands.addCommands(&list, src, partial);
                // Aliases and shell functions aren't in PATH, but the history has them.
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
                // There's no spec for this tool, so we only know the flags you used before.
                open = ctx.cmd == null or src.learned;
            } else {
                const root = ctx.root;
                const leaf = if (ctx.cmd) |c| c.name else root;
                const has_subs = if (ctx.cmd) |c| c.subs.len > 0 else false;
                if (ctx.cmd) |cmd| {
                    if (ctx.args == 0) {
                        for (cmd.subs) |*s| {
                            if (list.fits(s.name, partial))
                                try list.add(.{ .kind = .sub, .text = s.name, .desc = s.desc });
                        }
                    }
                }
                // Places where a file name makes no sense.
                var no_files = false;
                // The rows come from this project, so words from other places don't fit.
                var closed = false;
                // bun also runs a file: "bun main.ts", "bun run main.ts".
                const runs_file = std.mem.eql(u8, root, "bun") and ctx.args == 0 and
                    (std.mem.eql(u8, leaf, root) or std.mem.eql(u8, leaf, "run"));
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
                    // After "run" only the scripts of this project fit.
                    // Without it the tool's own commands fit too, and we don't know them all.
                    closed = std.mem.eql(u8, leaf, "run") and !runs_file;
                    exact = closed and list.items.items.len > before;
                } else if (std.mem.eql(u8, root, "ssh") and ctx.args == 0) {
                    try project.addSshHosts(&list, src, partial);
                    no_files = true;
                } else if (std.mem.eql(u8, root, "make")) {
                    try project.addMakeTargets(&list, src, partial);
                    closed = true;
                }
                // File names come from the folder, so skip the ones from the history.
                open = !closed and !isFileTool(root) and !looksLikePath(partial);
                if (wantsJump(root) and ctx.args == 0 and partial.len >= 2 and partial[0] != '-' and !looksLikePath(partial)) jump = partial;

                // Files after every space are noise. Only show them when the tool works on files,
                // or when you started a name.
                const show_files = if (looksLikePath(partial))
                    true
                else if (no_files or (has_subs and !runs_file and !src.learned))
                    false
                else if (ctx.cmd != null and !src.learned)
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
        // Only with the ":". "http" alone can be a branch, a folder or "httpd".
        .url = if (ctx.where != .command and urls.startsUrl(partial) and std.mem.indexOfScalar(u8, partial, ':') != null) partial else "",
        .exact = exact,
        .whole = list.whole,
    };
}

/// The local branches. Empty outside a repo.
pub fn branchNames(arena: Allocator, src: Sources) Allocator.Error![]const []const u8 {
    const repo = try git.findRepo(arena, src, src.cwd) orelse return &.{};
    return git.branchNames(arena, src, repo);
}

/// Empty outside a repo.
pub fn currentBranch(arena: Allocator, src: Sources) Allocator.Error![]const u8 {
    const repo = try git.findRepo(arena, src, src.cwd) orelse return "";
    return git.currentBranch(arena, src, repo);
}

/// "cd dje" can also go to a folder in another place. `spots` has the ones you use most,
/// best first. They go after the folders here.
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
            // It's in this folder, so the short name is enough.
        } else if (below(spot.path, src.home)) |rest| {
            try text.appendSlice(arena, "~/");
            try shell_words.escape(arena, &text, rest[0 .. rest.len - name.len]);
        } else {
            try shell_words.escape(arena, &text, spot.path[0 .. spot.path.len - name.len]);
        }
        try shell_words.escape(arena, &text, name);
        try text.append(arena, '/');
        if (platform.is_windows) std.mem.replaceScalar(u8, text.items, '/', '\\');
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

/// Max rows for a URL.
const max_urls = 8;

/// The next part of the URLs you used before: the host, then one folder at a time.
/// These rows go first.
pub fn addUrls(arena: Allocator, m: *Menu, hist: *History, q: history.Query) Allocator.Error!void {
    var parts: [max_urls]history.UrlPart = undefined;
    const n = hist.urlParts(m.url, q, &parts);
    var out: std.ArrayList(Item) = .empty;
    try out.ensureTotalCapacity(arena, n + m.items.len);
    for (parts[0..n]) |part| {
        const rest = part.text[m.url.len..];
        if (shell_words.hasControl(rest)) continue;
        // Keep what is typed as it is, so the shell still finds the row.
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, m.url);
        try shell_words.escape(arena, &text, rest);
        const is_folder = part.text[part.text.len - 1] == '/';
        const path_at = (std.mem.indexOf(u8, part.text, "://") orelse 0) + 3;
        const name_end = part.text.len - @intFromBool(is_folder);
        const is_host = std.mem.indexOfScalarPos(u8, part.text[0..name_end], path_at, '/') == null;
        const name_at = if (is_host) 0 else std.mem.lastIndexOfScalar(u8, part.text[0..name_end], '/').? + 1;
        out.appendAssumeCapacity(.{
            .kind = if (is_host) .host else if (is_folder) .folder else .file,
            .text = text.items,
            // Copy it, the history can change after we unlock it.
            .display = try arena.dupe(u8, part.text[name_at..]),
            .desc = "history",
        });
    }
    out.appendSliceAssumeCapacity(m.items[0..@min(m.items.len, max_items - out.items.len)]);
    m.items = out.items;
}

/// The part of `path` after `dir` and its slash. Null when `path` isn't inside `dir`.
fn below(path: []const u8, dir: []const u8) ?[]const u8 {
    if (dir.len < 2 or path.len <= dir.len + 1) return null;
    if (!std.mem.startsWith(u8, path, dir) or path[dir.len] != '/') return null;
    return path[dir.len + 1 ..];
}

/// Sorts the rows by how much you use them here, and adds rows from the history.
/// Whole lines from the history go on top.
pub fn applyHistory(arena: Allocator, m: *Menu, hist: *History, buffer: []const u8, q: history.Query) Allocator.Error!void {
    if (m.token_len > buffer.len) return;
    const head = buffer[0 .. buffer.len - m.token_len];
    const pinned: usize = if (m.strong) 1 else 0;

    // Finds a row by its text. "src/" and "src" count as the same.
    var by_text: std.StringHashMapUnmanaged(u32) = .empty;
    try by_text.ensureTotalCapacity(arena, @intCast(m.items.len));
    for (m.items, 0..) |item, i| {
        const slot = by_text.getOrPutAssumeCapacity(std.mem.trimEnd(u8, item.text, slashes));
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
        // A word you typed only once can be a typo.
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
        // Copy it, the history can change after we unlock it.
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
        // We already have a row for this.
        var dup = false;
        for (items) |item| {
            if (std.mem.eql(u8, item.text, line[head.len..])) dup = true;
        }
        if (dup) continue;
        // Skip a line that can't work here, like "cd" to a folder that isn't here.
        if (q.check) |check| {
            if (!check.ok(line)) continue;
        }
        const cmd = try arena.dupe(u8, line);
        out.appendAssumeCapacity(.{ .kind = .history, .text = cmd[head.len..], .display = cmd, .desc = "history" });
    }
    out.appendSliceAssumeCapacity(items[pinned..]);
    m.items = out.items;
}

/// Finds the row that a word from the history counts for.
/// "src/menu.zig" also counts for the folder "src/".
fn rowFor(by_text: *const std.StringHashMapUnmanaged(u32), word: []const u8) ?u32 {
    if (by_text.get(std.mem.trimEnd(u8, word, slashes))) |i| return i;
    var from: usize = 0;
    while (platform.findSlash(word, from)) |slash| : (from = slash + 1) {
        if (by_text.get(word[0..slash])) |i| return i;
    }
    return null;
}

/// What all rows have in common after the typed text, or null.
/// "cat src/me" with the rows "src/menu/" and "src/menu.zig" gives "nu".
/// Rows from the history or from other places don't count, they are only guesses.
pub fn commonRest(m: *const Menu, typed: []const u8) ?[]const u8 {
    // The list was cut, so we don't see all the rows.
    if (m.items.len >= max_items) return null;
    // "." and ".." are whole words. Without this, "git add ." gets a grey "git"
    // from ".git/" and ".gitignore".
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
    return word[0] == '.' or word[0] == '~' or std.mem.indexOfScalar(u8, word, '/') != null or
        (platform.is_windows and std.mem.indexOfScalar(u8, word, '\\') != null);
}

pub fn isNodeTool(root: []const u8) bool {
    return inList(&.{ "npm", "pnpm", "yarn", "bun" }, root);
}

fn wantsFolder(root: []const u8) bool {
    if (platform.is_windows and inList(&.{ "Set-Location", "sl", "md" }, root)) return true;
    return inList(&.{ "cd", "pushd", "rmdir", "mkdir" }, root);
}

fn wantsJump(root: []const u8) bool {
    return inList(&.{ "cd", "pushd" }, root);
}

/// Tools that are nearly always followed by a file or folder name.
fn isFileTool(root: []const u8) bool {
    if (platform.is_windows and inList(&.{
        "Get-Content", "Get-ChildItem", "Remove-Item", "Copy-Item", "Move-Item", "gc", "dir", "type", "copy", "move", "del", "ii", "start", "notepad",
    }, root)) return true;
    return wantsFolder(root) or inList(&.{
        "cat",  "ls",    "ll",  "la",    "vim",  "nvim",  "vi",    "nano",   "code",    "open", "less", "more",
        "head", "tail",  "rm",  "cp",    "mv",   "touch", "chmod", "chown",  "source",  "bat",  "wc",   "diff",
        "tar",  "unzip", "zip", "file",  "stat", "du",    "tree",  "python", "python3", "node", "sh",   "bash",
        "zsh",  "ln",    "scp", "rsync", "eza",  "lsd",   "subl",  "zed",
    }, root);
}

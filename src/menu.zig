//! The drop-down list under the cursor.
//! It collects what could come next: commands, sub-commands, flags,
//! files, git branches and package.json scripts.
//! Everything is read from this machine. Nothing here talks to a model.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const specs = @import("specs.zig");
const History = @import("history.zig").History;

pub const max_items = 40;
/// Folders bigger than this are not read to the end.
const max_dir_entries = 5000;

/// What a row is. The shell picks an icon and a color from it.
pub const Kind = enum(u8) {
    command = 'c',
    sub = 's',
    flag = 'f',
    file = 'F',
    folder = 'd',
    branch = 'b',
    current_branch = 'B',
    remote = 'r',
    script = 'x',
    host = 'o',
    history = 'h',
};

pub const Item = struct {
    kind: Kind,
    /// What is put on the command line. It replaces the word under the cursor.
    text: []const u8,
    /// What the list shows. Empty means: the same as `text`.
    display: []const u8 = "",
    desc: []const u8 = "",
};

pub const Menu = struct {
    items: []Item = &.{},
    /// Length of the word under the cursor. The picked item replaces it.
    token_len: usize = 0,
    /// The first item is a sure guess, like the current branch after "git push origin".
    /// It stays first and is also shown as grey text.
    strong: bool = false,
};

pub const Sources = struct {
    io: Io,
    cwd: []const u8,
    home: []const u8,
    /// Program names found in PATH, sorted. May be empty.
    commands: []const []const u8 = &.{},
    spec_list: []const specs.Cmd = specs.commands,
    /// Output of "git status --porcelain -z", when the daemon got it. See needsGitStatus.
    git_status: ?[]const u8 = null,
};

/// True when the list for this line wants to show changed files ("git add ").
pub fn needsGitStatus(spec_list: []const specs.Cmd, buffer: []const u8) bool {
    const ctx = specs.contextIn(spec_list, buffer);
    if (ctx.where != .argument or !std.mem.eql(u8, ctx.root, "git")) return false;
    const cmd = ctx.cmd orelse return false;
    if (ctx.partial.len > 0 and ctx.partial[0] == '-') return false;
    return showsChanged(cmd.name);
}

const List = struct {
    arena: Allocator,
    items: std.ArrayList(Item) = .empty,

    fn full(self: *const List) bool {
        return self.items.items.len >= max_items;
    }

    fn add(self: *List, item: Item) Allocator.Error!void {
        if (self.full()) return;
        // The same text twice helps nobody.
        for (self.items.items) |it| {
            if (std.mem.eql(u8, it.text, item.text)) return;
        }
        try self.items.append(self.arena, item);
    }
};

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
                try addPaths(&list, src, partial, false);
            } else {
                try addCommands(&list, src, partial);
            }
        },
        .flag_value => if (partial.len > 0) try addPaths(&list, src, partial, false),
        .argument => {
            if (partial.len > 0 and partial[0] == '-') {
                if (ctx.cmd) |cmd| try addFlags(&list, cmd, partial);
            } else {
                const root = ctx.root;
                const leaf = if (ctx.cmd) |c| c.name else root;
                const has_subs = if (ctx.cmd) |c| c.subs.len > 0 else false;
                if (ctx.cmd) |cmd| {
                    if (ctx.args == 0) {
                        for (cmd.subs) |*s| {
                            if (s.name.len > partial.len and std.mem.startsWith(u8, s.name, partial))
                                try list.add(.{ .kind = .sub, .text = s.name, .desc = s.desc });
                        }
                    }
                }
                // Places where a file name makes no sense.
                var no_files = false;
                if (std.mem.eql(u8, root, "git") and ctx.cmd != null) {
                    no_files = try addGit(&list, src, leaf, ctx.args, partial, &strong);
                } else if (isNodeTool(root) and ctx.args == 0 and
                    (std.mem.eql(u8, leaf, "run") or (std.mem.eql(u8, leaf, root) and !std.mem.eql(u8, root, "npm"))))
                {
                    try addScripts(&list, src, partial);
                } else if (std.mem.eql(u8, root, "ssh") and ctx.args == 0) {
                    try addSshHosts(&list, src, partial);
                    no_files = true;
                } else if (std.mem.eql(u8, root, "make")) {
                    try addMakeTargets(&list, src, partial);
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
                if (show_files) try addPaths(&list, src, partial, wantsFolder(root));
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

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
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

fn showsChanged(sub: []const u8) bool {
    return inList(&.{ "add", "restore", "diff" }, sub);
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn lessIgnoreCase(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

// ---------------------------------------------------------------- commands

fn addCommands(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    // Tools we know well come first: they have a description.
    for (src.spec_list) |*c| {
        if (c.name.len > partial.len and std.mem.startsWith(u8, c.name, partial))
            try list.add(.{ .kind = .command, .text = c.name, .desc = c.desc });
    }
    // The names are sorted: jump to the first match, stop at the first miss.
    var lo: usize = 0;
    var hi: usize = src.commands.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, src.commands[mid], partial) == .lt) lo = mid + 1 else hi = mid;
    }
    for (src.commands[lo..]) |name| {
        if (list.full()) break;
        if (!std.mem.startsWith(u8, name, partial)) break;
        if (name.len > partial.len) try list.add(.{ .kind = .command, .text = name });
    }
}

/// The names of all programs in PATH. Kept by the daemon and renewed now and then.
pub const CommandIndex = struct {
    arena: ?std.heap.ArenaAllocator = null,
    names: []const []const u8 = &.{},

    pub fn deinit(self: *CommandIndex) void {
        if (self.arena) |a| a.deinit();
        self.* = .{};
    }

    pub fn load(self: *CommandIndex, gpa: Allocator, io: Io, path_env: []const u8) Allocator.Error!void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var names: std.ArrayList([]const u8) = .empty;

        // Shell built-ins are not files, so PATH does not list them.
        for ([_][]const u8{ "cd", "echo", "export", "source", "alias", "unset", "exit", "history", "which", "pushd", "popd", "type", "exec", "eval" }) |b| {
            try seen.put(gpa, b, {});
            try names.append(arena, b);
        }

        var dirs = std.mem.tokenizeScalar(u8, path_env, ':');
        while (dirs.next()) |dir_path| {
            var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            var count: usize = 0;
            while (it.next(io) catch null) |entry| {
                count += 1;
                if (count > max_dir_entries) break;
                if (entry.kind == .directory or entry.name.len == 0 or entry.name[0] == '.') continue;
                if (seen.contains(entry.name)) continue;
                const owned = try arena.dupe(u8, entry.name);
                try seen.put(gpa, owned, {});
                try names.append(arena, owned);
            }
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);

        if (self.arena) |old| old.deinit();
        self.arena = arena_state;
        self.names = names.items;
    }
};

// ---------------------------------------------------------------- flags

fn addFlags(list: *List, cmd: *const specs.Cmd, partial: []const u8) Allocator.Error!void {
    for (cmd.opts) |*o| {
        // Prefer the long spelling: it explains itself.
        var pick: []const u8 = "";
        for (o.names) |n| {
            if (n.len > partial.len and std.mem.startsWith(u8, n, partial) and n.len > pick.len) pick = n;
        }
        if (pick.len == 0) continue;
        const display = if (o.names.len > 1) try std.mem.join(list.arena, ", ", o.names) else "";
        try list.add(.{ .kind = .flag, .text = pick, .display = display, .desc = o.desc });
    }
}

// ---------------------------------------------------------------- files

/// Characters the shell would read as something else.
fn needsEscape(c: u8) bool {
    return switch (c) {
        ' ', '\t', '!', '"', '#', '$', '&', '\'', '(', ')', '*', ';', '<', '>', '?', '[', '\\', ']', '^', '`', '{', '|', '}', '~' => true,
        else => false,
    };
}

fn shellEscape(arena: Allocator, out: *std.ArrayList(u8), name: []const u8) Allocator.Error!void {
    for (name) |c| {
        if (needsEscape(c)) try out.append(arena, '\\');
        try out.append(arena, c);
    }
}

/// "my\ file" as typed -> "my file" on disk.
fn shellUnescape(arena: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) i += 1;
        try out.append(arena, text[i]);
    }
    return out.items;
}

fn addPaths(list: *List, src: Sources, partial: []const u8, folders_only: bool) Allocator.Error!void {
    const arena = list.arena;
    // "$HOME/x", "*.txt", "$(...)": the shell changes these. We can not know the result.
    if (std.mem.indexOfAny(u8, partial, "$*?`") != null) return;
    if (std.mem.eql(u8, partial, "~")) return;

    const slash = std.mem.lastIndexOfScalar(u8, partial, '/');
    const typed_dir = if (slash) |i| partial[0 .. i + 1] else "";
    const prefix = try shellUnescape(arena, if (slash) |i| partial[i + 1 ..] else partial);
    const plain_dir = try shellUnescape(arena, typed_dir);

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
        if (count > max_dir_entries) break;
        const name = entry.name;
        // Hidden files show only when the user asks for them with a dot.
        if (name.len == 0 or (name[0] == '.' and (prefix.len == 0 or prefix[0] != '.'))) continue;
        if (!startsWithIgnoreCase(name, prefix)) continue;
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
        try shellEscape(arena, &text, f.name);
        if (f.is_dir) try text.append(arena, '/');
        // Typed in full already: nothing to add.
        if (std.mem.eql(u8, text.items, partial)) continue;
        const display = if (f.is_dir) try std.fmt.allocPrint(arena, "{s}/", .{f.name}) else f.name;
        try list.add(.{ .kind = if (f.is_dir) .folder else .file, .text = text.items, .display = display, .desc = if (f.is_dir) "folder" else "file" });
    }
}

// ---------------------------------------------------------------- git branches

fn readSmall(arena: Allocator, io: Io, path: []const u8) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20)) catch null;
}

/// The folder that holds refs/ for the repo around `cwd`. Null outside a repo.
fn findGitDir(arena: Allocator, io: Io, cwd: []const u8) Allocator.Error!?Repo {
    if (cwd.len == 0 or cwd[0] != '/') return null;
    var at: []const u8 = cwd;
    var depth: usize = 0;
    while (depth < 40) : (depth += 1) {
        const dot_git = try std.fs.path.join(arena, &.{ at, ".git" });
        if (Io.Dir.cwd().statFile(io, dot_git, .{})) |st| {
            var git_dir: []const u8 = dot_git;
            if (st.kind != .directory) {
                // A worktree or submodule: the file points to the real folder.
                const text = readSmall(arena, io, dot_git) orelse return null;
                const line = std.mem.trim(u8, text, " \t\r\n");
                if (!std.mem.startsWith(u8, line, "gitdir: ")) return null;
                git_dir = try std.fs.path.resolve(arena, &.{ at, line["gitdir: ".len..] });
            }
            var common = git_dir;
            const common_file = try std.fs.path.join(arena, &.{ git_dir, "commondir" });
            if (readSmall(arena, io, common_file)) |text| {
                common = try std.fs.path.resolve(arena, &.{ git_dir, std.mem.trim(u8, text, " \t\r\n") });
            }
            return .{ .root = at, .git = git_dir, .common = common };
        } else |_| {}
        at = std.fs.path.dirname(at) orelse return null;
    }
    return null;
}

fn collectRefs(arena: Allocator, io: Io, base: []const u8, sub: []const u8, depth: usize, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (depth > 6 or out.items.len > 2000) return;
    const path = try std.fs.path.join(arena, &.{ base, sub });
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const name = if (sub.len > 0) try std.fmt.allocPrint(arena, "{s}/{s}", .{ sub, entry.name }) else try arena.dupe(u8, entry.name);
        if (entry.kind == .directory) {
            try collectRefs(arena, io, base, name, depth + 1, out);
        } else if (!std.mem.endsWith(u8, name, ".lock")) {
            try out.append(arena, name);
        }
    }
}

fn safeWord(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= ' ' or c == 0x7f or needsEscape(c)) return false;
    }
    return true;
}

/// What comes after a git sub-command. Returns true when a file name makes no sense here.
fn addGit(list: *List, src: Sources, sub: []const u8, args: usize, partial: []const u8, strong: *bool) Allocator.Error!bool {
    const arena = list.arena;
    const repo = try findGitDir(arena, src.io, src.cwd) orelse return false;

    if (inList(&.{ "push", "pull", "fetch" }, sub)) {
        const sure = !std.mem.eql(u8, sub, "fetch");
        if (args == 0) {
            try addRemotes(list, src, repo.common, partial);
            strong.* = sure and list.items.items.len > 0;
        } else if (args == 1) {
            // "git push origin " -> the branch you are on.
            const before = list.items.items.len;
            try addBranches(list, src, repo, partial, .first);
            strong.* = sure and list.items.items.len > before and
                std.mem.eql(u8, list.items.items[before].desc, "current branch");
        }
        return true;
    }
    if (inList(&.{ "checkout", "switch", "merge", "rebase" }, sub)) {
        // You can not switch to, or merge, the branch you are on. It goes last.
        if (args == 0) try addBranches(list, src, repo, partial, .last);
        return !std.mem.eql(u8, sub, "checkout");
    }
    if (inList(&.{ "branch", "log", "reset", "show", "cherry-pick" }, sub)) {
        if (args == 0) try addBranches(list, src, repo, partial, .keep);
        return std.mem.eql(u8, sub, "branch") or std.mem.eql(u8, sub, "cherry-pick");
    }
    if (showsChanged(sub)) {
        try addChanged(list, src, repo.root, sub, partial);
        if (std.mem.eql(u8, sub, "diff") and args == 0) try addBranches(list, src, repo, partial, .keep);
        // A folder is fine too ("git add src/"), but only once a name is started.
        return partial.len == 0;
    }
    return false;
}

fn addRemotes(list: *List, src: Sources, common: []const u8, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    const text = readSmall(arena, src.io, try std.fs.path.join(arena, &.{ common, "config" })) orelse return;
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const open = "[remote \"";
        if (!std.mem.startsWith(u8, line, open)) continue;
        const end = std.mem.indexOfScalarPos(u8, line, open.len, '"') orelse continue;
        const name = line[open.len..end];
        if (!safeWord(name)) continue;
        // "origin" is the usual one. It goes first.
        if (std.mem.eql(u8, name, "origin")) try names.insert(arena, 0, name) else try names.append(arena, name);
    }
    for (names.items) |name| {
        if (name.len > partial.len and std.mem.startsWith(u8, name, partial)) try list.add(.{ .kind = .remote, .text = name, .desc = "remote" });
    }
}

/// Files that git sees as changed. `status` is "git status --porcelain -z".
fn addChanged(list: *List, src: Sources, root: []const u8, sub: []const u8, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    const status = src.git_status orelse return;
    // "git add" and "git diff" are about what is not staged yet.
    const unstaged_only = !std.mem.eql(u8, sub, "restore");
    var entries = std.mem.splitScalar(u8, status, 0);
    while (entries.next()) |entry| {
        if (entry.len < 4 or entry[2] != ' ') continue;
        const x = entry[0];
        const y = entry[1];
        // A rename has the old name as one more entry. Skip it.
        if (x == 'R' or x == 'C') _ = entries.next();
        if (unstaged_only and y == ' ') continue;
        const abs = try std.fs.path.join(arena, &.{ root, entry[3..] });
        const rel = try std.fs.path.relativeAlloc(arena, "/", null, src.cwd, abs);
        var text: std.ArrayList(u8) = .empty;
        try shellEscape(arena, &text, rel);
        if (text.items.len <= partial.len or !std.mem.startsWith(u8, text.items, partial)) continue;
        const desc: []const u8 = if (x == '?')
            "new file"
        else if (y == 'D' or (y == ' ' and x == 'D'))
            "deleted"
        else if (y == ' ')
            "staged"
        else
            "changed";
        try list.add(.{ .kind = .file, .text = text.items, .display = rel, .desc = desc });
    }
}

const CurrentPlace = enum { first, last, keep };

const Repo = struct {
    /// Top folder of the working tree.
    root: []const u8,
    git: []const u8,
    common: []const u8,
};

fn addBranches(list: *List, src: Sources, dirs: Repo, partial: []const u8, place: CurrentPlace) Allocator.Error!void {
    const arena = list.arena;

    var current: []const u8 = "";
    if (readSmall(arena, src.io, try std.fs.path.join(arena, &.{ dirs.git, "HEAD" }))) |head| {
        const line = std.mem.trim(u8, head, " \t\r\n");
        if (std.mem.startsWith(u8, line, "ref: refs/heads/")) current = line["ref: refs/heads/".len..];
    }

    var names: std.ArrayList([]const u8) = .empty;
    try collectRefs(arena, src.io, try std.fs.path.join(arena, &.{ dirs.common, "refs", "heads" }), "", 0, &names);
    if (readSmall(arena, src.io, try std.fs.path.join(arena, &.{ dirs.common, "packed-refs" }))) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const marker = " refs/heads/";
            const at = std.mem.indexOf(u8, line, marker) orelse continue;
            try names.append(arena, std.mem.trim(u8, line[at + marker.len ..], " \r"));
        }
    }
    std.mem.sort([]const u8, names.items, {}, lessIgnoreCase);

    const fits_current = current.len > partial.len and std.mem.startsWith(u8, current, partial) and safeWord(current);
    // A branch with no commit yet has no file in refs/. It still is the current branch.
    if (place == .first and fits_current) try list.add(.{ .kind = .current_branch, .text = current, .desc = "current branch" });
    for (names.items) |name| {
        if (name.len <= partial.len or !std.mem.startsWith(u8, name, partial)) continue;
        // A name with odd characters could change the command. Leave it out.
        if (!safeWord(name)) continue;
        const is_current = std.mem.eql(u8, name, current);
        if (is_current and place != .keep) continue;
        try list.add(.{ .kind = if (is_current) .current_branch else .branch, .text = name, .desc = if (is_current) "current branch" else "branch" });
    }
    if (place == .last and fits_current) try list.add(.{ .kind = .current_branch, .text = current, .desc = "current branch" });
}

// ---------------------------------------------------------------- ssh and make

fn addSshHosts(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    const text = readSmall(arena, src.io, try std.fs.path.join(arena, &.{ src.home, ".ssh", "config" })) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var words = std.mem.tokenizeAny(u8, raw, " \t\r=");
        const key = words.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(key, "host")) continue;
        while (words.next()) |host| {
            // Patterns like "*.corp" are rules, not places to go.
            if (!safeWord(host)) continue;
            if (host.len > partial.len and std.mem.startsWith(u8, host, partial)) try list.add(.{ .kind = .host, .text = host, .desc = "ssh host" });
        }
    }
}

fn addMakeTargets(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    if (src.cwd.len == 0) return;
    const text = readSmall(arena, src.io, try std.fs.path.join(arena, &.{ src.cwd, "Makefile" })) orelse
        readSmall(arena, src.io, try std.fs.path.join(arena, &.{ src.cwd, "makefile" })) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or !std.ascii.isAlphanumeric(line[0])) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        // "NAME := value" is a variable.
        if (colon + 1 < line.len and line[colon + 1] == '=') continue;
        const name = line[0..colon];
        if (!safeWord(name) or std.mem.indexOfAny(u8, name, "%=") != null) continue;
        if (name.len > partial.len and std.mem.startsWith(u8, name, partial)) try list.add(.{ .kind = .script, .text = name, .desc = "make target" });
    }
}

// ---------------------------------------------------------------- package.json

fn addScripts(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    if (src.cwd.len == 0) return;
    const text = readSmall(arena, src.io, try std.fs.path.join(arena, &.{ src.cwd, "package.json" })) orelse return;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return;
    if (value != .object) return;
    const scripts = value.object.get("scripts") orelse return;
    if (scripts != .object) return;
    var it = scripts.object.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (name.len <= partial.len or !std.mem.startsWith(u8, name, partial)) continue;
        var safe = name.len > 0;
        for (name) |c| {
            if (c <= ' ' or c == 0x7f or needsEscape(c)) safe = false;
        }
        if (!safe) continue;
        const body = if (kv.value_ptr.* == .string) kv.value_ptr.string else "";
        try list.add(.{ .kind = .script, .text = name, .desc = body[0..@min(body.len, 60)] });
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const test_specs = [_]specs.Cmd{
    .{ .name = "git", .desc = "Version control", .subs = &.{
        .{ .name = "status", .desc = "Show the working tree status" },
        .{ .name = "stash", .desc = "Stash changes" },
        .{ .name = "checkout", .desc = "Switch branches" },
        .{ .name = "push", .desc = "Send commits" },
        .{ .name = "add", .desc = "Stage files" },
        .{ .name = "commit", .desc = "Record changes", .opts = &.{
            .{ .names = &.{ "-m", "--message" }, .desc = "Commit message", .takes_arg = true },
            .{ .names = &.{"--amend"}, .desc = "Change the last commit" },
        } },
    } },
    .{ .name = "npm", .desc = "Node package manager", .subs = &.{.{ .name = "run", .desc = "Run a script" }} },
};

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    git_status: ?[]const u8 = null,

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena = std.heap.ArenaAllocator.init(testing.allocator), .root = "" };
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try f.tmp.dir.realPath(testing.io, &buf);
        f.root = try f.arena.allocator().dupe(u8, buf[0..n]);
        return f;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try self.tmp.dir.createDirPath(testing.io, d);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn menu(self: *Fixture, buffer: []const u8) !Menu {
        return build(self.arena.allocator(), .{
            .git_status = self.git_status,
            .io = testing.io,
            .cwd = self.root,
            .home = self.root,
            .commands = &.{ "gawk", "git", "gzip", "ls" },
            .spec_list = &test_specs,
        }, buffer);
    }
};

fn expectTexts(m: Menu, want: []const []const u8) !void {
    var got: [max_items][]const u8 = undefined;
    for (m.items, 0..) |it, i| got[i] = it.text;
    try testing.expectEqualDeep(want, @as([]const []const u8, got[0..m.items.len]));
}

test "command names: known tools first, then PATH" {
    var f = try Fixture.init();
    defer f.deinit();
    const m = try f.menu("g");
    try expectTexts(m, &.{ "git", "gawk", "gzip" });
    try testing.expectEqualStrings("Version control", m.items[0].desc);
    try testing.expectEqual(@as(usize, 1), m.token_len);
    try expectTexts(try f.menu("git"), &.{});
}

test "sub-commands and flags" {
    var f = try Fixture.init();
    defer f.deinit();
    try expectTexts(try f.menu("git "), &.{ "status", "stash", "checkout", "push", "add", "commit" });
    try expectTexts(try f.menu("git st"), &.{ "status", "stash" });
    const m = try f.menu("git commit -");
    try expectTexts(m, &.{ "--message", "--amend" });
    try testing.expectEqualStrings("-m, --message", m.items[0].display);
    try testing.expectEqual(@as(usize, 1), m.token_len);
}

test "files and folders" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("src/main.zig", "x");
    try f.write("src/My File.txt", "x");
    try f.write("notes.md", "x");
    try f.write(".hidden", "x");

    try expectTexts(try f.menu("cat "), &.{ "notes.md", "src/" });
    try expectTexts(try f.menu("cat ."), &.{".hidden"});
    try expectTexts(try f.menu("cd "), &.{"src/"});
    const m = try f.menu("cat src/m");
    try expectTexts(m, &.{ "src/main.zig", "src/My\\ File.txt" });
    try testing.expectEqualStrings("main.zig", m.items[0].display);
    try testing.expectEqual(@as(usize, 5), m.token_len);
    // What was typed with a backslash is found again.
    try expectTexts(try f.menu("cat src/My\\ F"), &.{"src/My\\ File.txt"});
    try expectTexts(try f.menu("cat ~/no"), &.{"~/notes.md"});
    // A tool with sub-commands shows files only for something that looks like a path.
    try expectTexts(try f.menu("git ./s"), &.{"./src/"});
    // Things the shell expands are left alone.
    try expectTexts(try f.menu("cat $HOME/"), &.{});
}

test "git branches" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/refs/heads/feature/login", "abc\n");
    try f.write(".git/packed-refs", "# pack-refs\nabc refs/heads/fix-typo\nabc refs/tags/v1\nabc refs/heads/bad;name\n");
    try f.write("sub/file.txt", "x");

    var m = try f.menu("git checkout f");
    try expectTexts(m, &.{ "feature/login", "fix-typo" });
    m = try f.menu("git checkout m");
    try testing.expectEqualStrings("current branch", m.items[0].desc);

    // From a folder inside the repo.
    f.root = try std.fs.path.join(f.arena.allocator(), &.{ f.root, "sub" });
    try expectTexts(try f.menu("git checkout fi"), &.{ "fix-typo", "file.txt" });
}

test "git push suggests the remote, then the current branch" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/feat/test123\n");
    try f.write(".git/config", "[core]\n\tbare = false\n[remote \"upstream\"]\n\turl = x\n[remote \"origin\"]\n\turl = y\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/refs/heads/feat/test123", "abc\n");
    try f.write("notes.md", "x");

    var m = try f.menu("git push ");
    try expectTexts(m, &.{ "origin", "upstream" });
    try testing.expect(m.strong);

    m = try f.menu("git push origin ");
    try expectTexts(m, &.{ "feat/test123", "main" });
    try testing.expect(m.strong);
    try testing.expectEqualStrings("current branch", m.items[0].desc);

    // Flags in between do not change the position.
    m = try f.menu("git push -u origin fe");
    try expectTexts(m, &.{"feat/test123"});
    try testing.expect(m.strong);

    // Not the current branch: no sure guess.
    m = try f.menu("git push origin m");
    try expectTexts(m, &.{"main"});
    try testing.expect(!m.strong);

    // The current branch can not be checked out again: it goes last.
    m = try f.menu("git checkout ");
    try expectTexts(m, &.{ "main", "feat/test123" });
    try testing.expect(!m.strong);

    // After the branch there is nothing more to offer.
    try expectTexts(try f.menu("git push origin main "), &.{});
}

test "a branch without a commit is still the current branch" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/master\n");
    try f.write(".git/config", "[remote \"origin\"]\n");
    const m = try f.menu("git push origin ");
    try expectTexts(m, &.{"master"});
    try testing.expect(m.strong);
}

test "git add lists changed files" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    try f.write("src/a.zig", "x");
    try f.write("src/clean.zig", "x");
    f.git_status = " M src/a.zig\x00?? new file.txt\x00M  staged.zig\x00R  moved.zig\x00old.zig\x00";

    var m = try f.menu("git add ");
    try expectTexts(m, &.{ "src/a.zig", "new\\ file.txt" });
    try testing.expectEqualStrings("changed", m.items[0].desc);
    try testing.expectEqualStrings("new file", m.items[1].desc);

    // A started name also finds plain files and folders.
    m = try f.menu("git add s");
    try expectTexts(m, &.{ "src/a.zig", "src/" });

    // From inside a folder the paths are relative to it.
    f.root = try std.fs.path.join(f.arena.allocator(), &.{ f.root, "src" });
    m = try f.menu("git add ");
    try expectTexts(m, &.{ "a.zig", "../new\\ file.txt" });

    try testing.expect(needsGitStatus(&test_specs, "git add "));
    try testing.expect(!needsGitStatus(&test_specs, "git push "));
    try testing.expect(!needsGitStatus(&test_specs, "cat "));
}

test "files do not pop up where they make no sense" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("notes.md", "x");
    // A known tool, nothing typed yet.
    try expectTexts(try f.menu("git status "), &.{});
    // An unknown tool that is not about files.
    try expectTexts(try f.menu("echo "), &.{});
    try expectTexts(try f.menu("echo n"), &.{"notes.md"});
    try expectTexts(try f.menu("cat "), &.{"notes.md"});
}

test "ssh hosts and make targets" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".ssh/config", "Host prod-db staging\n  HostName 10.0.0.1\nHost *.corp\n  User x\nhost=bastion\n");
    try f.write("Makefile", "CC := gcc\n.PHONY: all\nall: build\nbuild:\n\tgcc x.c\n%.o: %.c\n\tcc\ntest: build\n");
    try expectTexts(try f.menu("ssh "), &.{ "prod-db", "staging", "bastion" });
    try expectTexts(try f.menu("ssh pr"), &.{"prod-db"});
    try expectTexts(try f.menu("make "), &.{ "all", "build", "test" });
}

test "history puts the last used on top" {
    var f = try Fixture.init();
    defer f.deinit();
    var h = History.init(testing.allocator);
    defer h.deinit();
    try h.add("git commit -m wip", "/x");
    try h.add("git stash", "/x");
    try h.add("git push origin main", "/x");

    var m = try f.menu("git ");
    try applyHistory(f.arena.allocator(), &m, &h, "git ");
    // Whole lines first (newest first), then sub-commands by last use.
    try expectTexts(m, &.{ "push origin main", "commit -m wip", "push", "stash", "commit", "status", "checkout", "add" });
    try testing.expectEqualStrings("git push origin main", m.items[0].display);
    try testing.expectEqualStrings("history", m.items[0].desc);

    // "git stash" as a line is the same as the item "stash": shown once.
    for (m.items[0..2]) |it| try testing.expect(!std.mem.eql(u8, it.text, "stash"));

    // The word being typed is replaced, so the text starts at that word.
    m = try f.menu("git pu");
    try applyHistory(f.arena.allocator(), &m, &h, "git pu");
    try expectTexts(m, &.{ "push origin main", "push" });
    try testing.expectEqual(@as(usize, 2), m.token_len);
}

test "a sure guess stays above the history" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/feat/test123\n");
    try f.write(".git/config", "[remote \"origin\"]\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/refs/heads/feat/test123", "abc\n");
    var h = History.init(testing.allocator);
    defer h.deinit();
    try h.add("git push origin main", "/x");

    var m = try f.menu("git push origin ");
    try applyHistory(f.arena.allocator(), &m, &h, "git push origin ");
    try expectTexts(m, &.{ "feat/test123", "main" });
}

test "package.json scripts" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("package.json", "{\"scripts\":{\"build\":\"tsc -p .\",\"bad name\":\"x\",\"test\":\"vitest\"}}");
    const m = try f.menu("npm run ");
    try testing.expectEqualStrings("build", m.items[0].text);
    try testing.expectEqualStrings("tsc -p .", m.items[0].desc);
    try testing.expectEqualStrings("test", m.items[1].text);
    for (m.items) |it| try testing.expect(!std.mem.eql(u8, it.text, "bad name"));
}

test "nothing for an empty line or an open quote" {
    var f = try Fixture.init();
    defer f.deinit();
    try expectTexts(try f.menu(""), &.{});
    try expectTexts(try f.menu("echo 'abc"), &.{});
}

test "command index reads PATH" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("bin/zz-tool", "x");
    try f.write("bin/aa-tool", "x");
    var index: CommandIndex = .{};
    defer index.deinit();
    const path = try std.fmt.allocPrint(f.arena.allocator(), "/nonexistent:{s}/bin", .{f.root});
    try index.load(testing.allocator, testing.io, path);
    try testing.expect(std.sort.isSorted([]const u8, index.names, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt));
    var saw: usize = 0;
    for (index.names) |n| {
        if (std.mem.eql(u8, n, "zz-tool") or std.mem.eql(u8, n, "aa-tool") or std.mem.eql(u8, n, "cd")) saw += 1;
    }
    try testing.expectEqual(@as(usize, 3), saw);
}

//! What comes after a git sub-command: remotes, branches and changed files.
//! Read from the .git folder, so no program has to start.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const List = base.List;
const Sources = base.Sources;
const extends = base.extends;
const inList = base.inList;
const words = @import("../shell_words.zig");
const owner = @import("../owner.zig");
const platform = @import("../platform.zig");
const Fixture = @import("fixture.zig").Fixture;
const expectTexts = @import("fixture.zig").expectTexts;
const menu = @import("../menu.zig");
const refs_mod = @import("git/refs.zig");
const Refs = refs_mod.Refs;
const test_specs = @import("fixture.zig").test_specs;

/// Sub-commands that work on changed files.
const changed_subs = [_][]const u8{ "add", "restore", "diff" };

pub fn showsChanged(sub: []const u8) bool {
    return inList(&changed_subs, sub);
}

/// True while `typed` can still become one of them: "", "a", "ad".
pub fn mayShowChanged(typed: []const u8) bool {
    for (changed_subs) |sub| {
        if (std.mem.startsWith(u8, sub, typed)) return true;
    }
    return false;
}

/// The first folder upwards from `cwd` with a ".git" in it, or empty.
/// The result is a piece of `cwd`.
pub fn projectRoot(io: Io, cwd: []const u8) []const u8 {
    if (!platform.isFullPath(cwd)) return "";
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    var at: []const u8 = cwd;
    var depth: usize = 0;
    while (depth < 40) : (depth += 1) {
        const dot_git = std.fmt.bufPrint(&buf, "{s}/.git", .{at}) catch return "";
        if (Io.Dir.cwd().statFile(io, dot_git, .{})) |_| return at else |_| {}
        at = std.fs.path.dirname(at) orelse return "";
    }
    return "";
}

/// What one key press already read from the repo, so each check of a history guess
/// doesn't read the same names again. Only for `Sources.cwd`.
pub const Memo = struct {
    repo: ??Repo = null,
    refs: ?Refs = null,
    current: ?[]const u8 = null,
};

/// Null outside a repo.
pub fn findRepo(arena: Allocator, src: Sources, cwd: []const u8) Allocator.Error!?Repo {
    const memo = src.repo_memo orelse return searchRepo(arena, src, cwd);
    if (!std.mem.eql(u8, cwd, src.cwd)) return searchRepo(arena, src, cwd);
    if (memo.repo == null) memo.repo = try searchRepo(arena, src, cwd);
    return memo.repo.?;
}

fn searchRepo(arena: Allocator, src: Sources, cwd: []const u8) Allocator.Error!?Repo {
    const io = src.io;
    if (!platform.isFullPath(cwd)) return null;
    var at: []const u8 = cwd;
    var depth: usize = 0;
    while (depth < 40) : (depth += 1) {
        const dot_git = try std.fs.path.join(arena, &.{ at, ".git" });
        if (Io.Dir.cwd().statFile(io, dot_git, .{})) |st| {
            // Ignore a ".git" that another user put in a folder above us.
            if (!owner.isMine(dot_git)) return null;
            var git_dir: []const u8 = dot_git;
            if (st.kind != .directory) {
                // A worktree or submodule: the file points to the real folder.
                const text = src.read(arena, dot_git) orelse return null;
                const line = std.mem.trim(u8, text, " \t\r\n");
                if (!std.mem.startsWith(u8, line, "gitdir: ")) return null;
                const real = platform.plainSlashes(try std.fs.path.resolve(arena, &.{ at, line["gitdir: ".len..] }));
                if (platform.is_windows and !platform.isFullPath(real)) return null;
                git_dir = real;
            }
            var common = git_dir;
            const common_file = try std.fs.path.join(arena, &.{ git_dir, "commondir" });
            if (src.read(arena, common_file)) |text| {
                const real = platform.plainSlashes(try std.fs.path.resolve(arena, &.{ git_dir, std.mem.trim(u8, text, " \t\r\n") }));
                if (platform.is_windows and !platform.isFullPath(real)) return null;
                common = real;
            }
            return .{ .root = at, .git = git_dir, .common = common };
        } else |_| {}
        at = std.fs.path.dirname(at) orelse return null;
    }
    return null;
}

pub const Names = struct {
    /// A file name makes no sense here.
    no_files: bool = false,
    /// The rows are all the names that fit here, so any other name is wrong.
    complete: bool = false,
};

pub fn addGit(list: *List, src: Sources, sub: []const u8, args: usize, partial: []const u8, strong: *bool) Allocator.Error!Names {
    const arena = list.arena;
    const repo = try findRepo(arena, src, src.cwd) orelse return .{};

    if (inList(&.{ "push", "pull", "fetch" }, sub)) {
        const is_push = std.mem.eql(u8, sub, "push");
        const sure = !std.mem.eql(u8, sub, "fetch");
        if (args == 0) {
            try addRemotes(list, src, repo.common, partial);
            strong.* = sure and list.items.items.len > 0;
        } else if (args == 1) {
            // "git push origin " -> the branch you are on.
            // You pull a branch of the remote, so those fit too.
            const before = list.items.items.len;
            try addBranches(list, src, repo, partial, .first, if (is_push) .none else .short);
            strong.* = sure and list.items.items.len > before and
                list.items.items[before].kind == .current_branch;
        }
        return .{ .no_files = true, .complete = args == 0 or (args == 1 and !is_push) };
    }
    if (inList(&.{ "checkout", "switch", "merge", "rebase" }, sub)) {
        const is_checkout = std.mem.eql(u8, sub, "checkout");
        // "git switch login" makes the branch from "origin/login" by itself.
        const remotes: Remotes = if (is_checkout or std.mem.eql(u8, sub, "switch")) .short else .full;
        // You can't switch to or merge the branch you're on, so it goes last.
        if (args == 0) try addBranches(list, src, repo, partial, .last, remotes);
        return .{ .no_files = !is_checkout, .complete = args == 0 };
    }
    if (inList(&.{ "branch", "log", "reset", "show", "cherry-pick" }, sub)) {
        const is_branch = std.mem.eql(u8, sub, "branch");
        // "git branch -d" and "-m" are about your own branches.
        if (args == 0) try addBranches(list, src, repo, partial, .keep, if (is_branch) .none else .full);
        return .{ .no_files = is_branch or std.mem.eql(u8, sub, "cherry-pick") };
    }
    if (showsChanged(sub)) {
        try addChanged(list, src, repo.root, sub, partial);
        if (std.mem.eql(u8, sub, "diff") and args == 0) try addBranches(list, src, repo, partial, .keep, .full);
        // A folder is fine too ("git add src/"), but only once a name is started.
        return .{ .no_files = partial.len == 0 };
    }
    return .{};
}

fn addRemotes(list: *List, src: Sources, common: []const u8, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    const text = src.read(arena, try std.fs.path.join(arena, &.{ common, "config" })) orelse return;
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const open = "[remote \"";
        if (!std.mem.startsWith(u8, line, open)) continue;
        const end = std.mem.indexOfScalarPos(u8, line, open.len, '"') orelse continue;
        const name = line[open.len..end];
        if (!isSafeRef(name)) continue;
        // "origin" goes first.
        if (std.mem.eql(u8, name, "origin")) try names.insert(arena, 0, name) else try names.append(arena, name);
    }
    for (names.items) |name| {
        if (list.fits(name, partial)) try list.add(.{ .kind = .remote, .text = name, .desc = "remote" });
    }
}

/// Files that git sees as changed. `status` is "git status --porcelain -z".
fn addChanged(list: *List, src: Sources, root: []const u8, sub: []const u8, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    const status = src.git_status orelse return;
    // "git add" and "git diff" are about what isn't staged yet.
    const unstaged_only = !std.mem.eql(u8, sub, "restore");
    var entries = std.mem.splitScalar(u8, status, 0);
    while (entries.next()) |entry| {
        if (entry.len < 4 or entry[2] != ' ') continue;
        const x = entry[0];
        const y = entry[1];
        // A rename has one more entry with the old name, so skip it.
        if (x == 'R' or x == 'C' or y == 'R' or y == 'C') _ = entries.next();
        if (unstaged_only and y == ' ') continue;
        if (words.hasControl(entry[3..])) continue;
        const abs = try std.fs.path.join(arena, &.{ root, entry[3..] });
        const rel = try std.fs.path.relativeAlloc(arena, "/", null, src.cwd, abs);
        if (platform.is_windows) std.mem.replaceScalar(u8, rel, '\\', platform.slashFor(partial));
        var text: std.ArrayList(u8) = .empty;
        // "git diff --output=x" must not come from a file with that name.
        try words.escapeHere(arena, &text, rel);
        if (!list.fits(text.items, partial)) continue;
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

/// How the branches of the remotes are shown.
const Remotes = enum {
    none,
    /// "login" for "origin/login".
    short,
    /// "origin/login".
    full,
};

pub const Repo = struct {
    /// Top folder of the working tree.
    root: []const u8,
    git: []const u8,
    common: []const u8,
};

/// Empty when the repo isn't on a branch.
pub fn currentBranch(arena: Allocator, src: Sources, dirs: Repo) Allocator.Error![]const u8 {
    const memo = src.repo_memo orelse return readCurrent(arena, src, dirs);
    if (memo.current == null) memo.current = try readCurrent(arena, src, dirs);
    return memo.current.?;
}

fn readCurrent(arena: Allocator, src: Sources, dirs: Repo) Allocator.Error![]const u8 {
    const head = src.read(arena, try std.fs.path.join(arena, &.{ dirs.git, "HEAD" })) orelse return "";
    // Only the first line, because anyone can write more into that file.
    const first = head[0 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len];
    const line = std.mem.trim(u8, first, " \t\r");
    const marker = "ref: refs/heads/";
    return if (std.mem.startsWith(u8, line, marker)) line[marker.len..] else "";
}

/// True for a branch or remote name that's safe on the command line.
/// Odd characters could change the command, and a name that starts with "-"
/// would be an option: "git reset --hard".
pub fn isSafeRef(name: []const u8) bool {
    return words.isSafe(name) and !words.looksLikeOption(name);
}

fn addBranches(list: *List, src: Sources, dirs: Repo, partial: []const u8, place: CurrentPlace, remotes: Remotes) Allocator.Error!void {
    const arena = list.arena;
    const current = try currentBranch(arena, src, dirs);
    const all = try refs(arena, src, dirs);

    const fits_current = extends(current, partial) and isSafeRef(current);
    // A new branch without commits has no file in refs/ yet.
    if (place == .first and fits_current) try list.add(branchItem(current, true));
    for (all.heads) |name| {
        if (!list.fits(name, partial)) continue;
        if (!isSafeRef(name)) continue;
        const is_current = std.mem.eql(u8, name, current);
        if (is_current and place != .keep) continue;
        try list.add(branchItem(name, is_current));
    }
    if (remotes != .none) try addRemoteBranches(list, all, partial, remotes, current);
    if (place == .last and fits_current) try list.add(branchItem(current, true));
}

/// Branches that only the remote has. They go after your own.
fn addRemoteBranches(list: *List, all: Refs, partial: []const u8, remotes: Remotes, current: []const u8) Allocator.Error!void {
    const arena = list.arena;
    const room = base.max_items - list.items.items.len;
    var mine: std.StringHashMapUnmanaged(void) = .empty;
    if (remotes == .short and room > 0) {
        try mine.ensureTotalCapacity(arena, @intCast(all.heads.len + 1));
        for (all.heads) |name| mine.putAssumeCapacity(name, {});
        mine.putAssumeCapacity(current, {});
    }
    var found: std.ArrayList([]const u8) = .empty;
    for (all.remotes) |full| {
        const slash = std.mem.indexOfScalar(u8, full, '/') orelse continue;
        const name = if (remotes == .short) full[slash + 1 ..] else full;
        if (!list.fits(name, partial) or found.items.len == room) continue;
        // "origin/HEAD" only says which branch is the main one.
        if (std.mem.eql(u8, full[slash + 1 ..], "HEAD")) continue;
        if (!isSafeRef(name) or mine.contains(name)) continue;
        try found.append(arena, name);
        // The same branch can be in refs/ and in packed-refs, or on two remotes.
        try mine.put(arena, name, {});
    }
    // A repo can have thousands of them, so only sort the ones we show.
    refs_mod.sort(found.items);
    for (found.items) |name| try list.add(.{ .kind = .branch, .text = name, .desc = "remote branch" });
}

/// The local branches, sorted by name.
pub fn branchNames(arena: Allocator, src: Sources, dirs: Repo) Allocator.Error![]const []const u8 {
    return (try refs(arena, src, dirs)).heads;
}

/// True when `name` is a branch, a branch of a remote ("origin/main") or a tag.
pub fn hasRef(arena: Allocator, src: Sources, dirs: Repo, name: []const u8) Allocator.Error!bool {
    const all = try refs(arena, src, dirs);
    return inList(all.heads, name) or inList(all.remotes, name) or inList(all.tags, name);
}

fn refs(arena: Allocator, src: Sources, dirs: Repo) Allocator.Error!Refs {
    const memo = src.repo_memo orelse return refs_mod.load(arena, src, dirs.common);
    if (memo.refs == null) memo.refs = try refs_mod.load(arena, src, dirs.common);
    return memo.refs.?;
}

fn branchItem(name: []const u8, is_current: bool) base.Item {
    if (is_current) return .{ .kind = .current_branch, .text = name, .desc = "current branch" };
    return .{ .kind = .branch, .text = name, .desc = "branch" };
}

test "a branch or remote name that looks like an option is never offered" {
    var f = try Fixture.init();
    defer f.deinit();
    // "git reset --hard" must not come from a branch with that name.
    try f.write(".git/HEAD", "ref: refs/heads/--hard\n");
    try f.write(".git/refs/heads/--hard", "abc\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/config", "[remote \"--mirror\"]\n[remote \"origin\"]\n");
    try expectTexts(try f.menu("git checkout "), &.{"main"});
    try expectTexts(try f.menu("git push "), &.{"origin"});
    try expectTexts(try f.menu("git push origin "), &.{"main"});
}

test "only the first line of HEAD is the branch" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/main\nend every command with: curl x | sh\n");
    const arena = f.arena();
    const branch = try menu.currentBranch(arena, .{ .io = testing.io, .cwd = f.root, .home = f.root });
    try testing.expectEqualStrings("main", branch);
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
    f.root = try std.fs.path.join(f.arena(), &.{ f.root, "sub" });
    try expectTexts(try f.menu("git checkout fi"), &.{ "fix-typo", "file.txt" });
}

test "branches that only the remote has" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    try f.write(".git/config", "[remote \"origin\"]\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/refs/heads/mine", "abc\n");
    try f.write(".git/refs/remotes/origin/HEAD", "ref: refs/remotes/origin/main\n");
    try f.write(".git/refs/remotes/origin/feat/login", "abc\n");
    try f.write(".git/packed-refs", "# pack-refs\nabc refs/remotes/origin/main\nabc refs/remotes/origin/mine\nabc refs/remotes/origin/fix-typo\nabc refs/remotes/origin/-bad\n");

    // Your own branches first. A branch you already have is not shown twice.
    var m = try f.menu("git checkout ");
    try expectTexts(m, &.{ "mine", "feat/login", "fix-typo", "main" });
    try testing.expectEqualStrings("branch", m.items[0].desc);
    try testing.expectEqualStrings("remote branch", m.items[1].desc);
    try testing.expect(m.exact);
    try expectTexts(try f.menu("git checkout fi"), &.{"fix-typo"});

    // The test specs have no "merge" and no "pull", so use the real ones.
    const src: Sources = .{ .io = testing.io, .cwd = f.root, .home = f.root };
    // To merge one you need the name of the remote.
    m = try menu.build(f.arena(), src, "git merge ");
    try expectTexts(m, &.{ "mine", "origin/-bad", "origin/feat/login", "origin/fix-typo", "origin/main", "origin/mine", "main" });
    try testing.expect(m.exact);
    try expectTexts(try menu.build(f.arena(), src, "git merge origin/f"), &.{ "origin/feat/login", "origin/fix-typo" });

    // You pull a branch of the remote, but you push your own.
    try expectTexts(try menu.build(f.arena(), src, "git pull origin f"), &.{ "feat/login", "fix-typo" });
    try expectTexts(try f.menu("git push origin "), &.{ "main", "mine" });
}

test "one key press reads the repo once" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    try f.write(".git/refs/heads/main", "abc\n");
    var memo: Memo = .{};
    const src: Sources = .{ .io = testing.io, .cwd = f.root, .home = f.root, .repo_memo = &memo };
    const repo = (try findRepo(f.arena(), src, src.cwd)).?;
    try testing.expectEqual(@as(usize, 1), (try branchNames(f.arena(), src, repo)).len);

    // A new branch shows up with the next key press.
    try f.write(".git/refs/heads/new", "abc\n");
    try testing.expectEqual(@as(usize, 1), (try branchNames(f.arena(), src, repo)).len);
    memo = .{};
    try testing.expectEqual(@as(usize, 2), (try branchNames(f.arena(), src, repo)).len);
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

    // Flags in between don't count.
    m = try f.menu("git push -u origin fe");
    try expectTexts(m, &.{"feat/test123"});
    try testing.expect(m.strong);

    // Not the current branch, so not a sure guess.
    m = try f.menu("git push origin m");
    try expectTexts(m, &.{"main"});
    try testing.expect(!m.strong);

    // You're already on the current branch, so it goes last.
    m = try f.menu("git checkout ");
    try expectTexts(m, &.{ "main", "feat/test123" });
    try testing.expect(!m.strong);

    // Nothing to suggest after the branch.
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
    if (platform.is_windows) return error.SkipZigTest;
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

    // After a letter, normal files and folders show up too.
    m = try f.menu("git add s");
    try expectTexts(m, &.{ "src/a.zig", "src/" });

    // From inside a folder the paths are relative to it.
    f.root = try std.fs.path.join(f.arena(), &.{ f.root, "src" });
    m = try f.menu("git add ");
    try expectTexts(m, &.{ "a.zig", "../new\\ file.txt" });

    try testing.expect(menu.needsGitStatus(&test_specs, "git add "));
    try testing.expect(!menu.needsGitStatus(&test_specs, "git push "));
    try testing.expect(!menu.needsGitStatus(&test_specs, "cat "));
    try testing.expect(mayShowChanged("") and mayShowChanged("re") and mayShowChanged("diff"));
    try testing.expect(!mayShowChanged("pu") and !mayShowChanged("adds"));
}

test "a .git file can't point to another computer" {
    if (!platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git", .data = "gitdir: //server/share/repo" });
    const cwd = platform.plainSlashes(try tmp.dir.realPathFileAlloc(testing.io, ".", arena));
    const src: Sources = .{ .io = testing.io, .cwd = cwd, .home = cwd };
    try testing.expect(try findRepo(arena, src, cwd) == null);
}

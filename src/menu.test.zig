const std = @import("std");
const testing = std.testing;
const platform = @import("platform.zig");
const menu = @import("menu.zig");
const max_items = menu.max_items;
const build = menu.build;
const applyHistory = menu.applyHistory;
const addUrls = menu.addUrls;
const commonRest = menu.commonRest;
const Kind = menu.Kind;
const specs = @import("specs.zig");
const needsGitStatus = menu.needsGitStatus;
const Menu = menu.Menu;
const Io = std.Io;
const History = @import("history.zig").History;
const CommandIndex = menu.CommandIndex;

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
    .{ .name = "bun", .desc = "JavaScript runtime", .subs = &.{ .{ .name = "run", .desc = "Run a script" }, .{ .name = "install", .desc = "Install packages" } } },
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
        f.root = try f.arena.allocator().dupe(u8, platform.plainSlashes(buf[0..n]));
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
    // The paths in this test are Unix ones. See windows.test.zig.
    if (platform.is_windows) return error.SkipZigTest;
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
    // A name typed with a backslash still matches.
    try expectTexts(try f.menu("cat src/My\\ F"), &.{"src/My\\ File.txt"});
    try expectTexts(try f.menu("cat ~/no"), &.{"~/notes.md"});
    // Tools with sub-commands only show files for something that looks like a path.
    try expectTexts(try f.menu("git ./s"), &.{"./src/"});
    // No rows for text the shell expands.
    try expectTexts(try f.menu("cat $HOME/"), &.{});
}

test "a file name with a newline is never offered" {
    // The paths in this test are Unix ones. See windows.test.zig.
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    // Accepting such a row would put a second command on the line.
    try f.write("evil\nrm -rf x", "x");
    try f.write("tab\there", "x");
    try f.write("fine.txt", "x");
    try expectTexts(try f.menu("cat "), &.{"fine.txt"});

    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    f.git_status = "?? evil\nrm -rf x\x00?? fine.txt\x00";
    try expectTexts(try f.menu("git add "), &.{"fine.txt"});
}

test "a file name that looks like an option is offered as a file" {
    // The paths in this test are Unix ones. See windows.test.zig.
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    // Without "./", rm would read "-rf" as an option, and vim would run "+cmd".
    try f.write("-rf", "x");
    try f.write("+cmd", "x");
    // zsh would turn "=ls" into the path of the ls program.
    try f.write("=ls", "x");
    try f.write("fine.txt", "x");
    try expectTexts(try f.menu("cat "), &.{ "./+cmd", "./-rf", "\\=ls", "fine.txt" });

    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    f.git_status = "?? --output=notes.md\x00?? fine.txt\x00";
    try expectTexts(try f.menu("git add "), &.{ "./--output=notes.md", "fine.txt" });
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
    const arena = f.arena.allocator();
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
    // The paths in this test are Unix ones. See windows.test.zig.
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
    // An unknown tool that isn't about files.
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
    _ = try h.record(.{ .cmd = "git commit -m wip", .cwd = "/x" });
    _ = try h.record(.{ .cmd = "git stash", .cwd = "/x" });
    _ = try h.record(.{ .cmd = "git push origin main", .cwd = "/x" });

    var m = try f.menu("git ");
    try applyHistory(f.arena.allocator(), &m, &h, "git ", .{});
    // Whole lines first (newest first), then sub-commands by last use.
    try expectTexts(m, &.{ "push origin main", "commit -m wip", "push", "stash", "commit", "status", "checkout", "add" });
    try testing.expectEqualStrings("git push origin main", m.items[0].display);
    try testing.expectEqualStrings("history", m.items[0].desc);

    // "git stash" from the history and the row "stash" are the same, so only show one.
    for (m.items[0..2]) |it| try testing.expect(!std.mem.eql(u8, it.text, "stash"));

    // The word being typed is replaced, so the text starts at that word.
    m = try f.menu("git pu");
    try applyHistory(f.arena.allocator(), &m, &h, "git pu", .{});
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
    _ = try h.record(.{ .cmd = "git push origin main", .cwd = "/x" });

    var m = try f.menu("git push origin ");
    try applyHistory(f.arena.allocator(), &m, &h, "git push origin ", .{});
    try expectTexts(m, &.{ "feat/test123", "main" });
}

test "words typed before become rows" {
    var f = try Fixture.init();
    defer f.deinit();
    var h = History.init(testing.allocator);
    defer h.deinit();
    for ([_][]const u8{ "mytool alpha --fast", "mytool alpha --slow", "mytool beta", "mytool a;b", "mytool a;b" }) |cmd| {
        _ = try h.record(.{ .cmd = cmd, .cwd = "/x" });
    }

    // There's no spec for "mytool", so the rows come from the history.
    var m = try f.menu("mytool ");
    try testing.expect(m.open);
    try applyHistory(f.arena.allocator(), &m, &h, "mytool ", .{});
    var learned: usize = 0;
    for (m.items) |it| {
        if (it.kind != .learned) continue;
        learned += 1;
        // "beta" was only typed once, so it can be a typo.
        // "a;b" would change the command, so it's never a row.
        try testing.expectEqualStrings("alpha", it.text);
    }
    try testing.expectEqual(@as(usize, 1), learned);
}

test "a URL gets its next part from the history" {
    var f = try Fixture.init();
    defer f.deinit();
    var h = History.init(testing.allocator);
    defer h.deinit();
    for ([_][]const u8{
        "curl https://api.example.com/v1/users/42",
        "curl -s https://api.example.com/v1/orders",
        "open https://docs.example.com/guide",
        "curl https://api.example.com/v1/users/42",
    }) |cmd| _ = try h.record(.{ .cmd = cmd, .cwd = "/x" });
    const arena = f.arena.allocator();

    // It works after any tool, and the host used most is first.
    var m = try f.menu("mytool https://");
    try testing.expectEqualStrings("https://", m.url);
    try addUrls(arena, &m, &h, .{});
    try expectTexts(m, &.{ "https://api.example.com/", "https://docs.example.com/" });
    try testing.expectEqual(Kind.host, m.items[0].kind);
    try testing.expect(commonRest(&m, "https://") == null);

    // One row left, so it is also the grey text.
    m = try f.menu("curl -s https://api.");
    try addUrls(arena, &m, &h, .{});
    try expectTexts(m, &.{"https://api.example.com/"});
    try testing.expectEqualStrings("example.com/", commonRest(&m, "https://api.").?);

    // Then one folder at a time. The menu shows only the new part.
    m = try f.menu("curl https://api.example.com/v1/");
    try addUrls(arena, &m, &h, .{});
    try expectTexts(m, &.{ "https://api.example.com/v1/users/", "https://api.example.com/v1/orders" });
    try testing.expectEqualStrings("users/", m.items[0].display);
    try testing.expectEqual(Kind.folder, m.items[0].kind);
    try testing.expectEqualStrings("orders", m.items[1].display);
    try testing.expectEqual(Kind.file, m.items[1].kind);

    // "http" alone can be a file, a branch or "httpd", so no URL yet.
    try f.write("http-notes.txt", "");
    m = try f.menu("cat http");
    try testing.expectEqualStrings("", m.url);
    try expectTexts(m, &.{"http-notes.txt"});
    // With the ":" it is one.
    m = try f.menu("cat https:");
    try addUrls(arena, &m, &h, .{});
    try expectTexts(m, &.{ "https://api.example.com/", "https://docs.example.com/" });

    // Not a URL.
    try testing.expectEqualStrings("", (try f.menu("cat ht")).url);
    try testing.expectEqualStrings("", (try f.menu("cat httpd.conf")).url);
    try testing.expectEqualStrings("", (try f.menu("https://")).url);
}

test "no rows from the history where the names come from the project" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/refs/heads/dev", "abc\n");
    var h = History.init(testing.allocator);
    defer h.deinit();
    // A branch of another repo.
    for (0..3) |_| _ = try h.record(.{ .cmd = "git checkout elsewhere", .cwd = "/x" });

    var m = try f.menu("git checkout ");
    try testing.expect(!m.open);
    try testing.expect(m.exact);
    try applyHistory(f.arena.allocator(), &m, &h, "git checkout ", .{});
    for (m.items) |it| try testing.expect(it.kind != .learned);
}

/// Fails every line with "gone" in it.
fn noGone(_: *anyopaque, line: []const u8) bool {
    return std.mem.indexOf(u8, line, "gone") == null;
}

test "a line that can not work here is not a row" {
    // The paths in this test are Unix ones. See windows.test.zig.
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("src/main.zig", "x");
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try h.record(.{ .cmd = "cd gone/deep", .cwd = "/x" });
    _ = try h.record(.{ .cmd = "cd src/menu", .cwd = "/x" });

    var unused: u8 = 0;
    var m = try f.menu("cd ");
    try applyHistory(f.arena.allocator(), &m, &h, "cd ", .{ .check = .{ .ctx = &unused, .func = noGone } });
    try expectTexts(m, &.{ "src/menu", "src/" });
}

test "cd offers folders from somewhere else" {
    // The paths in this test are Unix ones. See windows.test.zig.
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("work-here/x", "x");
    try f.write("far/work-a/x", "x");
    try f.write("far/my work/x", "x");
    const arena = f.arena.allocator();

    // Needs two letters, and only works for "cd".
    try testing.expectEqualStrings("", (try f.menu("cd w")).jump);
    try testing.expectEqualStrings("", (try f.menu("cat wo")).jump);
    try testing.expectEqualStrings("", (try f.menu("cd ./wo")).jump);
    var m = try f.menu("cd wo");
    try testing.expectEqualStrings("wo", m.jump);

    const src: menu.Sources = .{ .io = testing.io, .cwd = f.root, .home = f.root };
    try menu.addJumps(arena, &m, src, &.{
        .{ .path = try std.fs.path.join(arena, &.{ f.root, "far", "work-a" }), .w = 3 },
        .{ .path = try std.fs.path.join(arena, &.{ f.root, "far", "my work" }), .w = 2 },
        // Doesn't exist any more.
        .{ .path = try std.fs.path.join(arena, &.{ f.root, "far", "work-gone" }), .w = 2 },
        // The current folder.
        .{ .path = f.root, .w = 1 },
        // Already a row, because it's in the current folder.
        .{ .path = try std.fs.path.join(arena, &.{ f.root, "work-here" }), .w = 1 },
    });
    try expectTexts(m, &.{ "work-here/", "~/far/work-a/", "~/far/my\\ work/" });
    try testing.expectEqual(menu.Kind.jump, m.items[1].kind);
    try testing.expectEqualStrings("work-a/", m.items[1].display);
    try testing.expectEqualStrings("~/far", m.items[1].desc);
}

test "the part all rows share" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("README.md", "x");
    try f.write("notes.md", "x");
    try f.write("notes.txt", "x");

    var m = try f.menu("cat REA");
    try testing.expectEqualStrings("DME.md", menu.commonRest(&m, "REA").?);
    m = try f.menu("cat no");
    try testing.expectEqualStrings("tes.", menu.commonRest(&m, "no").?);
    // The rows have nothing more in common.
    m = try f.menu("cat notes.");
    try testing.expect(menu.commonRest(&m, "notes.") == null);
    // The menu ignores case, but grey text can't fix the letters you typed.
    m = try f.menu("cat rea");
    try testing.expectEqual(@as(usize, 1), m.items.len);
    try testing.expect(menu.commonRest(&m, "rea") == null);
    // No rows.
    m = try f.menu("cat zz");
    try testing.expect(menu.commonRest(&m, "zz") == null);

    // "." is the current folder, so "git add ." must stay as it is.
    try f.write(".gitignore", "x");
    try f.write(".gitattributes", "x");
    m = try f.menu("cat .");
    try testing.expectEqual(@as(usize, 2), m.items.len);
    try testing.expect(menu.commonRest(&m, ".") == null);
    m = try f.menu("cat .g");
    try testing.expectEqualStrings("it", menu.commonRest(&m, ".g").?);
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
    // After "run" only a script fits.
    try testing.expect(m.exact and !m.open);
    // "yarn build" runs a script too, but "yarn add" is yarn's own. We don't know all of those.
    const short = try f.menu("yarn ");
    try testing.expect(!short.exact and short.open);

    // bun runs a file too, so the files stay.
    try f.write("index.ts", "");
    try expectTexts(try f.menu("bun in"), &.{ "install", "index.ts" });
    const run = try f.menu("bun run ");
    try testing.expect(!run.exact and run.open);
    try expectTexts(try f.menu("bun run in"), &.{"index.ts"});
}

test "nothing for an empty line or an open quote" {
    var f = try Fixture.init();
    defer f.deinit();
    try expectTexts(try f.menu(""), &.{});
    try expectTexts(try f.menu("echo 'abc"), &.{});
}

test "command index reads PATH" {
    // The paths in this test are Unix ones. See windows.test.zig.
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("bin/zz-tool", "x");
    try f.write("bin/aa-tool", "x");
    try f.write("bin/odd name;x", "x");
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
        // Skip names the shell would split.
        try testing.expect(std.mem.indexOfAny(u8, n, " ;") == null);
        if (std.mem.eql(u8, n, "zz-tool") or std.mem.eql(u8, n, "aa-tool") or std.mem.eql(u8, n, "cd")) saw += 1;
    }
    try testing.expectEqual(@as(usize, 3), saw);
}

test "a file of mine is mine, a missing file is not" {
    const owner = @import("owner.zig");
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("mine.txt", "x");
    const path = try std.fs.path.join(f.arena.allocator(), &.{ f.root, "mine.txt" });
    try testing.expect(owner.isMine(path));
    try testing.expect(!owner.isMine(try std.fs.path.join(f.arena.allocator(), &.{ f.root, "gone.txt" })));
    // "/" belongs to root.
    if (platform.is_windows) return;
    if (std.c.geteuid() != 0) try testing.expect(!owner.isMine("/"));
}

const std = @import("std");
const testing = std.testing;
const menu = @import("menu.zig");
const max_items = menu.max_items;
const build = menu.build;
const applyHistory = menu.applyHistory;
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

test "a file name with a newline is never offered" {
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
        // A name the shell would not read as one word stays out.
        try testing.expect(std.mem.indexOfAny(u8, n, " ;") == null);
        if (std.mem.eql(u8, n, "zz-tool") or std.mem.eql(u8, n, "aa-tool") or std.mem.eql(u8, n, "cd")) saw += 1;
    }
    try testing.expectEqual(@as(usize, 3), saw);
}

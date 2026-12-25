const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Checker = @import("check.zig").Checker;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena = std.heap.ArenaAllocator.init(testing.allocator) };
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

    /// The user is in the test folder. It is their home folder too.
    fn checker(self: *Fixture) Checker {
        return .{ .arena = self.arena.allocator(), .src = .{ .io = testing.io, .cwd = self.root, .home = self.root } };
    }
};

fn ok(c: *Checker, line: []const u8) bool {
    return c.check().ok(line);
}

test "cd wants a folder that is here" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("src/main.zig", "x");
    try f.write("notes.md", "x");
    var c = f.checker();

    try testing.expect(ok(&c, "cd src"));
    try testing.expect(ok(&c, "cd src/"));
    try testing.expect(ok(&c, "cd ~/src"));
    try testing.expect(!ok(&c, "cd gone"));
    try testing.expect(!ok(&c, "cd ~/gone"));
    // A file is not a folder.
    try testing.expect(!ok(&c, "cd notes.md"));
    // The shell works these out itself. We can not know the result.
    try testing.expect(ok(&c, "cd -"));
    try testing.expect(ok(&c, "cd $HOME/gone"));
    try testing.expect(ok(&c, "cd ~other"));
    // No word to check yet.
    try testing.expect(ok(&c, "cd "));

    // With a cdpath, or zoxide as "cd", a name can lead to a folder somewhere else.
    c.cd_anywhere = true;
    try testing.expect(ok(&c, "cd gone"));
    try testing.expect(!ok(&c, "rmdir gone"));
}

test "a tool that reads files wants them to be there" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("src/main.zig", "x");
    try f.write("notes.md", "x");
    var c = f.checker();

    try testing.expect(ok(&c, "cat notes.md"));
    try testing.expect(ok(&c, "cat src/"));
    try testing.expect(ok(&c, "vim src/main.zig"));
    try testing.expect(!ok(&c, "cat other.md"));
    try testing.expect(!ok(&c, "vim lib/main.zig"));
    // Only a word that looks like a path is checked: "20" is not a file.
    try testing.expect(ok(&c, "head -n 20"));
    try testing.expect(ok(&c, "cat *.md"));
    // A flag in front changes nothing.
    try testing.expect(!ok(&c, "cat -n other.md"));
    // Other tools may make the file, or mean something else by the word.
    try testing.expect(ok(&c, "touch other.md"));
    try testing.expect(ok(&c, "echo other.md"));
    try testing.expect(ok(&c, "open other.md"));
    // More than a path: a place in a file, a link, the value of a flag, text the shell works out.
    try testing.expect(ok(&c, "code other.md:12"));
    try testing.expect(ok(&c, "code https://example.com/x.html"));
    try testing.expect(ok(&c, "bat --theme one.dark"));
    try testing.expect(ok(&c, "diff notes.md <(sort other.md)"));
    try testing.expect(ok(&c, "cat notes.md >other.md"));
}

test "an alias is checked as the command it stands for" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("notes.md", "x");
    var c = f.checker();
    c.setAlias("v no", "nvim no");

    try testing.expect(ok(&c, "v notes.md"));
    try testing.expect(!ok(&c, "v other.md"));
    // Another command that only starts with the same letter is not the alias.
    try testing.expect(ok(&c, "vv other.md"));
}

test "git names must be names of this repo" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/feat/login\n");
    try f.write(".git/config", "[remote \"origin\"]\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/refs/heads/feat/login", "abc\n");
    try f.write("src/main.zig", "x");
    var c = f.checker();

    try testing.expect(ok(&c, "git checkout main"));
    // The start of a branch name is fine too: the grey text grows piece by piece.
    try testing.expect(ok(&c, "git checkout feat/"));
    try testing.expect(ok(&c, "git checkout feat/login"));
    try testing.expect(!ok(&c, "git checkout old-branch"));
    try testing.expect(!ok(&c, "git switch old-branch"));
    // A file or folder can be checked out too.
    try testing.expect(ok(&c, "git checkout src"));
    // Not a plain name: we can not know.
    try testing.expect(ok(&c, "git checkout HEAD~2"));
    try testing.expect(ok(&c, "git checkout v1.2"));
    try testing.expect(ok(&c, "git checkout 3f2a9c1"));
    try testing.expect(ok(&c, "git push origin HEAD"));

    try testing.expect(ok(&c, "git push origin"));
    try testing.expect(!ok(&c, "git push upstream"));
    // The branch to push is the one the repo is on.
    try testing.expect(ok(&c, "git push origin feat/login"));
    try testing.expect(!ok(&c, "git push origin main"));
    // Pulling another branch into this one is normal.
    try testing.expect(ok(&c, "git pull origin main"));
    // Other git commands are not checked.
    try testing.expect(ok(&c, "git commit -m old-branch"));
}

test "outside a repo nothing is known about git names" {
    var f = try Fixture.init();
    defer f.deinit();
    var c = f.checker();
    // The test folder itself can sit inside a repo. The top folder never does.
    c.src.cwd = "/";
    try testing.expect(ok(&c, "git checkout anything"));
    try testing.expect(ok(&c, "git push origin anything"));
}

test "an npm script must be in this package.json" {
    var f = try Fixture.init();
    defer f.deinit();
    var c = f.checker();
    // No package.json here: we can not know.
    try testing.expect(ok(&c, "npm run deploy"));

    try f.write("package.json", "{\"scripts\":{\"build\":\"tsc\",\"dev\":\"vite\"}}");
    c = f.checker();
    try testing.expect(ok(&c, "npm run build"));
    try testing.expect(ok(&c, "npm run de"));
    try testing.expect(!ok(&c, "npm run deploy"));
    try testing.expect(ok(&c, "npm install deploy"));
    // "bun install" is bun's own command, not a script.
    try testing.expect(ok(&c, "bun install"));
    try testing.expect(ok(&c, "yarn deploy"));
}

test "one key press looks at the disk only so many times" {
    var f = try Fixture.init();
    defer f.deinit();
    var c = f.checker();
    for (0..24) |_| try testing.expect(!ok(&c, "cd gone"));
    // After that a guess is let through without a look.
    try testing.expect(ok(&c, "cd gone"));
}

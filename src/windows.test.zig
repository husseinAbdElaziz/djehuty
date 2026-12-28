//! What is different on Windows. These tests only run there.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;

const client = @import("client.zig");
const menu = @import("menu.zig");
const owner = @import("owner.zig");
const platform = @import("platform.zig");
const powershell = @import("cli/powershell.zig");
const specs = @import("specs.zig");
const words = @import("menu/shell_words.zig");
const Checker = @import("daemon/check.zig").Checker;
const Daemon = @import("daemon.zig").Daemon;
const plugin = @import("plugin.zig");
const store = @import("daemon/store.zig");
const CommandIndex = menu.CommandIndex;
const Paths = @import("paths.zig").Paths;

test "the files live in the folders of the user" {
    if (!platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(arena);
    try env.put("USERPROFILE", "C:\\Users\\me");
    var p = try Paths.init(arena, &env);
    try testing.expectEqualStrings("C:/Users/me", p.home);
    try testing.expectEqualStrings("C:/Users/me/AppData/Local/djehuty/daemon.sock", p.socket);
    try testing.expectEqualStrings("C:/Users/me/AppData/Roaming/djehuty/config.yaml", p.config_file);

    try env.put("LOCALAPPDATA", "D:\\data\\");
    // Another computer, so we don't use it.
    try env.put("APPDATA", "\\\\server\\share");
    p = try Paths.init(arena, &env);
    try testing.expectEqualStrings("D:/data/djehuty/plugin.ps1", p.plugin_file);
    try testing.expectEqualStrings("C:/Users/me/AppData/Roaming/djehuty/config.yaml", p.config_file);
}

test "words are escaped the PowerShell way" {
    if (!platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    try words.escape(arena, &out, "my $(notes);.md");
    try testing.expectEqualStrings("my` `$`(notes`)`;.md", out.items);
    try testing.expectEqualStrings("my $(notes);.md", try words.unescape(arena, out.items));
    try testing.expectEqualStrings("src\\a b", try words.unescape(arena, "src\\a` b"));

    try testing.expect(words.isSafe("feature/login"));
    try testing.expect(words.isSafe("größe"));
    // PowerShell reads a long dash as "-" and a curly quote as a quote, and "[1]" is a pattern.
    for ([_][]const u8{ "–Recurse", "a”b", "a[1].txt", "a\u{a0}b", "a,b", "@x", "a;b", "*.corp" }) |name| {
        try testing.expect(!words.isSafe(name));
    }
    for ([_][]const u8{ "–Recurse", "a”b", "a[1].txt", "a\u{a0}b" }) |name| try testing.expect(words.hasControl(name));
}

test "a backslash is part of a path, and a backtick escapes" {
    if (!platform.is_windows) return error.SkipZigTest;
    var c = specs.context("cat C:\\my` notes\\");
    try testing.expectEqualStrings("cat", c.root);
    try testing.expectEqualStrings("C:\\my` notes\\", c.partial);
    c = specs.context("cd \"C:\\a b\\\"; git st");
    try testing.expectEqualStrings("git", c.root);
    c = specs.context("1..3 | foreach { git checkout ");
    try testing.expectEqualStrings("git", c.root);
    try testing.expectEqualStrings("checkout", c.cmd.?.name);
}

fn has(m: menu.Menu, text: []const u8) !void {
    for (m.items) |item| if (std.mem.eql(u8, item.text, text)) return;
    std.debug.print("no row '{s}' in:", .{text});
    for (m.items) |item| std.debug.print(" '{s}'", .{item.text});
    std.debug.print("\n", .{});
    return error.TestExpectedRow;
}

test "the menu and the check read Windows folders" {
    if (!platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/deep");
    try tmp.dir.createDirPath(io, ".git/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/refs/heads/login", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "my notes.md", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Code.CMD", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.txt", .data = "" });
    const cwd = platform.plainSlashes(try tmp.dir.realPathFileAlloc(io, ".", arena));
    const src: menu.Sources = .{ .io = io, .cwd = cwd, .home = cwd };

    try has(try menu.build(arena, src, "cat my"), "my` notes.md");
    try has(try menu.build(arena, src, "cd s"), "src\\");
    try has(try menu.build(arena, src, "cat src\\m"), "src\\main.zig");
    try has(try menu.build(arena, src, "cat src/m"), "src/main.zig");
    try has(try menu.build(arena, src, "cd ~\\src\\d"), "~\\src\\deep\\");
    try has(try menu.build(arena, src, try std.fmt.allocPrint(arena, "cat {s}/src/m", .{cwd})), try std.fmt.allocPrint(arena, "{s}/src/main.zig", .{cwd}));
    try has(try menu.build(arena, src, "git checkout l"), "login");
    try testing.expectEqualStrings("main", try menu.currentBranch(arena, src));
    try testing.expectEqualStrings(cwd, menu.projectRoot(io, try std.fmt.allocPrint(arena, "{s}/src/deep", .{cwd})));

    var changed = src;
    changed.cwd = try std.fmt.allocPrint(arena, "{s}/src", .{cwd});
    changed.git_status = "?? src/new file.zig\x00 M my notes.md\x00";
    try has(try menu.build(arena, changed, "git add "), "new` file.zig");
    try has(try menu.build(arena, changed, "git add ..\\"), "..\\my` notes.md");
    try has(try menu.build(arena, changed, "git add ../"), "../my` notes.md");

    var checker: Checker = .{ .arena = arena, .src = src };
    const check = checker.check();
    try testing.expect(check.ok("cd src\\deep"));
    try testing.expect(!check.ok("cd src\\gone"));
    try testing.expect(check.ok("cat src\\main.zig"));
    try testing.expect(!check.ok("cat src\\gone.zig"));
    // We don't look at other computers, so let it pass.
    try testing.expect(check.ok("cat \\\\server\\share\\x.txt"));

    var index: CommandIndex = .{};
    defer index.deinit();
    try index.load(testing.allocator, io, try std.fmt.allocPrint(arena, "relative;{s}", .{cwd}));
    var found = false;
    for (index.names) |name| {
        if (std.mem.eql(u8, name, "code")) found = true;
        try testing.expect(!std.mem.eql(u8, name, "readme"));
    }
    try testing.expect(found);
    try testing.expect(owner.isMine(cwd));
    try testing.expect(!owner.isMine("C:/no/such/file"));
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
    const src: menu.Sources = .{ .io = testing.io, .cwd = cwd, .home = cwd };
    try testing.expect(try @import("menu/git.zig").findRepo(arena, src, cwd) == null);
}

test "what PowerShell says about itself" {
    if (!platform.is_windows) return error.SkipZigTest;
    const new = powershell.parse("True\r\nC:\\Users\\me\\Documents\\PowerShell\\p.ps1\r\nFalse\r\n").?;
    try testing.expectEqualStrings("C:\\Users\\me\\Documents\\PowerShell\\p.ps1", new.profile);
    try testing.expect(!new.runs_scripts);
    try testing.expect(powershell.parse("False\r\nC:\\p.ps1\r\nTrue\r\n") == null);
    try testing.expect(powershell.parse("") == null);
}

test "a quote in the install path can't end the PATH line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("C:\\Users\\O''Brien", try powershell.doubleQuotes(arena, "C:\\Users\\O'Brien"));
    // PowerShell reads a curly quote like a plain one.
    try testing.expectEqualStrings("O\u{2019}\u{2019};x;\u{2018}\u{2018}", try powershell.doubleQuotes(arena, "O\u{2019};x;\u{2018}"));
}

test "a unix socket works on Windows" {
    if (!platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = platform.plainSlashes(buf[0..try tmp.dir.realPathFile(io, ".", &buf)]);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/d.sock", .{dir});
    defer testing.allocator.free(path);
    const addr = try Io.net.UnixAddress.init(path);
    // Wine and old versions of Windows don't have them.
    var server = addr.listen(io, .{}) catch |err| return if (err == error.AddressFamilyUnsupported) error.SkipZigTest else err;
    defer server.deinit(io);
    try testing.expect(owner.isMine(path));
    try client.send(io, path, "hello");
    const stream = try server.accept(io);
    defer stream.close(io);
    var rbuf: [64]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    try testing.expectEqualStrings("hello", (try r.interface.takeDelimiter('\n')).?);
}

test "the plugin and its DLL are written together" {
    if (!platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(arena);
    try env.put("USERPROFILE", platform.plainSlashes(try tmp.dir.realPathFileAlloc(io, ".", arena)));
    const paths = try Paths.init(arena, &env);
    const cwd = Io.Dir.cwd();

    try paths.makeStateDir(io);
    // An older version left this one.
    const old = try std.fmt.allocPrint(arena, "{s}/predictor-7.4-0A1B.dll", .{paths.state_dir});
    try cwd.writeFile(io, .{ .sub_path = old, .data = "old" });
    try plugin.write(io, &paths, testing.allocator);
    try testing.expectError(error.FileNotFound, cwd.access(io, old, .{}));

    // The plugin has the name of the DLL that's there.
    const text = try cwd.readFileAlloc(io, paths.plugin_file, arena, .limited(1 << 20));
    try testing.expectEqualStrings(plugin.script(.powershell), text);
    const start = std.mem.indexOf(u8, text, "$dir/predictor-").? + "$dir/".len;
    const name = text[start..std.mem.indexOfScalarPos(u8, text, start, '"').?];
    const dll = try cwd.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ paths.state_dir, name }), arena, .limited(1 << 20));
    try testing.expectEqualStrings("MZ", dll[0..2]);
}

test "the daemon keeps its history after a restart" {
    if (!platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = platform.plainSlashes(try tmp.dir.realPathFileAlloc(io, ".", arena));
    var env = std.process.Environ.Map.init(arena);
    try env.put("USERPROFILE", root);
    const paths = try Paths.init(arena, &env);
    const cfg: @import("config.zig").Config = .{};

    try tmp.dir.writeFile(io, .{ .sub_path = "ps.txt", .data = "docker compose up -d\r\nlogin --password hunter22222\r\n" });
    // Twice, because the first start makes the files.
    for (0..2) |round| {
        try paths.makeStateDir(io);
        try plugin.write(io, &paths, gpa);
        try plugin.writeOne(io, paths.zsh_histfile, try std.fmt.allocPrint(arena, "{s}/ps.txt", .{root}), gpa);
        var d: Daemon = .{
            .gpa = gpa,
            .io = io,
            .env = &env,
            .paths = &paths,
            .cfg = &cfg,
            .engine = @import("llm.zig").Engine.init(gpa, io, &env, &cfg),
            .history = @import("history.zig").History.init(gpa),
            .fs = .{ .gpa = gpa },
            .started = Io.Clock.awake.now(io),
        };
        defer d.engine.deinit();
        defer d.history.deinit();
        defer d.sessions.deinit(gpa);
        defer d.stats.deinit(gpa);
        try store.loadHistory(&d);
        defer d.history_file.?.close(io);
        // The line with the password isn't imported.
        try testing.expectEqual(1 + round * 2, d.history.entries.items.len);
        try store.onExecuted(&d, "0", root, "zig build", "7");
        try store.onExecuted(&d, "0", root, if (round == 0) "zig fmt src" else "echo last", "7");
        try @import("daemon/counts.zig").onCounts(&d, "9", "history:1:5");
    }
    const text = try Io.Dir.cwd().readFileAlloc(io, paths.history_file, arena, .limited(4096));
    // The second start added its lines at the end.
    try testing.expectEqual(4, std.mem.count(u8, text, "\n"));
    try testing.expect(std.mem.indexOf(u8, text, "echo last").? > std.mem.indexOf(u8, text, "zig fmt src").?);
    try Io.Dir.cwd().access(io, paths.stats_file, .{});
}

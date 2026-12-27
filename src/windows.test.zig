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

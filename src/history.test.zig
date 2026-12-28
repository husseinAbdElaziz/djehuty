const std = @import("std");
const testing = std.testing;
const platform = @import("platform.zig");
const history = @import("history.zig");
const max_entries = history.max_entries;
const History = history.History;
const Query = history.Query;

/// The grey text for `prefix`, or "" when there is none.
fn guess(h: *History, prefix: []const u8, q: Query) []const u8 {
    return h.predict(prefix, q) orelse "";
}

fn run(h: *History, cmd: []const u8, cwd: []const u8) !?u32 {
    return h.record(.{ .cmd = cmd, .cwd = cwd });
}

/// Runs the commands in one shell.
fn runAll(h: *History, cmds: []const []const u8) !?u32 {
    var prev: ?u32 = null;
    for (cmds) |cmd| prev = try h.record(.{ .cmd = cmd, .prev = prev });
    return prev;
}

test "the command used last wins" {
    // The folders in this test are Unix ones.
    if (platform.is_windows) return error.SkipZigTest;
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "git status", "/a");
    _ = try run(&h, "git stash pop", "/a");
    _ = try run(&h, "ls -la", "/a");
    try testing.expectEqualStrings("ash pop", guess(&h, "git st", .{}));
    _ = try run(&h, "git status", "/a");
    try testing.expectEqualStrings("atus", guess(&h, "git st", .{}));
    try testing.expect(h.predict("zzz", .{}) == null);
    // Don't suggest a command that's already complete.
    try testing.expect(h.predict("ls -la", .{}) == null);
    try testing.expect(h.predict("", .{}) == null);
}

test "a habit wins over one old use, a fresh use wins over the habit" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "docker compose down", "");
    for (0..20) |_| {
        _ = try run(&h, "docker compose up -d", "");
        _ = try run(&h, "ls", "");
    }
    _ = try run(&h, "docker compose logs -f", "");
    // After 30 other commands the one-time "logs" has faded, but the habit hasn't.
    var buf: [16]u8 = undefined;
    for (0..30) |i| _ = try run(&h, try std.fmt.bufPrint(&buf, "echo {d}", .{i}), "");
    try testing.expectEqualStrings("up -d", guess(&h, "docker compose ", .{}));
    _ = try run(&h, "docker compose down", "");
    try testing.expectEqualStrings("down", guess(&h, "docker compose ", .{}));
}

test "the grey text stops where past commands differ" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "git commit -m \"fix the list\"", "");
    _ = try run(&h, "git commit -m \"add a test\"", "");
    _ = try run(&h, "git commit -m \"speed up typing\"", "");
    // All three are the same up to the quote. After that no message is likely enough.
    try testing.expectEqualStrings("ommit -m \"", guess(&h, "git c", .{}));
    // Where they differ, we still show the first piece of the most likely one.
    try testing.expectEqualStrings("speed", guess(&h, "git commit -m \"", .{}));
    // A single command is shown in full.
    _ = try run(&h, "kubectl get pods -n prod", "");
    try testing.expectEqualStrings("ctl get pods -n prod", guess(&h, "kube", .{}));
    // A path comes folder by folder, the sure part first.
    _ = try run(&h, "cat src/menu.zig", "");
    _ = try run(&h, "cat src/main.zig", "");
    _ = try run(&h, "cat src/wire.zig", "");
    try testing.expectEqualStrings("rc/", guess(&h, "cat s", .{}));
}

test "what came after the last command comes first" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    for (0..3) |_| _ = try runAll(&h, &.{ "git add .", "git commit", "make test", "git checkout main" });
    const add = try h.record(.{ .cmd = "git add ." });
    // "git checkout main" is newer, but "git commit" is what follows "git add .".
    try testing.expectEqualStrings("ommit", guess(&h, "git c", .{ .prev = add }));
    try testing.expectEqualStrings("heckout main", guess(&h, "git c", .{}));
}

test "the same folder wins over newer" {
    // The folders in this test are Unix ones.
    if (platform.is_windows) return error.SkipZigTest;
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "npm run dev", "/web");
    _ = try run(&h, "npm run build:ios", "/app");
    try testing.expectEqualStrings(" dev", guess(&h, "npm run", .{ .cwd = "/web" }));
    try testing.expectEqualStrings(" build:ios", guess(&h, "npm run", .{ .cwd = "/other" }));
    // A command run in the project counts in all its folders.
    _ = try h.record(.{ .cmd = "zig build e2e", .cwd = "/repo/src", .root = "/repo" });
    _ = try h.record(.{ .cmd = "zig build bench", .cwd = "/elsewhere" });
    try testing.expectEqualStrings("e2e", guess(&h, "zig build ", .{ .cwd = "/repo/test", .root = "/repo" }));
    try testing.expectEqualStrings("bench", guess(&h, "zig build ", .{ .cwd = "/tmp" }));
}

const OnlySrc = struct {
    fn ok(_: *anyopaque, line: []const u8) bool {
        return std.mem.indexOf(u8, line, "docs") == null;
    }
};

test "a guess that can not work here is skipped" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "cd src", "");
    _ = try run(&h, "cd docs", "");
    var unused: u8 = 0;
    const check: history.Check = .{ .ctx = &unused, .func = OnlySrc.ok };
    try testing.expectEqualStrings("docs", guess(&h, "cd ", .{}));
    try testing.expectEqualStrings("src", guess(&h, "cd ", .{ .check = check }));
    try testing.expect(h.predict("cd d", .{ .check = check }) == null);
}

/// The grey text for a line that `predict` doesn't know, or "".
fn reused(h: *History, line: []const u8, q: Query) ![]const u8 {
    try testing.expect(h.predict(line, q) == null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The answer points into a stored command, so it outlives the arena.
    return (try h.reuse(arena.allocator(), line, q)) orelse "";
}

test "the last line with one word changed ends the same way" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    const prev = try runAll(&h, &.{ "ls", "curl site/users/1 -H 'Accept: text/plain' -s" });
    const q: Query = .{ .prev = prev };

    try testing.expectEqualStrings("-H 'Accept: text/plain' -s", try reused(&h, "curl site/users/2 ", q));
    // It continues what's already typed, and stops when that doesn't fit.
    try testing.expectEqualStrings("'Accept: text/plain' -s", try reused(&h, "curl site/users/2 -H ", q));
    try testing.expectEqualStrings("ccept: text/plain' -s", try reused(&h, "curl site/users/2 -H 'A", q));
    try testing.expectEqualStrings("", try reused(&h, "curl site/users/2 -d", q));
    try testing.expectEqualStrings("", try reused(&h, "curl site/users/2 -H 'Accept: text/plain' -s", q));

    // The word isn't finished yet.
    try testing.expectEqualStrings("", try reused(&h, "curl site/users/2", q));
    // A word that doesn't look like the old one.
    try testing.expectEqualStrings("", try reused(&h, "curl other.host ", q));
    // Two words changed.
    try testing.expectEqualStrings("", try reused(&h, "curl site/users/2 -X ", q));
    // Another program.
    try testing.expectEqualStrings("", try reused(&h, "wget site/users/2 ", q));
    // Only the last line counts.
    try testing.expectEqualStrings("", try reused(&h, "curl site/users/2 ", .{ .prev = 0 }));
    try testing.expectEqualStrings("", try reused(&h, "curl site/users/2 ", .{}));
}

test "a changed flag is not reused" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    const prev = try runAll(&h, &.{"tar --create out.tar src"});
    try testing.expectEqualStrings("", try reused(&h, "tar --extract ", .{ .prev = prev }));
}

test "a line used with many different words is reused" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try runAll(&h, &.{ "kubectl logs api -n prod --tail 50", "kubectl logs web -n prod --tail 50", "kubectl get pods", "ls" });
    // The last command is "ls", so this comes from all old lines.
    try testing.expectEqualStrings("-n prod --tail 50", try reused(&h, "kubectl logs db ", .{}));
    try testing.expectEqualStrings("prod --tail 50", try reused(&h, "kubectl logs db -n ", .{}));
    try testing.expectEqualStrings("", try reused(&h, "kubectl logs db -f", .{}));

    // One old line isn't enough.
    try testing.expectEqualStrings("", try reused(&h, "kubectl get nodes ", .{}));
    try testing.expectEqualStrings("", try reused(&h, "kubectl top db ", .{}));

    // The lines end differently now, so no guess.
    _ = try runAll(&h, &.{ "kubectl logs job -f", "kubectl logs cron --since 1h" });
    try testing.expectEqualStrings("", try reused(&h, "kubectl logs db ", .{}));
}

test "the same word again and again is not many words" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try runAll(&h, &.{ "scp -r a.txt host:/tmp", "ls" });
    try testing.expectEqualStrings("", try reused(&h, "scp -r b.txt ", .{}));
    _ = try runAll(&h, &.{"scp -r c.txt host:/tmp"});
    try testing.expectEqualStrings("host:/tmp", try reused(&h, "scp -r b.txt ", .{}));
    // A new command changes the cached answer.
    _ = try runAll(&h, &.{ "scp -r d.txt other:/srv", "scp -r e.txt third:/srv" });
    try testing.expectEqualStrings("", try reused(&h, "scp -r b.txt ", .{}));
}

test "many old lines count only when they start with the same two words" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try runAll(&h, &.{ "ssh one -p 2222", "ssh two -p 2222", "ls" });
    // The second word changed, and only the last line can help with that.
    try testing.expectEqualStrings("", try reused(&h, "ssh three ", .{}));
    const prev = try runAll(&h, &.{"ssh tree -p 2222"});
    try testing.expectEqualStrings("-p 2222", try reused(&h, "ssh three ", .{ .prev = prev }));
}

test "a reused word that can not work here is skipped" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    const prev = try runAll(&h, &.{"cp one.md docs/ -v"});
    var unused: u8 = 0;
    const check: history.Check = .{ .ctx = &unused, .func = OnlySrc.ok };
    try testing.expectEqualStrings("docs/ -v", try reused(&h, "cp once.md ", .{ .prev = prev }));
    try testing.expectEqualStrings("", try reused(&h, "cp once.md ", .{ .prev = prev, .check = check }));
}

test "next: a sure guess for an empty line" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var last = try runAll(&h, &.{ "git add .", "git commit", "git add .", "git commit" });
    // Twice isn't enough to be sure.
    const add = try h.record(.{ .cmd = "git add .", .prev = last });
    try testing.expect(h.next(.{ .prev = add }) == null);
    last = try h.record(.{ .cmd = "git commit", .prev = add });
    const again = try h.record(.{ .cmd = "git add .", .prev = last });
    try testing.expectEqualStrings("git commit", h.next(.{ .prev = again }).?);
    // No guess after a new command, or without a last command.
    const new = try h.record(.{ .cmd = "make test" });
    try testing.expect(h.next(.{ .prev = new }) == null);
    try testing.expect(h.next(.{}) == null);
    // It has to come next at least half of the time.
    for (0..2) |_| _ = try runAll(&h, &.{ "git add .", "git status" });
    for (0..2) |_| _ = try runAll(&h, &.{ "git add .", "git diff" });
    try testing.expect(h.next(.{ .prev = again }) == null);
}

test "words, and the heaviest lines on the way" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "git status", "");
    _ = try run(&h, "git push origin main", "");
    _ = try run(&h, "git stash", "");
    _ = try run(&h, "git stash pop", "");
    _ = try run(&h, "ls -la", "");
    _ = try run(&h, "git status", "");

    var out: [history.WordIter.max_lines][]const u8 = undefined;
    var all = h.words("git ", 4, .{});
    while (all.next()) |_| {}
    const lines = all.lines(&out);
    try testing.expectEqual(@as(usize, 3), lines.len);
    try testing.expectEqualStrings("git status", lines[0]);
    try testing.expectEqualStrings("git stash pop", lines[1]);
    var none = h.words("zz", 0, .{});
    while (none.next()) |_| {}
    try testing.expectEqual(@as(usize, 0), none.lines(&out).len);

    // "stash" and "stash pop" are the same next word.
    var it = h.words("git s", 4, .{});
    const stash = it.next().?;
    try testing.expectEqualStrings("stash", stash.text);
    const status = it.next().?;
    try testing.expectEqualStrings("status", status.text);
    try testing.expect(it.next() == null);
    try testing.expect(status.w > stash.w);
    // The first word works too.
    var first = h.words("l", 0, .{});
    try testing.expectEqualStrings("ls", first.next().?.text);
}

test "jump finds the folders used most" {
    // The folders in this test are Unix ones.
    if (platform.is_windows) return error.SkipZigTest;
    var h = History.init(testing.allocator);
    defer h.deinit();
    for (0..3) |_| _ = try run(&h, "ls", "/work/tools/Djehuty");
    _ = try run(&h, "ls", "/old/djehuty-backup");
    _ = try run(&h, "ls", "/work/other");
    var spots: [4]history.Spot = undefined;
    try testing.expectEqual(@as(usize, 2), h.jump("dje", &spots));
    try testing.expectEqualStrings("/work/tools/Djehuty", spots[0].path);
    try testing.expectEqualStrings("/old/djehuty-backup", spots[1].path);
    try testing.expectEqual(@as(usize, 0), h.jump("nothing", &spots));
}

test "import skips commands with a secret" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try h.importZsh(": 1:0;docker login -u bob -p hunter2 reg.io\n: 2:0;docker ps -a\nexport DB_PASSWORD=hunter2\n", null);
    try testing.expectEqual(@as(usize, 1), h.entries.items.len);
    try testing.expectEqualStrings(" ps -a", guess(&h, "docker", .{}));
}

test "history stays bounded and keeps the newest" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var buf: [32]u8 = undefined;
    var prev: ?u32 = null;
    _ = try run(&h, "curl https://old.example.com/a", "/tmp");
    for (0..max_entries + 10) |i| {
        prev = try h.record(.{ .cmd = try std.fmt.bufPrint(&buf, "cmd-{d} run", .{i}), .cwd = "/tmp", .prev = prev });
    }
    try testing.expect(h.entries.items.len <= max_entries);
    try testing.expectEqual(h.entries.items.len, h.order.items.len);
    try testing.expect(h.predict("cmd-0 ", .{}) == null);
    const newest = try std.fmt.bufPrint(&buf, "cmd-{d} run", .{max_entries + 9});
    try testing.expectEqualStrings("un", guess(&h, newest[0 .. newest.len - 2], .{}));
    // The index still points at the right entries.
    const id = (try h.record(.{ .cmd = newest, .cwd = "/tmp" })).?;
    try testing.expectEqual(@as(u32, 2), h.entries.items[id].count);
    // So do the records of what follows a command, and of what runs in a folder.
    var follows = h.follows.iterator();
    while (follows.next()) |kv| {
        try testing.expect(kv.key_ptr.* < h.entries.items.len);
        for (kv.value_ptr.list.items) |f| try testing.expect(f.next < h.entries.items.len);
    }
    for (h.places.list.items) |p| {
        for (p.uses.items) |u| try testing.expect(u.id < h.entries.items.len);
    }
    _ = guess(&h, "cmd-", .{ .cwd = "/tmp", .prev = id });
    // And so do the URLs.
    _ = try run(&h, "curl https://new.example.com/b", "/tmp");
    for (h.urls.list.items) |ref| try testing.expect(ref.id < h.entries.items.len);
    var parts: [4]history.UrlPart = undefined;
    try testing.expectEqual(@as(usize, 1), h.urlParts("https://", .{}, &parts));
    try testing.expectEqualStrings("https://new.example.com/", parts[0].text);
}

test "URL parts: the host, then one folder at a time" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "curl -s https://api.example.com/v1/users/42 | jq .", "");
    _ = try run(&h, "curl -X POST 'https://api.example.com/v1/orders?token=abc&x=1'", "");
    _ = try run(&h, "http GET http://localhost:3000/health", "");
    _ = try run(&h, "git clone https://github.com/ziglang/zig.git", "");
    // A name or a token can be in front of the host, so this one is skipped.
    _ = try run(&h, "git clone https://bob:pw@git.example.com/repo.git", "");
    _ = try run(&h, "curl https://api.example.com/v1/users/42", "");

    var out: [8]history.UrlPart = undefined;
    // The host used most is first.
    try testing.expectEqual(@as(usize, 2), h.urlParts("https://", .{}, &out));
    try testing.expectEqualStrings("https://api.example.com/", out[0].text);
    try testing.expectEqualStrings("https://github.com/", out[1].text);
    try testing.expectEqual(@as(usize, 1), h.urlParts("http://", .{}, &out));
    try testing.expectEqualStrings("http://localhost:3000/", out[0].text);

    try testing.expectEqual(@as(usize, 1), h.urlParts("https://api.example.com/", .{}, &out));
    try testing.expectEqualStrings("https://api.example.com/v1/", out[0].text);
    // What comes after "?" is never a part.
    try testing.expectEqual(@as(usize, 2), h.urlParts("https://api.example.com/v1/", .{}, &out));
    try testing.expectEqualStrings("https://api.example.com/v1/users/", out[0].text);
    try testing.expectEqualStrings("https://api.example.com/v1/orders", out[1].text);
    try testing.expectEqual(@as(usize, 1), h.urlParts("https://api.example.com/v1/us", .{}, &out));
    try testing.expectEqualStrings("https://api.example.com/v1/users/", out[0].text);
    // Nothing more to add.
    try testing.expectEqual(@as(usize, 0), h.urlParts("https://api.example.com/v1/users/42", .{}, &out));
    try testing.expectEqual(@as(usize, 0), h.urlParts("https://nope", .{}, &out));
    // Only the best ones fit.
    try testing.expectEqual(@as(usize, 1), h.urlParts("http", .{}, out[0..1]));
    try testing.expectEqualStrings("https://api.example.com/", out[0].text);
}

test "private and tiny commands are skipped" {
    // The folders in this test are Unix ones.
    if (platform.is_windows) return error.SkipZigTest;
    var h = History.init(testing.allocator);
    defer h.deinit();
    try testing.expect(try run(&h, " export SECRET=1", "/a") == null);
    try testing.expect(try run(&h, "l", "/a") == null);
    try testing.expectEqual(@as(usize, 0), h.entries.items.len);
}

test "import zsh history" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try h.importZsh(": 1700000000:0;git status\n" ++
        ": 1700000001:2;echo one \\\n" ++
        "two\n" ++
        "plain command\n" ++
        ": > old.log; date\n" ++
        ": 1700000002:0;caf\x83\xe3\x83\x89\n", null);
    try testing.expectEqualStrings(" status", guess(&h, "git", .{}));
    // Only show the first line of a command with many lines.
    try testing.expectEqualStrings(" one", guess(&h, "echo", .{}));
    try testing.expectEqualStrings(" command", guess(&h, "plain", .{}));
    // A plain line that looks like a timestamp stays whole.
    try testing.expectEqualStrings(" old.log; date", guess(&h, ": >", .{}));
    try testing.expectEqualStrings("é", guess(&h, "caf", .{}));
}

test "recent returns newest first" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "aa", "");
    _ = try run(&h, "bb", "");
    _ = try run(&h, "cc", "");
    _ = try run(&h, "aa", "");
    var out: [2][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 2), h.recent(&out));
    try testing.expectEqualStrings("aa", out[0]);
    try testing.expectEqualStrings("cc", out[1]);

    // More room than commands.
    var many: [5][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 3), h.recent(&many));
    try testing.expectEqualStrings("bb", many[2]);
}

test "fuzz import" {
    try testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *testing.Smith) !void {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var buf: [512]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    try h.importZsh(buf[0..n], null);
    const prefix = buf[0..@min(n, 3)];
    if (h.predict(prefix, .{ .cwd = "/x" })) |text| try testing.expect(text.len > 0);
    var it = h.words(prefix, 0, .{});
    while (it.next()) |word| try testing.expect(word.text.len > 0);
}

test "import bash history" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try h.importBash("git status\nmake test\ngit status\n", null);
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    try testing.expectEqualStrings("tus", guess(&h, "git sta", .{}));
}

test "bash history with times: a time is no command, and many lines stay one command" {
    const gpa = testing.allocator;
    var reader = history.BashReader.init("#1700000000\nls -la\n#1700000001\nfor i in 1 2; do\n\necho $i\ndone\n#1700000002\nmake\n");
    defer reader.deinit(gpa);
    try testing.expectEqualStrings("ls -la", (try reader.next(gpa)).?);
    try testing.expectEqualStrings("for i in 1 2; do\n\necho $i\ndone", (try reader.next(gpa)).?);
    try testing.expectEqualStrings("make", (try reader.next(gpa)).?);
    try testing.expect(try reader.next(gpa) == null);

    var h = History.init(gpa);
    defer h.deinit();
    // A command with a secret isn't kept.
    try h.importBash("#1700000000\ndocker login -u bob -p hunter2 reg.io\n#1700000001\ndocker ps -a\n", null);
    try testing.expectEqual(@as(usize, 1), h.entries.items.len);
    try testing.expectEqualStrings(" ps -a", guess(&h, "docker", .{}));
}

test "a PowerShell history file keeps commands with many lines together" {
    const gpa = std.testing.allocator;
    var reader = @import("history.zig").PowerShellReader.init("git status\r\nforeach ($i in 1..2) {`\r\n  $i`\r\n}\r\nls");
    defer reader.deinit(gpa);
    try std.testing.expectEqualStrings("git status", (try reader.next(gpa)).?);
    try std.testing.expectEqualStrings("foreach ($i in 1..2) {\n  $i\n}", (try reader.next(gpa)).?);
    try std.testing.expectEqualStrings("ls", (try reader.next(gpa)).?);
    try std.testing.expect(try reader.next(gpa) == null);
}

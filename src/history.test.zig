const std = @import("std");
const testing = std.testing;
const history = @import("history.zig");
const max_entries = history.max_entries;
const History = history.History;

test "newest and lastUse" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    try h.add("git status", "/a");
    try h.add("git push origin main", "/a");
    try h.add("git stash", "/a");
    try h.add("ls -la", "/a");
    try h.add("git status", "/a");

    var out: [2][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), h.newest("git ", &out));
    try std.testing.expectEqualStrings("git status", out[0]);
    try std.testing.expectEqualStrings("git stash", out[1]);
    try std.testing.expectEqual(@as(usize, 0), h.newest("zz", &out));
    try std.testing.expectEqual(@as(usize, 2), h.newest("", &out));
    try std.testing.expectEqualStrings("ls -la", out[1]);

    var scores = [_]u64{ 0, 0, 0, 0 };
    h.lastUse("git ", &.{ "push", "stash", "status", "rebase" }, &scores);
    try std.testing.expect(scores[2] > scores[1] and scores[1] > scores[0]);
    try std.testing.expectEqual(@as(u64, 0), scores[3]);

    // A folder counts with or without its last slash. The first word works too.
    try h.add("cd src/", "/a");
    var folder = [_]u64{ 0, 0 };
    h.lastUse("cd ", &.{ "src", "docs" }, &folder);
    try std.testing.expect(folder[0] > 0 and folder[1] == 0);
    var first = [_]u64{ 0, 0, 0 };
    h.lastUse("", &.{ "git", "ls", "gzip" }, &first);
    try std.testing.expect(first[0] > first[1] and first[1] > 0 and first[2] == 0);
}

test "import skips commands with a secret" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    try h.importZsh(": 1:0;docker login -u bob -p hunter2 reg.io\n: 2:0;docker ps -a\nexport DB_PASSWORD=hunter2\n");
    try std.testing.expectEqual(@as(usize, 1), h.entries.items.len);
    try std.testing.expectEqualStrings("docker ps -a", h.suggest("docker", "").?);
}

test "history stays bounded and keeps the newest" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    var buf: [32]u8 = undefined;
    for (0..max_entries + 10) |i| {
        try h.add(try std.fmt.bufPrint(&buf, "cmd-{d} run", .{i}), "/tmp");
    }
    try std.testing.expect(h.entries.items.len <= max_entries);
    try std.testing.expect(h.suggest("cmd-0 ", "") == null);
    const newest = try std.fmt.bufPrint(&buf, "cmd-{d} run", .{max_entries + 9});
    try std.testing.expectEqualStrings(newest, h.suggest(newest[0 .. newest.len - 2], "").?);
    // The index still points at the right entries.
    try h.add(newest, "/tmp");
    try std.testing.expectEqual(@as(u32, 2), h.entries.items[h.index.get(newest).?].count);
}

test "suggest picks the newest match" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    try h.add("git status", "/a");
    try h.add("git stash pop", "/a");
    try h.add("ls -la", "/a");
    try std.testing.expectEqualStrings("git stash pop", h.suggest("git st", "/x").?);
    try h.add("git status", "/a");
    try std.testing.expectEqualStrings("git status", h.suggest("git st", "/x").?);
    try std.testing.expect(h.suggest("zzz", "/x") == null);
    // The full command is not a suggestion for itself.
    try std.testing.expect(h.suggest("ls -la", "/x") == null);
    try std.testing.expect(h.suggest("", "/x") == null);
}

test "same folder wins over newer" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    try h.add("npm run dev", "/web");
    try h.add("npm run build:ios", "/app");
    try std.testing.expectEqualStrings("npm run dev", h.suggest("npm run", "/web").?);
    try std.testing.expectEqualStrings("npm run build:ios", h.suggest("npm run", "/other").?);
}

test "private and tiny commands are skipped" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    try h.add(" export SECRET=1", "/a");
    try h.add("l", "/a");
    try std.testing.expectEqual(@as(usize, 0), h.entries.items.len);
}

test "import zsh history" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    try h.importZsh(": 1700000000:0;git status\n" ++
        ": 1700000001:2;echo one \\\n" ++
        "two\n" ++
        "plain command\n" ++
        ": > old.log; date\n" ++
        ": 1700000002:0;caf\x83\xe3\x83\x89\n");
    try std.testing.expectEqualStrings("git status", h.suggest("git", "").?);
    try std.testing.expectEqualStrings("echo one \ntwo", h.suggest("echo", "").?);
    try std.testing.expectEqualStrings("plain command", h.suggest("plain", "").?);
    // A plain line that starts like a time stamp is kept whole.
    try std.testing.expectEqualStrings(": > old.log; date", h.suggest(": >", "").?);
    try std.testing.expectEqualStrings("café", h.suggest("caf", "").?);
}

test "recent returns newest first" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    try h.add("aa", "");
    try h.add("bb", "");
    try h.add("cc", "");
    try h.add("aa", "");
    var out: [2][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), h.recent(&out));
    try std.testing.expectEqualStrings("aa", out[0]);
    try std.testing.expectEqualStrings("cc", out[1]);
}

test "fuzz import" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    var buf: [512]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    try h.importZsh(buf[0..n]);
    _ = h.suggest(buf[0..@min(n, 3)], "/x");
}

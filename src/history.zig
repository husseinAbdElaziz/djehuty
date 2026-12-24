//! Command history kept in memory by the daemon.
//! It answers: "what did the user run before that starts with this text?"

const std = @import("std");
const Allocator = std.mem.Allocator;
const redact = @import("redact.zig");

pub const Entry = struct {
    cmd: []const u8,
    /// Bigger means used more recently.
    last_seq: u64,
    /// Hash of the folder where it was last run. 0 means unknown.
    cwd_hash: u64,
    count: u32,
};

pub const max_cmd_len = 4096;
/// More than this and the oldest half is dropped.
pub const max_entries = 50_000;

pub fn hashCwd(cwd: []const u8) u64 {
    if (cwd.len == 0) return 0;
    const h = std.hash.Wyhash.hash(0, cwd);
    return if (h == 0) 1 else h;
}

pub const History = struct {
    gpa: Allocator,
    /// Owns the command text.
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    seq: u64 = 0,

    pub fn init(gpa: Allocator) History {
        return .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *History) void {
        self.entries.deinit(self.gpa);
        self.index.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Should this command be remembered at all?
    pub fn wanted(cmd: []const u8) bool {
        if (cmd.len < 2 or cmd.len > max_cmd_len) return false;
        // A leading space means "do not remember this", like in zsh and bash.
        if (cmd[0] == ' ') return false;
        return true;
    }

    /// Remember that `cmd` was run in `cwd`.
    pub fn add(self: *History, cmd_raw: []const u8, cwd: []const u8) Allocator.Error!void {
        if (!wanted(cmd_raw)) return;
        const cmd = std.mem.trimEnd(u8, cmd_raw, " \t\r\n");
        if (cmd.len < 2) return;
        self.seq += 1;
        const cwd_hash = hashCwd(cwd);
        if (self.index.get(cmd)) |i| {
            const e = &self.entries.items[i];
            e.last_seq = self.seq;
            e.count +|= 1;
            if (cwd_hash != 0) e.cwd_hash = cwd_hash;
            return;
        }
        if (self.entries.items.len >= max_entries) try self.dropOldest();
        const owned = try self.arena.allocator().dupe(u8, cmd);
        try self.entries.append(self.gpa, .{
            .cmd = owned,
            .last_seq = self.seq,
            .cwd_hash = cwd_hash,
            .count = 1,
        });
        try self.index.put(self.gpa, owned, @intCast(self.entries.items.len - 1));
    }

    /// Keep the newest half. Memory and search time stay bounded.
    fn dropOldest(self: *History) Allocator.Error!void {
        const keep = self.entries.items.len / 2;
        std.mem.sort(Entry, self.entries.items, {}, struct {
            fn newerFirst(_: void, a: Entry, b: Entry) bool {
                return a.last_seq > b.last_seq;
            }
        }.newerFirst);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        errdefer index.deinit(self.gpa);
        try index.ensureTotalCapacity(self.gpa, @intCast(keep));
        // Copy the text first. Nothing of ours changes if memory runs out.
        const texts = try self.gpa.alloc([]const u8, keep);
        defer self.gpa.free(texts);
        for (self.entries.items[0..keep], texts) |e, *t| t.* = try arena.allocator().dupe(u8, e.cmd);

        for (self.entries.items[0..keep], texts, 0..) |*e, t, i| {
            e.cmd = t;
            index.putAssumeCapacity(t, @intCast(i));
        }
        self.entries.shrinkRetainingCapacity(keep);
        self.index.deinit(self.gpa);
        self.index = index;
        self.arena.deinit();
        self.arena = arena;
    }

    /// The newest commands that start with `prefix` and are longer than it.
    /// Fills `out`, newest first. Returns how many.
    pub fn newest(self: *const History, prefix: []const u8, out: [][]const u8) usize {
        var seqs: [8]u64 = undefined;
        const cap = @min(out.len, seqs.len);
        var n: usize = 0;
        for (self.entries.items) |*e| {
            if (e.cmd.len <= prefix.len) continue;
            if (prefix.len > 0 and e.cmd[0] != prefix[0]) continue;
            if (!std.mem.startsWith(u8, e.cmd, prefix)) continue;
            if (n == cap and e.last_seq <= seqs[n - 1]) continue;
            // Insert in order. The list is tiny.
            var at: usize = @min(n, cap - 1);
            while (at > 0 and seqs[at - 1] < e.last_seq) : (at -= 1) {
                seqs[at] = seqs[at - 1];
                out[at] = out[at - 1];
            }
            seqs[at] = e.last_seq;
            out[at] = e.cmd;
            if (n < cap) n += 1;
        }
        return n;
    }

    /// For each word: when was "<head><word>" last used? 0 means never.
    /// `head` is the line up to the word under the cursor.
    pub fn lastUse(self: *const History, head: []const u8, words: []const []const u8, scores: []u64) void {
        for (self.entries.items) |*e| {
            if (e.cmd.len <= head.len) continue;
            if (head.len > 0 and e.cmd[0] != head[0]) continue;
            if (!std.mem.startsWith(u8, e.cmd, head)) continue;
            const rest = e.cmd[head.len..];
            const word = rest[0 .. std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len];
            for (words, scores) |w, *score| {
                if (e.last_seq > score.* and std.mem.eql(u8, w, word)) score.* = e.last_seq;
            }
        }
    }

    /// Best command that starts with `prefix` and is longer than it.
    /// A command last used in this folder wins. After that the newest wins.
    pub fn suggest(self: *const History, prefix: []const u8, cwd: []const u8) ?[]const u8 {
        if (prefix.len == 0) return null;
        const cwd_hash = hashCwd(cwd);
        var best: ?*const Entry = null;
        var best_here = false;
        for (self.entries.items) |*e| {
            if (e.cmd.len <= prefix.len) continue;
            if (e.cmd[0] != prefix[0]) continue;
            if (!std.mem.startsWith(u8, e.cmd, prefix)) continue;
            const here = cwd_hash != 0 and e.cwd_hash == cwd_hash;
            if (best) |b| {
                if (best_here and !here) continue;
                if (here == best_here and e.last_seq <= b.last_seq) continue;
            }
            best = e;
            best_here = here;
        }
        return if (best) |b| b.cmd else null;
    }

    /// The newest `n` commands, newest first. For model context.
    pub fn recent(self: *const History, out: [][]const u8) usize {
        var filled: usize = 0;
        var limit: u64 = std.math.maxInt(u64);
        while (filled < out.len) {
            var best: ?*const Entry = null;
            for (self.entries.items) |*e| {
                if (e.last_seq >= limit) continue;
                if (best == null or e.last_seq > best.?.last_seq) best = e;
            }
            const b = best orelse break;
            out[filled] = b.cmd;
            filled += 1;
            limit = b.last_seq;
        }
        return filled;
    }

    /// Load a zsh history file. Both the plain and the extended format work.
    pub fn importZsh(self: *History, text: []const u8) Allocator.Error!void {
        var cmd: std.ArrayList(u8) = .empty;
        defer cmd.deinit(self.gpa);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var line = raw;
            if (cmd.items.len == 0) {
                // ": 1700000000:0;command"
                if (std.mem.startsWith(u8, line, ": ")) {
                    if (std.mem.indexOfScalar(u8, line, ';')) |semi| line = line[semi + 1 ..];
                }
            }
            // A backslash at the end means the command goes on.
            if (line.len > 0 and line[line.len - 1] == '\\') {
                try appendUnmeta(self.gpa, &cmd, line[0 .. line.len - 1]);
                try cmd.append(self.gpa, '\n');
                continue;
            }
            try appendUnmeta(self.gpa, &cmd, line);
            // Same rule as for live commands: one with a secret is not kept.
            if (wanted(cmd.items)) {
                const clean = try redact.redact(self.gpa, cmd.items);
                defer self.gpa.free(clean);
                if (std.mem.eql(u8, clean, cmd.items)) try self.add(cmd.items, "");
            }
            cmd.clearRetainingCapacity();
        }
    }
};

/// zsh stores some bytes as 0x83 followed by the byte xor 32.
fn appendUnmeta(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == 0x83 and i + 1 < s.len) {
            i += 1;
            try out.append(gpa, s[i] ^ 32);
        } else {
            try out.append(gpa, s[i]);
        }
    }
}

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
        ": 1700000002:0;caf\x83\xe3\x83\x89\n");
    try std.testing.expectEqualStrings("git status", h.suggest("git", "").?);
    try std.testing.expectEqualStrings("echo one \ntwo", h.suggest("echo", "").?);
    try std.testing.expectEqualStrings("plain command", h.suggest("plain", "").?);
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

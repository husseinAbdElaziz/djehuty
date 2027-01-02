//! The grey text for a line you typed before, and for an empty line.

const std = @import("std");
const testing = std.testing;
const platform = @import("../platform.zig");
const history = @import("../history.zig");
const History = history.History;
const Query = history.Query;
const escaped = @import("../shell_words.zig").escaped;
const table = @import("table.zig");
const weights = @import("weights.zig");
const helpers = @import("test_helpers.zig");
const guess = helpers.guess;
const run = helpers.run;
const runAll = helpers.runAll;

/// The grey text gets longer while the whole guess is at least this likely.
const sure: f32 = 0.5;
const max_guess = 240;

/// Commands that continue with the same text.
const Group = struct {
    lo: usize = 0,
    hi: usize = 0,
    /// Where the piece ends in the command text.
    end: usize = 0,
    w: f32 = -1,
};

/// The heaviest groups, heaviest first.
const Top = struct {
    items: [4]Group = @splat(.{}),
    len: usize = 0,

    fn add(self: *Top, g: Group) void {
        self.len = table.keepHeaviest(Group, &self.items, self.len, g);
    }
};

/// The grey text for a line: what most likely comes after `prefix`.
/// It grows piece by piece, and stops where past commands differ too much.
/// The result points into the history, so copy it before the history changes.
pub fn predict(self: *History, prefix: []const u8, q: Query) ?[]const u8 {
    if (prefix.len == 0) return null;
    var r = self.range(prefix);
    if (r.lo == r.hi) return null;
    self.prime(q);
    const ids = self.order.items;
    const texts = self.texts();
    _ = weights.rank(self, r);
    const ranks = self.ranks.items;

    var pos = prefix.len;
    var owner: u32 = 0;
    var likely: f32 = 1;
    var first = true;
    while (pos - prefix.len < max_guess) {
        var total: f32 = 0;
        var ends_here: f32 = 0;
        var top: Top = .{};
        var i = r.lo;
        while (i < r.hi) {
            const cmd = texts.of(ids[i]);
            var g: Group = .{ .lo = i, .end = pieceEnd(cmd, pos), .w = ranks[i].w };
            if (g.end == pos) {
                i += 1;
                ends_here += g.w;
                total += g.w;
                continue;
            }
            g.hi = weights.groupEnd(i, r.hi, SamePiece{ .texts = texts, .ids = ids, .pos = pos, .piece = cmd[pos..g.end] });
            for (ranks[i + 1 .. g.hi]) |other| g.w += other.w;
            i = g.hi;
            total += g.w;
            top.add(g);
        }

        var picked: ?Group = null;
        for (top.items[0..top.len]) |g| {
            // More commands end here than continue, so stop.
            if (!first and ends_here >= g.w) break;
            if (q.check) |check| {
                if (!check.ok(texts.of(ids[g.lo])[0..g.end])) {
                    total -= g.w;
                    continue;
                }
            }
            picked = g;
            break;
        }
        const g = picked orelse break;
        likely *= if (total > 0) @min(g.w / total, 1) else 1;
        // Always show the first piece. After that the whole guess has to be likely.
        if (!first and likely < sure) break;
        r = .{ .lo = g.lo, .hi = g.hi };
        pos = g.end;
        owner = ids[g.lo];
        first = false;
    }
    if (first) return null;
    return texts.of(owner)[prefix.len..pos];
}

/// What usually comes after the last command, for an empty line.
/// Only a sure guess: it came next 3 times or more, and at least half of the time.
pub fn next(self: *History, q: Query) ?[]const u8 {
    const prev = q.prev orelse return null;
    var after = self.follows.after(prev);
    var best_follow: ?table.Link = null;
    while (after.next()) |f| {
        const b = best_follow orelse {
            best_follow = f;
            continue;
        };
        if (f.count > b.count or (f.count == b.count and f.last_seq > b.last_seq)) best_follow = f;
    }
    const b = best_follow orelse return null;
    if (b.count < 3 or @as(u64, b.count) * 2 < self.follows.heads.items[prev].total) return null;
    const cmd = self.texts().of(b.cmd);
    if (std.mem.indexOfScalar(u8, cmd, '\n') != null) return null;
    if (q.check) |check| {
        if (!check.okAll(cmd)) return null;
    }
    return cmd;
}

/// Where the next piece of `cmd` ends. A piece is a word with the spaces before it.
/// It also ends after "/", "=" and a quote, so "src/" and "--name=" are pieces.
/// An escaped space is part of the word: "My\ Documents" is one piece.
/// Returns `pos` when the command or its line ends there.
fn pieceEnd(cmd: []const u8, pos: usize) usize {
    var i = pos;
    while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t')) i += 1;
    if (i == cmd.len or cmd[i] < ' ') return pos;
    while (i < cmd.len) : (i += 1) {
        switch (cmd[i]) {
            // Also a control character, so the same pieces stay next to each other.
            0...' ' => |c| if (c != ' ' or !escaped(cmd, i)) return i,
            '/', '=', '"', '\'' => return i + 1,
            else => |c| if (platform.is_windows and c == '\\') return i + 1,
        }
    }
    return i;
}

/// For the commands that continue with the same piece.
const SamePiece = struct {
    texts: table.Texts,
    ids: []const u32,
    pos: usize,
    piece: []const u8,

    pub fn same(self: SamePiece, i: usize) bool {
        return hasPiece(self.texts.of(self.ids[i]), self.pos, self.piece);
    }
};

fn hasPiece(cmd: []const u8, pos: usize, piece: []const u8) bool {
    const end = pos + piece.len;
    if (cmd.len < end or !std.mem.eql(u8, cmd[pos..end], piece)) return false;
    return pieceEnd(cmd, pos) == end;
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

test "the command used last wins" {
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

test "a guess that can not work here is skipped" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "cd src", "");
    _ = try run(&h, "cd docs", "");
    var unused: u8 = 0;
    const check: history.Check = .{ .ctx = &unused, .func = helpers.noDocs };
    try testing.expectEqualStrings("docs", guess(&h, "cd ", .{}));
    try testing.expectEqualStrings("src", guess(&h, "cd ", .{ .check = check }));
    try testing.expect(h.predict("cd d", .{ .check = check }) == null);
}

test "a name with an escaped space is one piece" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    const esc = [_]u8{platform.escape};
    _ = try run(&h, "cd My" ++ esc ++ " Documents", "");
    // Half of the name is no folder, so a check would refuse it.
    var unused: u8 = 0;
    const check: history.Check = .{ .ctx = &unused, .func = noHalfName };
    try testing.expectEqualStrings("y" ++ esc ++ " Documents", guess(&h, "cd M", .{ .check = check }));
}

fn noHalfName(_: *anyopaque, line: []const u8) bool {
    return line[line.len - 1] != platform.escape;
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

test "a control character ends a piece, so the same pieces stay together" {
    try testing.expect(hasPiece("cat x\ry", 3, " x"));
    try testing.expectEqual(@as(usize, 3), pieceEnd("cat\r\nx", 3));
}

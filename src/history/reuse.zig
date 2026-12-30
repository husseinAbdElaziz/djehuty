//! The grey text for a line you never typed, that looks like an old one with one word changed.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const history = @import("../history.zig");
const History = history.History;
const Query = history.Query;
const shape = @import("shape.zig");
const helpers = @import("test_helpers.zig");
const runAll = helpers.runAll;

/// At least this percent of the matching lines must end the same way.
const usual_share = 60;

/// The last answer of `usualRest`, because the next key usually asks the same.
pub const Usual = struct {
    head: std.ArrayList(u8) = .empty,
    rest: ?[]const u8 = null,
    /// Valid until the history changes.
    seq: u64 = 0,
    epoch: u32 = 0,
    known: bool = false,
};

/// After "curl site/users/1 -H 'Accept: text/plain'", the line "curl site/users/2 "
/// gets "-H 'Accept: text/plain'".
pub fn reuse(self: *History, arena: Allocator, line: []const u8, q: Query) Allocator.Error!?[]const u8 {
    if (std.mem.indexOfScalar(u8, line, '\n') != null) return null;
    const cut = (std.mem.lastIndexOfScalar(u8, line, ' ') orelse return null) + 1;
    const head = line[0..cut];
    // Only the program name so far, so no word can have changed.
    if (std.mem.indexOfScalar(u8, std.mem.trim(u8, head, " "), ' ') == null) return null;
    // The next word is already started, so the guess has to continue it.
    const word = line[cut..];
    if (lastRest(self, head, q)) |rest| {
        if (try goesOn(arena, line, word, rest, q)) |more| return more;
    }
    if (usualRest(self, head)) |rest| {
        if (try goesOn(arena, line, word, rest, q)) |more| return more;
    }
    return null;
}

/// Uses the last command, when it's `head` with one word changed to a similar one.
fn lastRest(self: *const History, head: []const u8, q: Query) ?[]const u8 {
    const prev = q.prev orelse return null;
    if (prev >= self.entries.items.len) return null;
    const f = shape.fit(self.entries.items[prev].cmd, head) orelse return null;
    return if (shape.alike(f.old, f.new)) f.rest else null;
}

/// `findUsualRest` reads many lines, so keep its answer for the next key.
/// `head` only changes after a full word.
fn usualRest(self: *History, head: []const u8) ?[]const u8 {
    const u = &self.usual;
    if (u.known and u.seq == self.seq and u.epoch == self.epoch and std.mem.eql(u8, u.head.items, head)) return u.rest;
    u.known = false;
    u.rest = findUsualRest(self, head);
    u.head.clearRetainingCapacity();
    u.head.appendSlice(self.gpa, head) catch return u.rest;
    u.seq = self.seq;
    u.epoch = self.epoch;
    u.known = true;
    return u.rest;
}

/// Looks at all old lines that are `head` with one word changed. When most of them end
/// the same way, that's the guess. The changed word must not always be the same.
/// Only reads lines with the same first two words. That's fast, and nearly all good guesses
/// come from them.
fn findUsualRest(self: *const History, head: []const u8) ?[]const u8 {
    const first = (std.mem.indexOfScalar(u8, head, ' ') orelse return null) + 1;
    const second = (std.mem.indexOfScalarPos(u8, head, first, ' ') orelse return null) + 1;
    // The first two words have to match, so with only two nothing can have changed.
    if (second == head.len) return null;
    const r = self.range(head[0..second]);
    const ids = self.order.items[r.lo..r.hi];
    // Find the ending that more than half of them share, in one pass.
    var usual: []const u8 = "";
    var lead: usize = 0;
    var all: usize = 0;
    for (ids) |id| {
        const f = shape.fit(self.entries.items[id].cmd, head) orelse continue;
        all += 1;
        if (lead == 0) {
            usual = f.rest;
            lead = 1;
        } else if (std.mem.eql(u8, usual, f.rest)) {
            lead += 1;
        } else {
            lead -= 1;
        }
    }
    if (all < 2 or lead == 0) return null;
    // Count them, and check that the changed word isn't always the same.
    var same: usize = 0;
    var changed: []const u8 = "";
    var many_words = false;
    for (ids) |id| {
        const f = shape.fit(self.entries.items[id].cmd, head) orelse continue;
        if (!std.mem.eql(u8, usual, f.rest)) continue;
        same += 1;
        if (changed.len == 0) changed = f.old;
        if (!std.mem.eql(u8, changed, f.old)) many_words = true;
    }
    if (!many_words or same * 100 < all * usual_share) return null;
    return usual;
}

/// `rest` without `word`, which is already typed.
/// Null when it doesn't start with `word`, or when one of its words fails the check.
fn goesOn(arena: Allocator, line: []const u8, word: []const u8, rest: []const u8, q: Query) Allocator.Error!?[]const u8 {
    if (rest.len <= word.len or !std.mem.startsWith(u8, rest, word)) return null;
    const more = rest[word.len..];
    const check = q.check orelse return more;
    const full = try std.mem.concat(arena, u8, &.{ line, more });
    var end = line.len;
    while (end < full.len) {
        while (end < full.len and full[end] == ' ') end += 1;
        while (end < full.len and full[end] != ' ') end += 1;
        if (!check.ok(full[0..end])) return null;
    }
    return more;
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
    const check: history.Check = .{ .ctx = &unused, .func = noDocs };
    try testing.expectEqualStrings("docs/ -v", try reused(&h, "cp once.md ", .{ .prev = prev }));
    try testing.expectEqualStrings("", try reused(&h, "cp once.md ", .{ .prev = prev, .check = check }));
}

fn noDocs(_: *anyopaque, line: []const u8) bool {
    return std.mem.indexOf(u8, line, "docs") == null;
}

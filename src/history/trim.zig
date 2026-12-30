//! Keeps the history small: drops the older half when it's full.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const history = @import("../history.zig");
const Followers = history.Followers;
const History = history.History;
const max_entries = history.max_entries;
const gone = @import("places.zig").gone;
const helpers = @import("test_helpers.zig");
const guess = helpers.guess;
const run = helpers.run;

/// Keeps the newer half, so memory and search time stay limited.
pub fn dropOldest(self: *History) Allocator.Error!void {
    const gpa = self.gpa;
    const n = self.entries.items.len;
    // Everything that can fail comes first, so running out of memory changes nothing.
    const seqs = try gpa.alloc(u64, n);
    defer gpa.free(seqs);
    for (self.entries.items, seqs) |e, *s| s.* = e.last_seq;
    std.mem.sort(u64, seqs, {}, std.sort.desc(u64));
    // Every `last_seq` is different, so this keeps exactly half.
    const cut = seqs[n / 2];

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    errdefer index.deinit(gpa);
    try index.ensureTotalCapacity(gpa, @intCast(n / 2 + 1));
    var follows: std.AutoHashMapUnmanaged(u32, Followers) = .empty;
    errdefer follows.deinit(gpa);
    try follows.ensureTotalCapacity(gpa, self.follows.count());
    const new_ids = try gpa.alloc(u32, n);
    defer gpa.free(new_ids);
    const texts = try gpa.alloc([]const u8, n);
    defer gpa.free(texts);
    var kept: u32 = 0;
    for (self.entries.items, texts, new_ids) |e, *text, *id| {
        if (e.last_seq > cut) {
            text.* = try arena.allocator().dupe(u8, e.cmd);
            id.* = kept;
            kept += 1;
        } else {
            id.* = gone;
        }
    }

    for (self.entries.items, texts, new_ids) |e, text, id| {
        if (id == gone) continue;
        var moved = e;
        moved.cmd = text;
        self.entries.items[id] = moved;
        index.putAssumeCapacity(text, id);
    }
    self.entries.shrinkRetainingCapacity(kept);

    // The commands that are left keep their order, so we don't sort again.
    var left: usize = 0;
    for (self.order.items) |old| {
        if (new_ids[old] == gone) continue;
        self.order.items[left] = new_ids[old];
        left += 1;
    }
    self.order.shrinkRetainingCapacity(left);

    var it = self.follows.iterator();
    while (it.next()) |kv| {
        const list = &kv.value_ptr.list;
        const prev = new_ids[kv.key_ptr.*];
        var n_left: usize = 0;
        for (list.items) |f| {
            if (new_ids[f.next] == gone) continue;
            list.items[n_left] = .{ .next = new_ids[f.next], .count = f.count, .last_seq = f.last_seq };
            n_left += 1;
        }
        list.shrinkRetainingCapacity(n_left);
        if (prev == gone or n_left == 0) {
            list.deinit(gpa);
        } else {
            follows.putAssumeCapacity(prev, kv.value_ptr.*);
        }
    }
    self.follows.deinit(gpa);
    self.follows = follows;
    self.places.remap(new_ids);
    self.urls.remap(new_ids);

    self.index.deinit(gpa);
    self.index = index;
    self.arena.deinit();
    self.arena = arena;
    self.epoch +%= 1;
    self.primed = null;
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

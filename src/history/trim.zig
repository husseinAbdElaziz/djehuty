//! Keeps the history small: drops the older half when it's full.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const history = @import("../history.zig");
const History = history.History;
const max_entries = history.max_entries;
const table = @import("table.zig");
const none = table.none;
const helpers = @import("test_helpers.zig");
const guess = helpers.guess;
const run = helpers.run;

/// Keeps the newer half, so memory and search time stay limited.
pub fn dropOldest(self: *History) Allocator.Error!void {
    const gpa = self.gpa;
    const entries = self.entries.items;
    const n = entries.len;
    // Everything that can fail comes first, so running out of memory changes nothing.
    const seqs = try gpa.alloc(u32, n);
    defer gpa.free(seqs);
    for (entries, seqs) |e, *s| s.* = e.last_seq;
    std.mem.sort(u32, seqs, {}, std.sort.desc(u32));
    // Every `last_seq` is different, so this keeps exactly half.
    const cut = seqs[n / 2];

    const new_ids = try gpa.alloc(u32, n);
    defer gpa.free(new_ids);
    var kept: u32 = 0;
    var bytes: usize = 0;
    for (entries, new_ids) |e, *id| {
        id.* = none;
        if (e.last_seq <= cut) continue;
        id.* = kept;
        kept += 1;
        bytes += e.len;
    }
    var text: std.ArrayList(u8) = try .initCapacity(gpa, bytes);
    errdefer text.deinit(gpa);
    var index: table.Index = .empty;
    errdefer index.deinit(gpa);
    try index.ensureTotalCapacityContext(gpa, kept, .{ .texts = self.texts() });
    const follows = try self.follows.renumbered(gpa, new_ids, kept);

    // A new number is never bigger than the old one, so nothing is overwritten too early.
    for (0..n) |old| {
        const id = new_ids[old];
        if (id == none) continue;
        var moved = entries[old];
        moved.at = @intCast(text.items.len);
        text.appendSliceAssumeCapacity(self.texts().of(@intCast(old)));
        entries[id] = moved;
    }
    self.entries.shrinkRetainingCapacity(kept);
    self.text.deinit(gpa);
    self.text = text;
    for (0..kept) |id| index.putAssumeCapacityNoClobberContext(@intCast(id), {}, .{ .texts = self.texts() });
    self.index.deinit(gpa);
    self.index = index;

    // The commands that are left keep their order, so we don't sort again.
    var left: usize = 0;
    for (self.order.items) |old| {
        if (new_ids[old] == none) continue;
        self.order.items[left] = new_ids[old];
        left += 1;
    }
    self.order.shrinkRetainingCapacity(left);
    self.ranks.shrinkRetainingCapacity(left);

    self.follows.deinit(gpa);
    self.follows = follows;
    self.places.remap(new_ids);
    self.urls.remap(new_ids);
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
    try testing.expectEqual(h.entries.items.len, h.follows.heads.items.len);
    for (h.follows.links.items) |f| try testing.expect(f.cmd < h.entries.items.len);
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

//! The parts of the history that have one value per command.
//! They only hold numbers, and all commands are in one text. So 20,000 commands take
//! a few big blocks of memory and not a hundred thousand small ones.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const history = @import("../history.zig");
const Entry = history.Entry;
const History = history.History;

/// No command, or no more links.
pub const none = std.math.maxInt(u32);

/// Max commands we remember after each command.
const max_follows = 64;

/// Adds `item` to `out[0..n]`, which has the heaviest first, and returns the new count.
/// When `out` is full, the lightest one falls out. The weight of an item is its `w`.
pub fn keepHeaviest(comptime T: type, out: []T, n: usize, item: T) usize {
    if (out.len == 0) return 0;
    if (n == out.len and item.w <= out[n - 1].w) return n;
    // Insert in order, the list is tiny.
    var at = @min(n, out.len - 1);
    while (at > 0 and out[at - 1].w < item.w) : (at -= 1) out[at] = out[at - 1];
    out[at] = item;
    return @min(n + 1, out.len);
}

/// Finds the text of a command by its number. Only valid until the history changes.
pub const Texts = struct {
    bytes: []const u8,
    entries: []const Entry,

    pub fn of(self: Texts, id: u32) []const u8 {
        const e = &self.entries[id];
        return self.bytes[e.at..][0..e.len];
    }
};

/// Finds a command by its text. It holds only the numbers of the commands.
pub const Index = std.HashMapUnmanaged(u32, void, ById, std.hash_map.default_max_load_percentage);

pub const ById = struct {
    texts: Texts,

    pub fn hash(self: ById, id: u32) u64 {
        return std.hash_map.hashString(self.texts.of(id));
    }

    pub fn eql(_: ById, a: u32, b: u32) bool {
        return a == b;
    }
};

pub const ByText = struct {
    texts: Texts,

    pub fn hash(_: ByText, cmd: []const u8) u64 {
        return std.hash_map.hashString(cmd);
    }

    pub fn eql(self: ByText, cmd: []const u8, id: u32) bool {
        return std.mem.eql(u8, cmd, self.texts.of(id));
    }
};

/// `cmd` ran right after another command, `count` times.
/// `more` is the place of the next link for that other command, or `none`.
pub const Link = struct { cmd: u32, count: u32, last_seq: u32, more: u32 };

/// What ran right after one command.
pub const Head = struct {
    /// Counts everything that ran after it, even what has no link.
    total: u32 = 0,
    first: u32 = none,
};

/// What ran right after each command. The links of all commands are in one list.
pub const Follows = struct {
    /// One per command.
    heads: std.ArrayList(Head) = .empty,
    links: std.ArrayList(Link) = .empty,

    pub fn deinit(self: *Follows, gpa: Allocator) void {
        self.heads.deinit(gpa);
        self.links.deinit(gpa);
    }

    /// The links of command `id`.
    pub fn after(self: *const Follows, id: u32) Iter {
        return .{ .links = self.links.items, .at = if (id < self.heads.items.len) self.heads.items[id].first else none };
    }

    pub const Iter = struct {
        links: []const Link,
        at: u32,

        pub fn next(self: *Iter) ?Link {
            if (self.at == none) return null;
            const link = self.links[self.at];
            self.at = link.more;
            return link;
        }
    };

    /// `cmd` ran right after `prev`.
    pub fn add(self: *Follows, gpa: Allocator, prev: u32, cmd: u32, seq: u32) Allocator.Error!void {
        const head = &self.heads.items[prev];
        head.total +|= 1;
        const links = self.links.items;
        var n: usize = 0;
        var oldest: u32 = none;
        var at = head.first;
        while (at != none) : (at = links[at].more) {
            const link = &links[at];
            if (link.cmd == cmd) {
                link.count +|= 1;
                link.last_seq = seq;
                return;
            }
            if (oldest == none or link.last_seq < links[oldest].last_seq) oldest = at;
            n += 1;
        }
        if (n >= max_follows) {
            links[oldest] = .{ .cmd = cmd, .count = 1, .last_seq = seq, .more = links[oldest].more };
            return;
        }
        try self.links.append(gpa, .{ .cmd = cmd, .count = 1, .last_seq = seq, .more = head.first });
        head.first = @intCast(self.links.items.len - 1);
    }

    /// A copy for a renumbered history. `new_ids[old]` is the new number, or `none`.
    /// `left` is how many commands are left.
    pub fn renumbered(self: *const Follows, gpa: Allocator, new_ids: []const u32, left: usize) Allocator.Error!Follows {
        var out: Follows = .{};
        errdefer out.deinit(gpa);
        try out.heads.appendNTimes(gpa, .{}, left);
        for (self.heads.items, new_ids) |old, prev| {
            if (prev == none) continue;
            const head = &out.heads.items[prev];
            var it: Iter = .{ .links = self.links.items, .at = old.first };
            while (it.next()) |link| {
                const cmd = new_ids[link.cmd];
                if (cmd == none) continue;
                try out.links.append(gpa, .{ .cmd = cmd, .count = link.count, .last_seq = link.last_seq, .more = head.first });
                head.* = .{ .total = old.total, .first = @intCast(out.links.items.len - 1) };
            }
        }
        return out;
    }
};

test "keepHeaviest keeps the heaviest, heaviest first" {
    const Item = struct { w: f32 };
    var out: [3]Item = undefined;
    var n: usize = 0;
    for ([_]f32{ 2, 5, 1, 4, 3 }) |w| n = keepHeaviest(Item, &out, n, .{ .w = w });
    try testing.expectEqualSlices(Item, &.{ .{ .w = 5 }, .{ .w = 4 }, .{ .w = 3 } }, out[0..n]);
    // No room at all.
    try testing.expectEqual(@as(usize, 0), keepHeaviest(Item, out[0..0], 0, .{ .w = 9 }));
}

test "every command is found while the table grows" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var buf: [16]u8 = undefined;
    for (0..2) |_| {
        for (0..3000) |i| {
            const id = try h.record(.{ .cmd = try std.fmt.bufPrint(&buf, "cmd {d}", .{i}) });
            try testing.expectEqual(@as(?u32, @intCast(i)), id);
        }
    }
    try testing.expectEqual(@as(usize, 3000), h.index.count());
}

test "a full list of followers drops the oldest" {
    const gpa = testing.allocator;
    var f: Follows = .{};
    defer f.deinit(gpa);
    try f.heads.appendNTimes(gpa, .{}, 200);
    for (1..max_follows + 1) |i| try f.add(gpa, 0, @intCast(i), @intCast(i));
    // Number 1 is used again, so number 2 is the oldest now.
    try f.add(gpa, 0, 1, 100);
    try f.add(gpa, 0, 150, 101);
    var seen: [200]bool = @splat(false);
    var n: usize = 0;
    var it = f.after(0);
    while (it.next()) |link| : (n += 1) seen[link.cmd] = true;
    try testing.expectEqual(@as(usize, max_follows), n);
    try testing.expect(seen[1] and seen[150] and !seen[2]);
    try testing.expectEqual(@as(u32, max_follows + 2), f.heads.items[0].total);
}

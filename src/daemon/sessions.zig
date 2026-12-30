//! The last command of each open shell.
//! What you just ran is one of the best hints for what comes next.
//! The name of a shell is its pid, which it sends with every message.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const max_sessions = 64;
/// A longer name isn't a pid, so ignore it.
const max_name = 32;

const Session = struct {
    /// Number of the last command. Only valid while `epoch` matches the history.
    last: u32,
    epoch: u32,
    used: u64,
};

pub const Sessions = struct {
    map: std.StringHashMapUnmanaged(Session) = .empty,
    tick: u64 = 0,

    pub fn deinit(self: *Sessions, gpa: Allocator) void {
        var names = self.map.keyIterator();
        while (names.next()) |name| gpa.free(name.*);
        self.map.deinit(gpa);
    }

    /// Null when we don't know.
    pub fn last(self: *Sessions, name: []const u8, epoch: u32) ?u32 {
        const s = self.map.getPtr(name) orelse return null;
        self.tick += 1;
        s.used = self.tick;
        return if (s.epoch == epoch) s.last else null;
    }

    /// A null `id` clears it.
    pub fn set(self: *Sessions, gpa: Allocator, name: []const u8, id: ?u32, epoch: u32) Allocator.Error!void {
        if (name.len == 0 or name.len > max_name) return;
        const new_last = id orelse {
            if (self.map.fetchRemove(name)) |old| gpa.free(old.key);
            return;
        };
        self.tick += 1;
        const fresh: Session = .{ .last = new_last, .epoch = epoch, .used = self.tick };
        if (self.map.getPtr(name)) |s| {
            s.* = fresh;
            return;
        }
        // Make room, the old ones are probably closed.
        if (self.map.count() >= max_sessions) self.dropOldest(gpa);
        const owned = try gpa.dupe(u8, name);
        errdefer gpa.free(owned);
        try self.map.put(gpa, owned, fresh);
    }

    fn dropOldest(self: *Sessions, gpa: Allocator) void {
        var oldest: ?[]const u8 = null;
        var oldest_used: u64 = std.math.maxInt(u64);
        var it = self.map.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.used >= oldest_used) continue;
            oldest_used = kv.value_ptr.used;
            oldest = kv.key_ptr.*;
        }
        const name = oldest orelse return;
        _ = self.map.remove(name);
        gpa.free(name);
    }
};

test "the last command of each shell is remembered" {
    const gpa = testing.allocator;
    var s: Sessions = .{};
    defer s.deinit(gpa);

    try testing.expect(s.last("100", 0) == null);
    try s.set(gpa, "100", 7, 0);
    try s.set(gpa, "200", 9, 0);
    try s.set(gpa, "100", 8, 0);
    try testing.expectEqual(@as(u32, 8), s.last("100", 0).?);
    try testing.expectEqual(@as(u32, 9), s.last("200", 0).?);

    // The history renumbered its commands, so the old number is wrong now.
    try testing.expect(s.last("100", 1) == null);

    try s.set(gpa, "100", null, 0);
    try testing.expect(s.last("100", 0) == null);

    // Ignore a shell without a name, or with a name that isn't a pid.
    try s.set(gpa, "", 1, 0);
    const long: [40]u8 = @splat('x');
    try s.set(gpa, &long, 1, 0);
    try testing.expectEqual(@as(usize, 1), s.map.count());
}

test "shells that closed long ago make room" {
    const gpa = testing.allocator;
    var s: Sessions = .{};
    defer s.deinit(gpa);
    var buf: [16]u8 = undefined;
    for (0..100) |i| try s.set(gpa, try std.fmt.bufPrint(&buf, "{d}", .{i}), @intCast(i), 0);
    try testing.expect(s.map.count() <= 64);
    try testing.expectEqual(@as(u32, 99), s.last("99", 0).?);
    try testing.expect(s.last("0", 0) == null);
}

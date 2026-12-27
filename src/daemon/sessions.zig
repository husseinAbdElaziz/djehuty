//! The last command of each open shell.
//! What you just ran is one of the best hints for what comes next.
//! The name of a shell is its pid, which it sends with every message.

const std = @import("std");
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

//! What the daemon remembers about each open shell: the command it ran last.
//! "What comes after that command?" is one of the best hints for the next one.
//! A shell sends its process id with every message. That is its name here.

const std = @import("std");
const Allocator = std.mem.Allocator;

const max_sessions = 64;
/// A longer name is not a process id. It is ignored.
const max_name = 32;

const Session = struct {
    /// Number of the command the shell ran last. Good while `epoch` is the history's.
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

    /// The command that ran last in this shell. Null when we do not know.
    pub fn last(self: *Sessions, name: []const u8, epoch: u32) ?u32 {
        const s = self.map.getPtr(name) orelse return null;
        self.tick += 1;
        s.used = self.tick;
        return if (s.epoch == epoch) s.last else null;
    }

    /// Remember what the shell ran last. Null forgets it.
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
        // Shells that closed long ago make room.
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

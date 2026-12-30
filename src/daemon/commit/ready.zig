//! The subjects the model already wrote, one per folder.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The model isn't asked twice about the same changes, and a task can write
/// the subject before the user gets to the message.
pub const Ready = struct {
    mutex: Io.Mutex = .init,
    /// Signaled when a folder is free again.
    freed: Io.Condition = .init,
    slots: [4]Slot = @splat(.{}),
    /// Goes up with each use, so the smallest one is the oldest.
    uses: u64 = 0,

    pub const Slot = struct {
        cwd: []u8 = &.{},
        all: bool = false,
        /// A task is working on this folder, the others wait.
        busy: bool = false,
        /// That task writes ahead, so a key press doesn't stop it.
        ahead: bool = false,
        /// Hash of the changes that `subject` was written for.
        key: u64 = 0,
        subject: []u8 = &.{},
        used: u64 = 0,
    };

    /// True when the subject is cached or on its way, so we don't have to wait for a pause.
    pub fn soon(self: *Ready, io: Io, cwd: []const u8, all: bool, typed: []const u8) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const slot = self.find(cwd, all) orelse return false;
        if (slot.busy and slot.ahead) return true;
        return slot.subject.len > 0 and std.ascii.startsWithIgnoreCase(slot.subject, typed);
    }

    /// Takes the folder for one task, and waits while another task has it.
    /// Until `leave`, only this task can use the key and the subject of the slot.
    pub fn enter(self: *Ready, io: Io, gpa: Allocator, cwd: []const u8, all: bool, ahead: bool) (Io.Cancelable || Allocator.Error)!*Slot {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.find(cwd, all)) |slot| {
                if (!slot.busy) return self.take(slot, ahead);
            } else if (self.oldestFree()) |slot| {
                const copy = try gpa.dupe(u8, cwd);
                gpa.free(slot.cwd);
                gpa.free(slot.subject);
                slot.* = .{ .cwd = copy, .all = all };
                return self.take(slot, ahead);
            }
            try self.freed.wait(io, &self.mutex);
        }
    }

    pub fn leave(self: *Ready, io: Io, slot: *Slot) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        slot.busy = false;
        slot.ahead = false;
        self.freed.broadcast(io);
    }

    /// An empty subject clears the old one.
    pub fn keep(self: *Ready, io: Io, gpa: Allocator, slot: *Slot, key: u64, subject: []const u8) void {
        const copy = gpa.dupe(u8, subject) catch return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        gpa.free(slot.subject);
        slot.subject = copy;
        slot.key = key;
    }

    pub fn deinit(self: *Ready, gpa: Allocator) void {
        for (&self.slots) |*slot| {
            gpa.free(slot.cwd);
            gpa.free(slot.subject);
        }
        self.* = .{};
    }

    fn take(self: *Ready, slot: *Slot, ahead: bool) *Slot {
        self.uses += 1;
        slot.used = self.uses;
        slot.busy = true;
        slot.ahead = ahead;
        return slot;
    }

    fn find(self: *Ready, cwd: []const u8, all: bool) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.all == all and slot.cwd.len > 0 and std.mem.eql(u8, slot.cwd, cwd)) return slot;
        }
        return null;
    }

    fn oldestFree(self: *Ready) ?*Slot {
        var best: ?*Slot = null;
        for (&self.slots) |*slot| {
            if (slot.busy) continue;
            if (best == null or slot.used < best.?.used) best = slot;
        }
        return best;
    }
};

/// To see if the changes are still the same.
pub fn keyOf(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0, text);
}

test "a subject is kept for the same changes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var ready: Ready = .{};
    defer ready.deinit(gpa);
    try testing.expect(keyOf("one change") != keyOf("another change"));

    // Nothing is cached yet.
    try testing.expect(!ready.soon(io, "/repo", false, ""));
    const slot = try ready.enter(io, gpa, "/repo", false, true);
    // A task is writing ahead, so the subject is on its way.
    try testing.expect(ready.soon(io, "/repo", false, "anything"));
    ready.keep(io, gpa, slot, keyOf("one change"), "feat: add logout");
    ready.leave(io, slot);

    // Cached now, and also good for a line that starts the same.
    try testing.expect(ready.soon(io, "/repo", false, ""));
    try testing.expect(ready.soon(io, "/repo", false, "Feat: a"));
    try testing.expect(!ready.soon(io, "/repo", false, "fix"));
    // "-a" commits other changes, and another folder is another repo.
    try testing.expect(!ready.soon(io, "/repo", true, ""));
    try testing.expect(!ready.soon(io, "/other", false, ""));

    // The next task finds the cached subject.
    const again = try ready.enter(io, gpa, "/repo", false, false);
    try testing.expectEqualStrings("feat: add logout", again.subject);
    try testing.expectEqual(keyOf("one change"), again.key);
    ready.leave(io, again);

    // We only cache a few folders, and drop the oldest one.
    for ([_][]const u8{ "/a", "/b", "/c", "/d" }) |cwd| {
        const s = try ready.enter(io, gpa, cwd, false, false);
        // A task from a key press doesn't count as "on its way".
        try testing.expect(!ready.soon(io, cwd, false, ""));
        ready.keep(io, gpa, s, 1, "subject");
        ready.leave(io, s);
    }
    try testing.expect(ready.soon(io, "/a", false, ""));
    try testing.expect(ready.soon(io, "/d", false, ""));
    try testing.expect(!ready.soon(io, "/repo", false, ""));

    const last = try ready.enter(io, gpa, "/d", false, false);
    ready.keep(io, gpa, last, 2, "");
    ready.leave(io, last);
    try testing.expect(!ready.soon(io, "/d", false, ""));
}

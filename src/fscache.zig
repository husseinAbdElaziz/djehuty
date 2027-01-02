//! Small files and folder listings, kept in memory.
//!
//! Opening a file is slow on some Macs, because security tools check every open.
//! So we check the change time on every key press (about 200 times faster there),
//! and read the file again only when it changed.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const TestDir = @import("test_dir.zig").TestDir;

pub const max_dir_entries = 5000;
const max_file_bytes = 4 << 20;
/// Limits of the cache: files and folders, and bytes.
const max_slots = 128;
const max_bytes = 32 << 20;

pub const DirItem = struct {
    name: []const u8,
    /// Also true for a link to a folder.
    is_dir: bool,
};

/// Changes when the file changes.
const Stamp = struct {
    inode: Io.File.INode,
    size: u64,
    mtime: Io.Timestamp,
};

const Snapshot = struct {
    refs: std.atomic.Value(u32) = .init(1),
    /// Owns everything here, even this struct.
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    stamp: Stamp,
    /// False when we read it right after it changed.
    /// One more change could hide behind the same stamp then, so we read it once more later.
    settled: bool,
    used: u64 = 0,
    /// Rough memory use.
    bytes: usize = 0,
    data: []const u8 = "",
    items: []const DirItem = &.{},

    fn release(self: *Snapshot) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        var arena = self.arena;
        arena.deinit();
    }
};

/// Snapshots that one request is using. They stay alive until `release`.
pub const Held = struct {
    list: std.ArrayList(*Snapshot) = .empty,
    /// A folder that macOS didn't let us open, or empty.
    denied: []const u8 = "",

    pub fn release(self: *Held) void {
        for (self.list.items) |snap| snap.release();
        self.list = .empty;
    }
};

pub const FsCache = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    slots: std.StringHashMapUnmanaged(*Snapshot) = .empty,
    bytes: usize = 0,
    tick: u64 = 0,
    /// A file that just changed is always read again. Some disks only store the
    /// change time in seconds, so we would miss a second change right after it.
    settle_ns: i96 = 2 * std.time.ns_per_s,

    pub fn deinit(self: *FsCache) void {
        var it = self.slots.valueIterator();
        while (it.next()) |snap| snap.*.release();
        self.slots.deinit(self.gpa);
    }

    /// Null when the file can't be read. The text is valid until `held` is released.
    /// `arena` only holds the list in `held`.
    pub fn file(self: *FsCache, io: Io, arena: Allocator, held: *Held, path: []const u8) ?[]const u8 {
        return (self.get(io, arena, held, path, false) orelse return null).data;
    }

    /// The names in a folder, or null when it can't be read.
    pub fn dir(self: *FsCache, io: Io, arena: Allocator, held: *Held, path: []const u8) ?[]const DirItem {
        return (self.get(io, arena, held, path, true) orelse return null).items;
    }

    fn get(self: *FsCache, io: Io, arena: Allocator, held: *Held, path: []const u8, want_dir: bool) ?*Snapshot {
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
            if (err == error.PermissionDenied) noteDenied(arena, held, path, want_dir);
            return null;
        };
        // Only read plain files. A named pipe would wait forever.
        if (st.kind != @as(Io.File.Kind, if (want_dir) .directory else .file)) return null;
        if (!want_dir and st.size > max_file_bytes) return null;
        const stamp: Stamp = .{ .inode = st.inode, .size = st.size, .mtime = st.mtime };
        held.list.ensureUnusedCapacity(arena, 1) catch return null;
        const settled = Io.Clock.real.now(io).nanoseconds - st.mtime.nanoseconds >= self.settle_ns;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.slots.get(path)) |snap| {
                if (settled and snap.settled and std.meta.eql(snap.stamp, stamp)) {
                    self.tick += 1;
                    snap.used = self.tick;
                    _ = snap.refs.fetchAdd(1, .monotonic);
                    held.list.appendAssumeCapacity(snap);
                    return snap;
                }
            }
        }
        // New or changed. Reading can be slow, so do it outside the lock.
        const fresh = load(self.gpa, io, path, stamp, settled, want_dir) orelse {
            if (notAllowed(io, path, want_dir)) noteDenied(arena, held, path, want_dir);
            return null;
        };
        // The caller gets the reference that `load` made.
        held.list.appendAssumeCapacity(fresh);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.keep(fresh);
        return fresh;
    }

    /// Replaces an older snapshot of the same path.
    fn keep(self: *FsCache, fresh: *Snapshot) void {
        if (self.slots.fetchRemove(fresh.path)) |old| self.forget(old.value);
        while (self.slots.count() >= max_slots or (self.bytes + fresh.bytes > max_bytes and self.slots.count() > 0)) self.dropOldest();
        // The key lives as long as the snapshot.
        self.slots.put(self.gpa, fresh.path, fresh) catch return;
        self.bytes += fresh.bytes;
        self.tick += 1;
        fresh.used = self.tick;
        _ = fresh.refs.fetchAdd(1, .monotonic);
    }

    fn dropOldest(self: *FsCache) void {
        var oldest: ?*Snapshot = null;
        var it = self.slots.valueIterator();
        while (it.next()) |snap| {
            if (oldest == null or snap.*.used < oldest.?.used) oldest = snap.*;
        }
        const snap = oldest orelse return;
        _ = self.slots.remove(snap.path);
        self.forget(snap);
    }

    /// Drops it from the cache. A request that still reads it keeps it alive.
    fn forget(self: *FsCache, snap: *Snapshot) void {
        self.bytes -= snap.bytes;
        snap.release();
    }
};

/// True when macOS says "Operation not permitted". A folder with no read bit gives
/// another error, and a new daemon couldn't open that one either.
fn notAllowed(io: Io, path: []const u8, is_dir: bool) bool {
    if (!platform.is_mac) return false;
    if (is_dir) {
        var folder = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return err == error.PermissionDenied;
        folder.close(io);
    } else {
        var file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| return err == error.PermissionDenied;
        file.close(io);
    }
    return false;
}

/// Only the first one of a request. For a file it's the folder of the file.
fn noteDenied(arena: Allocator, held: *Held, path: []const u8, is_dir: bool) void {
    if (!platform.is_mac or held.denied.len > 0) return;
    const dir = if (is_dir) path else std.fs.path.dirname(path) orelse return;
    held.denied = arena.dupe(u8, dir) catch "";
}

fn load(gpa: Allocator, io: Io, path: []const u8, stamp: Stamp, settled: bool, want_dir: bool) ?*Snapshot {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    const arena = arena_state.allocator();
    const snap = loadInto(arena, io, path, stamp, settled, want_dir) catch {
        arena_state.deinit();
        return null;
    };
    snap.bytes = arena_state.queryCapacity();
    // Copy this last, because every allocation above changed the arena.
    snap.arena = arena_state;
    return snap;
}

fn loadInto(arena: Allocator, io: Io, path: []const u8, stamp: Stamp, settled: bool, want_dir: bool) !*Snapshot {
    const snap = try arena.create(Snapshot);
    snap.* = .{ .arena = undefined, .path = try arena.dupe(u8, path), .stamp = stamp, .settled = settled };
    if (want_dir) {
        snap.items = scanDir(arena, io, path) orelse return error.Unreadable;
    } else {
        snap.data = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
    }
    return snap;
}

/// The names in a folder, sorted without looking at upper and lower case.
/// Null when the folder can't be read.
pub fn scanDir(arena: Allocator, io: Io, path: []const u8) ?[]const DirItem {
    var folder = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer folder.close(io);
    var out: std.ArrayList(DirItem) = .empty;
    var it = folder.iterate();
    var count: usize = 0;
    while (it.next(io) catch null) |entry| {
        count += 1;
        if (count > max_dir_entries) break;
        if (entry.name.len == 0) continue;
        var is_dir = entry.kind == .directory;
        if (entry.kind == .sym_link or entry.kind == .unknown) {
            // A link to a folder counts as a folder. Some disks also don't say what an entry is.
            if (folder.statFile(io, entry.name, .{})) |st| is_dir = st.kind == .directory else |_| {}
        }
        const name = arena.dupe(u8, entry.name) catch return null;
        out.append(arena, .{ .name = name, .is_dir = is_dir }) catch return null;
    }
    // Sorted here once, and not for every key press in the menu.
    std.mem.sort(DirItem, out.items, {}, struct {
        fn lt(_: void, a: DirItem, b: DirItem) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lt);
    return out.items;
}

const Fixture = struct {
    test_dir: TestDir,
    cache: FsCache,
    held: Held = .{},

    fn init() !Fixture {
        // The tests read files right after writing them.
        return .{ .test_dir = try .init(), .cache = .{ .gpa = testing.allocator, .settle_ns = 0 } };
    }

    fn deinit(self: *Fixture) void {
        self.held.release();
        self.cache.deinit();
        self.test_dir.deinit();
    }

    fn write(self: *Fixture, name: []const u8, data: []const u8) !void {
        try self.test_dir.write(name, data);
    }

    fn path(self: *Fixture, name: []const u8) ![]const u8 {
        return self.test_dir.path(name);
    }

    fn file(self: *Fixture, name: []const u8) !?[]const u8 {
        return self.cache.file(testing.io, self.test_dir.arena.allocator(), &self.held, try self.path(name));
    }

    fn dir(self: *Fixture, name: []const u8) !?[]const DirItem {
        return self.cache.dir(testing.io, self.test_dir.arena.allocator(), &self.held, try self.path(name));
    }
};

fn has(items: []const DirItem, name: []const u8, is_dir: bool) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.name, name)) return item.is_dir == is_dir;
    }
    return false;
}

test "a file is read once, and again when it changed" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("a.txt", "one");

    const first = (try f.file("a.txt")).?;
    try testing.expectEqualStrings("one", first);
    // The same pointer, so it wasn't read again.
    try testing.expect(first.ptr == (try f.file("a.txt")).?.ptr);

    try f.write("a.txt", "three!");
    try testing.expectEqualStrings("three!", (try f.file("a.txt")).?);
    // The old text is still valid for the request that holds it.
    try testing.expectEqualStrings("one", first);

    try testing.expect(try f.file("none.txt") == null);
    // A folder isn't a file.
    try testing.expect(try f.file("") == null);
}

test "a folder listing sees new files" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("b.txt", "x");
    try f.test_dir.tmp.dir.createDirPath(testing.io, "sub");

    const first = (try f.dir("")).?;
    try testing.expectEqual(@as(usize, 2), first.len);
    try testing.expect(has(first, "b.txt", false));
    try testing.expect(has(first, "sub", true));
    try testing.expect(first.ptr == (try f.dir("")).?.ptr);

    // The change time only moves every 16 ms on Windows.
    try testing.io.sleep(.fromMilliseconds(50), .awake);
    try f.write("c.txt", "x");
    const second = (try f.dir("")).?;
    try testing.expectEqual(@as(usize, 3), second.len);
    try testing.expect(has(second, "c.txt", false));

    // A file isn't a folder.
    try testing.expect(try f.dir("b.txt") == null);
    try testing.expect(try f.dir("none") == null);
}

test "a file that changed a moment ago is read again" {
    var f = try Fixture.init();
    defer f.deinit();
    f.cache.settle_ns = 60 * std.time.ns_per_s;
    try f.write("a.txt", "one");
    const first = (try f.file("a.txt")).?;
    const again = (try f.file("a.txt")).?;
    try testing.expectEqualStrings("one", again);
    try testing.expect(first.ptr != again.ptr);

    // Later the stamp is still the same, but a second change could hide behind it.
    // So it's read one more time, and only then kept.
    f.cache.settle_ns = 0;
    const later = (try f.file("a.txt")).?;
    try testing.expect(again.ptr != later.ptr);
    try testing.expect(later.ptr == (try f.file("a.txt")).?.ptr);
}

test "a folder that is missing or closed is not one that macOS refused" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("closed/a.txt", "x");
    var folder = try Io.Dir.cwd().openDir(testing.io, try f.path("closed"), .{ .iterate = true });
    defer folder.close(testing.io);
    // No read bit: a new daemon couldn't open it either.
    try folder.setPermissions(testing.io, .fromMode(0o300));
    defer folder.setPermissions(testing.io, .fromMode(0o700)) catch {};

    // Not checked: root can read it anyway.
    _ = try f.dir("closed");
    try testing.expect(try f.dir("gone") == null);
    try testing.expect(try f.file("gone/a.txt") == null);
    try testing.expectEqualStrings("", f.held.denied);
}

test "the cache stays small" {
    var f = try Fixture.init();
    defer f.deinit();
    var name_buf: [32]u8 = undefined;
    for (0..160) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "f{d}.txt", .{i});
        try f.write(name, "x");
        try testing.expectEqualStrings("x", (try f.file(name)).?);
        // Each request releases what it read.
        f.held.release();
    }
    try testing.expect(f.cache.slots.count() <= 128);
    // The newest are still cached, the oldest are gone.
    try testing.expect(f.cache.slots.contains(try f.path("f159.txt")));
    try testing.expect(!f.cache.slots.contains(try f.path("f0.txt")));
}

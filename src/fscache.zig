//! Small files and folder listings, kept in memory.
//!
//! Opening a file is slow on some Macs, because security tools check every open.
//! Reading its change time is about 200 times faster there. So we check that on
//! every key press, and only read again when the file changed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// We stop reading a folder after this many names.
pub const max_dir_entries = 5000;
/// We don't read bigger files.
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

/// One cached file or folder listing.
const Snapshot = struct {
    refs: std.atomic.Value(u32) = .init(1),
    /// Owns everything here, even this struct.
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    stamp: Stamp,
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
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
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
                if (settled and std.meta.eql(snap.stamp, stamp)) {
                    self.tick += 1;
                    snap.used = self.tick;
                    _ = snap.refs.fetchAdd(1, .monotonic);
                    held.list.appendAssumeCapacity(snap);
                    return snap;
                }
            }
        }
        // New or changed. Reading can be slow, so do it outside the lock.
        const fresh = load(self.gpa, io, path, stamp, want_dir) orelse return null;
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

fn load(gpa: Allocator, io: Io, path: []const u8, stamp: Stamp, want_dir: bool) ?*Snapshot {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    const arena = arena_state.allocator();
    const snap = loadInto(arena, io, path, stamp, want_dir) catch {
        arena_state.deinit();
        return null;
    };
    snap.bytes = arena_state.queryCapacity();
    // Copy this last, because every allocation above changed the arena.
    snap.arena = arena_state;
    return snap;
}

fn loadInto(arena: Allocator, io: Io, path: []const u8, stamp: Stamp, want_dir: bool) !*Snapshot {
    const snap = try arena.create(Snapshot);
    snap.* = .{ .arena = undefined, .path = try arena.dupe(u8, path), .stamp = stamp };
    if (want_dir) {
        snap.items = scanDir(arena, io, path) orelse return error.Unreadable;
    } else {
        snap.data = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
    }
    return snap;
}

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
    return out.items;
}

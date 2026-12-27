const std = @import("std");
const testing = std.testing;
const platform = @import("platform.zig");
const Io = std.Io;
const fscache = @import("fscache.zig");
const FsCache = fscache.FsCache;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    cache: FsCache,
    held: fscache.Held = .{},
    root: []const u8 = "",

    fn init() !Fixture {
        var f: Fixture = .{
            .tmp = testing.tmpDir(.{}),
            .arena = std.heap.ArenaAllocator.init(testing.allocator),
            // The tests read files right after writing them.
            .cache = .{ .gpa = testing.allocator, .settle_ns = 0 },
        };
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try f.tmp.dir.realPath(testing.io, &buf);
        f.root = try f.arena.allocator().dupe(u8, platform.plainSlashes(buf[0..n]));
        return f;
    }

    fn deinit(self: *Fixture) void {
        self.held.release();
        self.cache.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn path(self: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn file(self: *Fixture, name: []const u8) !?[]const u8 {
        return self.cache.file(testing.io, self.arena.allocator(), &self.held, try self.path(name));
    }

    fn dir(self: *Fixture, name: []const u8) !?[]const fscache.DirItem {
        return self.cache.dir(testing.io, self.arena.allocator(), &self.held, try self.path(name));
    }
};

fn has(items: []const fscache.DirItem, name: []const u8, is_dir: bool) bool {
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
    try f.tmp.dir.createDirPath(testing.io, "sub");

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

//! A folder for one test. It's gone after the test.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const platform = @import("platform.zig");

pub const TestDir = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The full path of the folder.
    root: []const u8 = "",

    pub fn init() !TestDir {
        var self: TestDir = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try self.tmp.dir.realPath(testing.io, &buf);
        self.root = try self.arena.allocator().dupe(u8, platform.plainSlashes(buf[0..n]));
        return self;
    }

    pub fn deinit(self: *TestDir) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Also makes the folders around the file.
    pub fn write(self: *TestDir, name: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(name)) |parent| try self.tmp.dir.createDirPath(testing.io, parent);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    pub fn path(self: *TestDir, name: []const u8) ![]const u8 {
        return platform.plainSlashes(try std.fs.path.join(self.arena.allocator(), &.{ self.root, name }));
    }
};

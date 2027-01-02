//! Reading and writing a whole file, the safe way.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const private_file = @import("paths.zig").private_file;
const TestDir = @import("test_dir.zig").TestDir;

pub const ReadError = error{ FileNotFound, Unreadable, OutOfMemory };

/// Only a plain file of at most `max` bytes. Reading a named pipe would wait forever.
pub fn readPlain(arena: Allocator, io: Io, path: []const u8, max: usize) ReadError![]u8 {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch |err| return if (err == error.FileNotFound) error.FileNotFound else error.Unreadable;
    if (st.kind != .file) return error.Unreadable;
    return cwd.readFileAlloc(io, path, arena, .limited(max)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.FileNotFound,
        else => error.Unreadable,
    };
}

/// Writes the whole file, only readable by the user. A crash can't leave half a file.
/// `sync` also covers a power cut, but it's slow, so not for a file we write all the time.
pub fn writePrivate(io: Io, path: []const u8, text: []const u8, sync: bool) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = private_file });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, text, 0);
    if (sync) try file.file.sync(io);
    try file.replace(io);
}

/// Writes only when the text changed.
pub fn writeChanged(gpa: Allocator, io: Io, path: []const u8, text: []const u8) !void {
    if (Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20))) |current| {
        defer gpa.free(current);
        if (std.mem.eql(u8, current, text)) return;
    } else |_| {}
    try writePrivate(io, path, text, true);
}

test "a file is written and read back, a folder is not read" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const arena = dir.arena.allocator();
    const path = try dir.path("a.txt");

    try testing.expectError(error.FileNotFound, readPlain(arena, testing.io, path, 100));
    try writePrivate(testing.io, path, "one", false);
    try writeChanged(testing.allocator, testing.io, path, "one");
    try writeChanged(testing.allocator, testing.io, path, "three");
    try testing.expectEqualStrings("three", try readPlain(arena, testing.io, path, 100));

    try testing.expectError(error.Unreadable, readPlain(arena, testing.io, path, 2));
    try testing.expectError(error.Unreadable, readPlain(arena, testing.io, dir.root, 100));
}

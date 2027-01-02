//! Reads the lines of a history file in pieces. The file can be big, so it's never in memory as a whole.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// We read a file in pieces of this size.
const piece = 64 * 1024;

pub const Lines = struct {
    /// What we have and didn't return yet.
    rest: []const u8,
    /// This much of `rest` has no newline.
    seen: usize = 0,
    ended: bool = false,
    from: union(enum) { text: []const u8, file: File },

    const File = struct {
        io: Io,
        gpa: Allocator,
        file: Io.File,
        buf: []u8,
        /// The part that we read.
        start: u64,
        end: u64,
        at: u64,
    };

    pub fn ofText(text: []const u8) Lines {
        return .{ .rest = text, .from = .{ .text = text } };
    }

    /// The last `max` bytes of a file, from a full line on.
    pub fn open(io: Io, gpa: Allocator, path: []const u8, max: u64) !Lines {
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        const size = try file.length(io);
        const buf = try gpa.alloc(u8, piece);
        const start = size - @min(size, max);
        var self: Lines = .{ .rest = "", .from = .{ .file = .{ .io = io, .gpa = gpa, .file = file, .buf = buf, .start = start, .end = size, .at = start } } };
        // Not `buf`, because `rewind` can replace it with a bigger one.
        errdefer gpa.free(self.from.file.buf);
        try self.rewind();
        return self;
    }

    pub fn deinit(self: *Lines) void {
        switch (self.from) {
            .text => {},
            .file => |f| {
                f.file.close(f.io);
                f.gpa.free(f.buf);
            },
        }
    }

    /// True when the file was too big and we skipped its start.
    pub fn isCut(self: *const Lines) bool {
        return self.from == .file and self.from.file.start > 0;
    }

    /// Starts again with the first line.
    pub fn rewind(self: *Lines) Allocator.Error!void {
        self.seen = 0;
        self.ended = false;
        switch (self.from) {
            .text => |text| self.rest = text,
            .file => |*f| {
                self.rest = "";
                f.at = f.start;
                // We start in the middle of a line, so drop that part.
                if (f.start > 0) _ = try self.next();
            },
        }
    }

    /// The next line without its newline, or null at the end. Valid until the next call.
    /// After a newline at the end comes one more empty line.
    pub fn next(self: *Lines) Allocator.Error!?[]const u8 {
        while (true) {
            if (std.mem.indexOfScalarPos(u8, self.rest, self.seen, '\n')) |nl| {
                const line = self.rest[0..nl];
                self.rest = self.rest[nl + 1 ..];
                self.seen = 0;
                return line;
            }
            self.seen = self.rest.len;
            if (try self.more()) continue;
            if (self.ended) return null;
            self.ended = true;
            return self.rest;
        }
    }

    /// Reads the next piece. False at the end, and a read error is the end too.
    fn more(self: *Lines) Allocator.Error!bool {
        const f = switch (self.from) {
            .text => return false,
            .file => |*f| f,
        };
        if (f.at >= f.end) return false;
        const old = self.rest.len;
        if (old > f.buf.len / 2) {
            // A very long line.
            const bigger = try f.gpa.alloc(u8, f.buf.len * 2);
            @memcpy(bigger[0..old], self.rest);
            f.gpa.free(f.buf);
            f.buf = bigger;
        } else {
            std.mem.copyForwards(u8, f.buf, self.rest);
        }
        const want: usize = @intCast(@min(f.buf.len - old, f.end - f.at));
        const n = f.file.readPositionalAll(f.io, f.buf[old..][0..want], f.at) catch 0;
        f.at = if (n < want) f.end else f.at + n;
        self.rest = f.buf[0 .. old + n];
        return n > 0;
    }
};

test "a file in pieces has the same lines as its text" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..9000) |i| {
        try text.print(gpa, "line {d} of a file that is longer than a piece\n", .{i});
        if (i % 9 == 3) try text.append(gpa, '\n');
        // Longer than two pieces.
        if (i == 5000) try text.appendNTimes(gpa, 'x', piece * 2 + 7);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "h", .data = text.items });
    const path = try tmp.dir.realPathFileAlloc(io, "h", gpa);
    defer gpa.free(path);

    var file = try Lines.open(io, gpa, path, 1 << 30);
    defer file.deinit();
    try testing.expect(!file.isCut());
    for (0..2) |_| {
        var all = Lines.ofText(text.items);
        while (try all.next()) |line| try testing.expectEqualStrings(line, (try file.next()).?);
        try testing.expect(try file.next() == null);
        try file.rewind();
    }

    // This starts in the middle of a line, so that line is left out.
    var end = try Lines.open(io, gpa, path, 60);
    defer end.deinit();
    try testing.expect(end.isCut());
    try testing.expectEqualStrings("line 8999 of a file that is longer than a piece", (try end.next()).?);
    try testing.expectEqualStrings("", (try end.next()).?);
    try testing.expect(try end.next() == null);
}

test "open frees its buffer once when memory runs out" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // We start in a line that is longer than the buffer, so the buffer grows.
    const text: [piece * 3]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "h", .data = &text });
    const path = try tmp.dir.realPathFileAlloc(io, "h", testing.allocator);
    defer testing.allocator.free(path);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn open(gpa: Allocator, file: []const u8) !void {
            var lines = try Lines.open(testing.io, gpa, file, piece * 3 - 1);
            lines.deinit();
        }
    }.open, .{path});
}

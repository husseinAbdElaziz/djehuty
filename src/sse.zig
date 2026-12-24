//! Server-Sent Events parser.
//! Feed it bytes as they arrive. Ask for events until it returns null.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Event = struct {
    /// Value of the "event:" line. Empty when there was none.
    name: []const u8,
    /// All "data:" lines joined with a newline.
    data: []const u8,
};

pub const Parser = struct {
    buf: std.ArrayList(u8) = .empty,
    pos: usize = 0,
    name: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    /// True after an event was returned. The next call clears it first.
    emitted: bool = false,

    /// One event may not be bigger than this.
    pub const max_event = 4 * 1024 * 1024;

    pub fn deinit(self: *Parser, gpa: Allocator) void {
        self.buf.deinit(gpa);
        self.name.deinit(gpa);
        self.data.deinit(gpa);
    }

    pub fn feed(self: *Parser, gpa: Allocator, bytes: []const u8) error{ OutOfMemory, EventTooLarge }!void {
        // Drop the part we already read.
        if (self.pos > 0 and self.pos >= self.buf.items.len / 2) {
            const rest = self.buf.items[self.pos..];
            std.mem.copyForwards(u8, self.buf.items[0..rest.len], rest);
            self.buf.items.len = rest.len;
            self.pos = 0;
        }
        if (self.buf.items.len - self.pos + bytes.len > max_event) return error.EventTooLarge;
        try self.buf.appendSlice(gpa, bytes);
    }

    /// Next full event, or null when more bytes are needed.
    /// The slices are valid until the next call to `next` or `feed`.
    pub fn next(self: *Parser, gpa: Allocator) error{ OutOfMemory, EventTooLarge }!?Event {
        if (self.emitted) {
            self.name.clearRetainingCapacity();
            self.data.clearRetainingCapacity();
            self.has_data = false;
            self.emitted = false;
        }
        while (true) {
            const rest = self.buf.items[self.pos..];
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
            var line = rest[0..nl];
            self.pos += nl + 1;
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];

            if (line.len == 0) {
                // Blank line ends the event.
                if (self.has_data) {
                    self.emitted = true;
                    return .{ .name = self.name.items, .data = self.data.items };
                }
                self.name.clearRetainingCapacity();
                continue;
            }
            if (line[0] == ':') continue; // comment or keep-alive

            var field = line;
            var value: []const u8 = "";
            if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                field = line[0..colon];
                value = line[colon + 1 ..];
                if (value.len > 0 and value[0] == ' ') value = value[1..];
            }
            if (std.mem.eql(u8, field, "data")) {
                if (self.data.items.len + value.len > max_event) return error.EventTooLarge;
                if (self.has_data) try self.data.append(gpa, '\n');
                try self.data.appendSlice(gpa, value);
                self.has_data = true;
            } else if (std.mem.eql(u8, field, "event")) {
                self.name.clearRetainingCapacity();
                try self.name.appendSlice(gpa, value);
            }
            // "id" and "retry" are not needed.
        }
    }
};

test "one event split over many chunks" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);

    try p.feed(gpa, "event: content_block_delta\nda");
    try std.testing.expect(try p.next(gpa) == null);
    try p.feed(gpa, "ta: {\"a\":1}\n");
    try std.testing.expect(try p.next(gpa) == null);
    try p.feed(gpa, "\n");
    const ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("content_block_delta", ev.name);
    try std.testing.expectEqualStrings("{\"a\":1}", ev.data);
    try std.testing.expect(try p.next(gpa) == null);
}

test "many events, crlf, comments, multi-line data" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);

    try p.feed(gpa, ": ping\r\n\r\ndata: one\r\n\r\ndata: a\ndata: b\n\ndata:[DONE]\n\n");
    var ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("", ev.name);
    try std.testing.expectEqualStrings("one", ev.data);
    ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("a\nb", ev.data);
    ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("[DONE]", ev.data);
    try std.testing.expect(try p.next(gpa) == null);
}

test "event name does not leak into the next event" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);
    try p.feed(gpa, "event: error\ndata: x\n\ndata: y\n\n");
    var ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("error", ev.name);
    ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("", ev.name);
    try std.testing.expectEqualStrings("y", ev.data);
}

test "too large event is refused" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);
    const chunk = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(chunk);
    @memset(chunk, 'x');
    var failed = false;
    for (0..8) |_| {
        p.feed(gpa, chunk) catch {
            failed = true;
            break;
        };
    }
    try std.testing.expect(failed);
}

test "fuzz sse" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);
    var buf: [128]u8 = undefined;
    var rounds: usize = 0;
    while (!smith.eos() and rounds < 32) : (rounds += 1) {
        const n = smith.valueRangeAtMost(u8, 0, buf.len);
        smith.bytes(buf[0..n]);
        try p.feed(gpa, buf[0..n]);
        while (try p.next(gpa)) |_| {}
    }
}

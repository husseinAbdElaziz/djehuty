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

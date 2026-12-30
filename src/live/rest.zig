//! Text that can go after the line, like the grey text.

const std = @import("std");
const sanitize = @import("../sanitize.zig");
const wire = @import("../wire.zig");

pub const Rest = struct {
    buf: [4096]u8 = undefined,
    from: usize = 0,
    to: usize = 0,

    pub fn text(self: *const Rest) []const u8 {
        return self.buf[self.from..self.to];
    }

    pub fn clear(self: *Rest) void {
        self.from = 0;
        self.to = 0;
    }

    /// The user typed `letters`. What's left still fits when the text starts with them.
    pub fn typed(self: *Rest, letters: []const u8) void {
        if (std.mem.startsWith(u8, self.text(), letters)) self.from += letters.len else self.clear();
    }

    /// `field` comes from the daemon. Empty when it's too long.
    pub fn set(self: *Rest, field: []const u8) void {
        var fba: std.heap.FixedBufferAllocator = .init(&self.buf);
        const new = clean(fba.allocator(), field) orelse "";
        self.from = 0;
        self.to = new.len;
        // `new` can be a part of this buffer.
        std.mem.copyForwards(u8, self.buf[0..new.len], new);
    }
};

/// Undoes the escapes and drops control characters. Null when there's no room left.
pub fn clean(gpa: std.mem.Allocator, field: []const u8) ?[]const u8 {
    return sanitize.inPlace(wire.unescape(gpa, field) catch return null);
}

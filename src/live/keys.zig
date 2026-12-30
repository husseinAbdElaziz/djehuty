//! The keys we use for suggestions, as what a terminal sends after Esc.

const std = @import("std");
const testing = std.testing;

pub const Key = enum { up, down, right, end, word };

pub const Found = union(enum) {
    key: Key,
    /// The start of one of our keys. Read one more byte.
    more,
    /// Not ours, so bash gets it.
    other,
};

const table = [_]struct { []const u8, Key }{
    .{ "[A", .up },    .{ "OA", .up },
    .{ "[B", .down },  .{ "OB", .down },
    .{ "[C", .right }, .{ "OC", .right },
    .{ "[F", .end },   .{ "OF", .end },
    .{ "[4~", .end },  .{ "f", .word },
};

/// The longest text in the table.
pub const max_len = 3;

/// `bytes` came after Esc.
pub fn find(bytes: []const u8) Found {
    var more = bytes.len == 0;
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], bytes)) return .{ .key = entry[1] };
        if (std.mem.startsWith(u8, entry[0], bytes)) more = true;
    }
    return if (more) .more else .other;
}

test "our keys, and all others go to bash" {
    try testing.expectEqual(Found{ .key = .up }, find("[A"));
    try testing.expectEqual(Found{ .key = .end }, find("[4~"));
    try testing.expectEqual(Found.more, find(""));
    try testing.expectEqual(Found.more, find("[4"));
    try testing.expectEqual(Found.other, find("[2"));
    try testing.expectEqual(Found.other, find("b"));
}

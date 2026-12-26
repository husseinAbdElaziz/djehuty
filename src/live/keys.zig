//! The keys that do something with a suggestion. What a terminal sends after Esc.

const std = @import("std");

pub const Key = enum { up, down, right, end, word };

pub const Found = union(enum) {
    key: Key,
    /// The start of one of our keys. Read one more byte.
    more,
    /// Not ours. It goes to bash as it is.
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

const std = @import("std");
const testing = std.testing;
const tail = @import("store.zig").tail;

test "tail keeps the newest lines" {
    try std.testing.expectEqualStrings("c\nd\n", tail("a\nb\nc\nd\n", 2));
    try std.testing.expectEqualStrings("a\nb\n", tail("a\nb\n", 5));
    try std.testing.expectEqualStrings("b", tail("a\nb", 1));
    try std.testing.expectEqualStrings("", tail("", 3));
}

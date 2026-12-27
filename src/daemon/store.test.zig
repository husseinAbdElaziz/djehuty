const std = @import("std");
const testing = std.testing;
const store = @import("store.zig");
const tail = store.tail;

test "tail keeps the newest lines" {
    try std.testing.expectEqualStrings("c\nd\n", tail("a\nb\nc\nd\n", 2));
    try std.testing.expectEqualStrings("a\nb\n", tail("a\nb\n", 5));
    try std.testing.expectEqualStrings("b", tail("a\nb", 1));
    try std.testing.expectEqualStrings("", tail("", 3));
}

test "the history file of a macOS Terminal tab isn't the zsh history" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(null, store.zshHistfile(&env));
    try env.put("HISTFILE", "");
    try testing.expectEqual(null, store.zshHistfile(&env));
    try env.put("HISTFILE", "/Users/me/.zsh_sessions/A1.historynew");
    try testing.expectEqual(null, store.zshHistfile(&env));
    try env.put("HISTFILE", "/Users/me/.my_history");
    try testing.expectEqualStrings("/Users/me/.my_history", store.zshHistfile(&env).?);
}

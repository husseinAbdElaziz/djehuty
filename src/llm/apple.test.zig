const std = @import("std");
const testing = std.testing;
const apple = @import("apple.zig");
const flatten = apple.flatten;
const Line = apple.Line;

test "flatten" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("hi", try flatten(arena, &.{.{ .role = .user, .content = "hi" }}));
    try std.testing.expectEqualStrings(
        "User: a\n\nAssistant: b\n\nUser: c\n\nAssistant:",
        try flatten(arena, &.{
            .{ .role = .user, .content = "a" },
            .{ .role = .assistant, .content = "b" },
            .{ .role = .user, .content = "c" },
        }),
    );
}

test "helper line parsing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const line = try std.json.parseFromSliceLeaky(Line, arena_state.allocator(), "{\"id\":3,\"delta\":\"ls\",\"new\":1}", .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(u32, 3), line.id.?);
    try std.testing.expectEqualStrings("ls", line.delta.?);
    try std.testing.expect(line.done == null);
}

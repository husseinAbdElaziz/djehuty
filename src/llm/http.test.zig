const std = @import("std");
const errorText = @import("http.zig").errorText;

test "errorText" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "authentication_error: invalid x-api-key",
        errorText(arena, "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}"),
    );
    try std.testing.expectEqualStrings("nope", errorText(arena, "{\"error\":\"nope\"}"));
    try std.testing.expectEqualStrings("bad gateway", errorText(arena, " bad gateway\n"));
    try std.testing.expectEqualStrings("{\"x\":1}", errorText(arena, "{\"x\":1}"));
}

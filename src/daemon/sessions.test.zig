const std = @import("std");
const testing = std.testing;
const Sessions = @import("sessions.zig").Sessions;

test "the last command of each shell is remembered" {
    const gpa = testing.allocator;
    var s: Sessions = .{};
    defer s.deinit(gpa);

    try testing.expect(s.last("100", 0) == null);
    try s.set(gpa, "100", 7, 0);
    try s.set(gpa, "200", 9, 0);
    try s.set(gpa, "100", 8, 0);
    try testing.expectEqual(@as(u32, 8), s.last("100", 0).?);
    try testing.expectEqual(@as(u32, 9), s.last("200", 0).?);

    // The history gave its commands new numbers. An old number is no good then.
    try testing.expect(s.last("100", 1) == null);

    // Null forgets.
    try s.set(gpa, "100", null, 0);
    try testing.expect(s.last("100", 0) == null);

    // A shell with no name, or a name that is no process id, is not kept.
    try s.set(gpa, "", 1, 0);
    const long: [40]u8 = @splat('x');
    try s.set(gpa, &long, 1, 0);
    try testing.expectEqual(@as(usize, 1), s.map.count());
}

test "shells that closed long ago make room" {
    const gpa = testing.allocator;
    var s: Sessions = .{};
    defer s.deinit(gpa);
    var buf: [16]u8 = undefined;
    for (0..100) |i| try s.set(gpa, try std.fmt.bufPrint(&buf, "{d}", .{i}), @intCast(i), 0);
    try testing.expect(s.map.count() <= 64);
    try testing.expectEqual(@as(u32, 99), s.last("99", 0).?);
    try testing.expect(s.last("0", 0) == null);
}

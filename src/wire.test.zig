const std = @import("std");
const testing = std.testing;
const wire = @import("wire.zig");
const max_fields = wire.max_fields;
const unescape = wire.unescape;
const split = wire.split;
const escape = wire.escape;

test "escape and unescape round trip" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const text = "echo \"a\tb\" \\\nnext line";
    try escape(gpa, &out, text);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\t') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\n') == null);
    const back = try unescape(gpa, out.items);
    defer gpa.free(back);
    try std.testing.expectEqualStrings(text, back);
}

test "a newer suggest line that already waits" {
    try testing.expect(wire.suggestWaits("s\t2\t/tmp\tgit st\n"));
    try testing.expect(wire.suggestWaits("x\t0\t/tmp\tls\ns\t3\t/tmp\tgi\nx"));
    // Not complete yet, or not a suggest line.
    try testing.expect(!wire.suggestWaits("s\t2\t/tmp\tgit"));
    try testing.expect(!wire.suggestWaits("x\t0\t/tmp\tls\nstat\n"));
    try testing.expect(!wire.suggestWaits(""));
}

test "escape drops control bytes" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try escape(gpa, &out, "ls\x1b[31m -la\x07\r");
    try std.testing.expectEqualStrings("ls[31m -la", out.items);
}

test "escape drops 8-bit controls and direction marks" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "s\t1\t");
    try escape(gpa, &out, "a\xc2\x9bb\xe2\x80\xaec\td");
    try std.testing.expectEqualStrings("s\t1\tabc\\td", out.items);
}

test "split keeps empty fields" {
    const f = split("s\t7\t\tgit st");
    try std.testing.expectEqual(@as(usize, 4), f.len);
    try std.testing.expectEqualStrings("s", f.get(0));
    try std.testing.expectEqualStrings("7", f.get(1));
    try std.testing.expectEqualStrings("", f.get(2));
    try std.testing.expectEqualStrings("git st", f.get(3));
    try std.testing.expectEqualStrings("", f.get(6));
}

test "unescape handles a trailing backslash" {
    const gpa = std.testing.allocator;
    const back = try unescape(gpa, "abc\\");
    defer gpa.free(back);
    try std.testing.expectEqualStrings("abc\\", back);
}

test "fuzz unescape and split" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var buf: [256]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    const input = buf[0..n];

    const f = split(input);
    try std.testing.expect(f.len >= 1 and f.len <= max_fields);

    var esc: std.ArrayList(u8) = .empty;
    defer esc.deinit(gpa);
    try escape(gpa, &esc, input);
    const back = try unescape(gpa, esc.items);
    defer gpa.free(back);
    try std.testing.expect(back.len <= input.len);
}

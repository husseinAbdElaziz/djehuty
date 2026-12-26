const std = @import("std");
const testing = std.testing;
const sanitize = @import("sanitize.zig");
const Filter = sanitize.Filter;
const inPlace = sanitize.inPlace;

test "cut never splits a letter" {
    try testing.expectEqualStrings("abc", sanitize.cut("abc", 10));
    try testing.expectEqualStrings("ab", sanitize.cut("abc", 2));
    // "é" is two bytes, "日" is three.
    try testing.expectEqualStrings("caf", sanitize.cut("café", 4));
    try testing.expectEqualStrings("café", sanitize.cut("café!", 5));
    try testing.expectEqualStrings("日", sanitize.cut("日本", 5));
    try testing.expectEqualStrings("", sanitize.cut("日本", 2));
    try testing.expectEqualStrings("", sanitize.cut("abc", 0));
}

fn expectClean(input: []const u8, want: []const u8) !void {
    // Whole text at once.
    var copy: [256]u8 = undefined;
    @memcpy(copy[0..input.len], input);
    try std.testing.expectEqualStrings(want, inPlace(copy[0..input.len]));

    // Every way to cut the text in two pieces must give the same result.
    for (0..input.len + 1) |cut| {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var f: Filter = .{};
        try f.feed(input[0..cut], &w);
        try f.feed(input[cut..], &w);
        try f.finish(&w);
        try std.testing.expectEqualStrings(want, w.buffered());
    }

    // One byte at a time.
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var f: Filter = .{};
    for (input) |c| try f.feed(&.{c}, &w);
    try f.finish(&w);
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "escape codes and control bytes are removed" {
    try expectClean("a\x1b]0;PWNED\x07b\r\nc\td", "a]0;PWNEDb\nc\td");
    try expectClean("\x1b[31mred\x1b[0m\x7f", "[31mred[0m");
}

test "8-bit controls are removed" {
    try expectClean("x\xc2\x9b31my", "x31my");
    try expectClean("caf\xc3\xa9 \xc2\xa9", "caf\xc3\xa9 \xc2\xa9");
}

test "direction overrides are removed, other text stays" {
    try expectClean("rm \xe2\x80\xaefdp.exe", "rm fdp.exe");
    try expectClean("a\xe2\x81\xa6b\xe2\x81\xa9c", "abc");
    try expectClean("dash \xe2\x80\x94 ok \xe2\x82\xac \xf0\x9f\x98\x80", "dash \xe2\x80\x94 ok \xe2\x82\xac \xf0\x9f\x98\x80");
    try expectClean("\xd9\x85\xd8\xb1\xd8\xad\xd8\xa8\xd8\xa7", "\xd9\x85\xd8\xb1\xd8\xad\xd8\xa8\xd8\xa7");
}

test "a letter that is cut at the very end is left out" {
    try expectClean("ok\xe2\x80", "ok");
    try expectClean("ok\xc2", "ok");
    try expectClean("\xe2\xe2\x80\xae!", "!");
    // One control byte after a cut letter must not get through.
    try expectClean("x\xe2\x1b", "x");
    try expectClean("x\xe2\x07y", "xy");
}

test "bytes that are left over can not form a new control" {
    // Take the inner mark away and the outer bytes would be C2 9B: the 8-bit ESC [.
    try expectClean("\xc2\xe2\x80\xaa\x9b2J", "2J");
    try expectClean("\xc2\xe2\x80\xe2\x80\xaa\xaa\x9b2J", "2J");
    // The same for the "reverse the text" mark.
    try expectClean("\xe2\x80\xe2\x80\xae\xae", "");
    // Bytes that are no letter at all.
    try expectClean("a\xffb\x80c\xc0\xafd", "abcd");
}

test "fuzz filter: pieces and whole agree" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    var input: [64]u8 = undefined;
    const n = smith.valueRangeAtMost(u8, 0, input.len);
    smith.bytes(input[0..n]);
    const cut = smith.valueRangeAtMost(u8, 0, n);

    var whole: [64]u8 = undefined;
    @memcpy(whole[0..n], input[0..n]);
    const want = inPlace(whole[0..n]);

    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var f: Filter = .{};
    try f.feed(input[0..cut], &w);
    try f.feed(input[cut..n], &w);
    try f.finish(&w);
    try std.testing.expectEqualStrings(want, w.buffered());
}

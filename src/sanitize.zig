//! Removes bytes that can control a terminal or hide what a command says.
//! Everything from a model or a server goes through here before we show it.
//!
//! It removes control bytes (ESC, BEL, CR ...), the 8-bit controls U+0080..U+009F,
//! the text direction marks U+202A..U+202E and U+2066..U+2069, and broken UTF-8.

const std = @import("std");
const testing = std.testing;

/// What to do with the bytes at s[i].
const Step = union(enum) {
    /// Write this many bytes.
    keep: usize,
    /// Skip this many bytes.
    drop: usize,
    /// The text ends in the middle of a letter, so we need more bytes.
    more,
};

/// Looks at one letter, which can have up to four bytes.
/// Drops bytes that aren't a letter, so what's left of one dropped letter can't join
/// the bytes next to it into a new control letter.
fn step(s: []const u8, i: usize) Step {
    const c = s[i];
    if (c < 0x80) {
        if (c == '\n' or c == '\t') return .{ .keep = 1 };
        return if (c < 0x20 or c == 0x7f) .{ .drop = 1 } else .{ .keep = 1 };
    }
    const len = std.unicode.utf8ByteSequenceLength(c) catch return .{ .drop = 1 };
    const have = @min(len, s.len - i);
    for (s[i + 1 ..][0 .. have - 1]) |b| {
        if (b & 0xC0 != 0x80) return .{ .drop = 1 };
    }
    if (have < len) return .more;
    const letter = std.unicode.utf8Decode(s[i..][0..len]) catch return .{ .drop = 1 };
    const bad = (letter >= 0x80 and letter <= 0x9F) or
        (letter >= 0x202A and letter <= 0x202E) or
        (letter >= 0x2066 and letter <= 0x2069);
    return if (bad) .{ .drop = len } else .{ .keep = len };
}

/// For text that arrives in pieces, where a letter can be split between two of them.
pub const Filter = struct {
    pending: [3]u8 = undefined,
    pending_len: usize = 0,

    pub fn feed(self: *Filter, input: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
        var rest = input;
        // Finish a letter that was cut by the last piece.
        while (self.pending_len > 0 and rest.len > 0) {
            var joined: [4]u8 = undefined;
            @memcpy(joined[0..self.pending_len], self.pending[0..self.pending_len]);
            joined[self.pending_len] = rest[0];
            const have = self.pending_len + 1;
            rest = rest[1..];
            self.pending_len = 0;
            switch (step(joined[0..have], 0)) {
                .more => {
                    @memcpy(self.pending[0..have], joined[0..have]);
                    self.pending_len = have;
                },
                .keep => |n| {
                    try out.writeAll(joined[0..n]);
                    try self.feed(joined[n..have], out);
                },
                // Only the first byte is bad, so look at the others again.
                .drop => |n| try self.feed(joined[n..have], out),
            }
        }
        var i: usize = 0;
        while (i < rest.len) {
            switch (step(rest, i)) {
                .more => {
                    const left = rest.len - i;
                    @memcpy(self.pending[0..left], rest[i..]);
                    self.pending_len = left;
                    return;
                },
                .keep => |n| {
                    try out.writeAll(rest[i..][0..n]);
                    i += n;
                },
                .drop => |n| i += n,
            }
        }
    }

    /// Call at the end. Drops a letter that never finished.
    pub fn finish(self: *Filter, out: *std.Io.Writer) std.Io.Writer.Error!void {
        _ = out;
        self.pending_len = 0;
    }
};

/// The first `max` bytes of `text`, without cutting a letter in half.
pub fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    // The later bytes of a letter all look like 10xxxxxx. Step back to its first byte.
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

/// Returns the part of `buf` that was kept.
pub fn inPlace(buf: []u8) []u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < buf.len) {
        switch (step(buf, i)) {
            // The text ends in the middle of a letter, so drop the rest.
            .more => break,
            .keep => |n| {
                std.mem.copyForwards(u8, buf[w..][0..n], buf[i..][0..n]);
                w += n;
                i += n;
            },
            .drop => |n| i += n,
        }
    }
    return buf[0..w];
}

test "cut never splits a letter" {
    try testing.expectEqualStrings("abc", cut("abc", 10));
    try testing.expectEqualStrings("ab", cut("abc", 2));
    // "é" is two bytes, "日" is three.
    try testing.expectEqualStrings("caf", cut("café", 4));
    try testing.expectEqualStrings("café", cut("café!", 5));
    try testing.expectEqualStrings("日", cut("日本", 5));
    try testing.expectEqualStrings("", cut("日本", 2));
    try testing.expectEqualStrings("", cut("abc", 0));
}

fn expectClean(input: []const u8, want: []const u8) !void {
    // Whole text at once.
    var copy: [256]u8 = undefined;
    @memcpy(copy[0..input.len], input);
    try std.testing.expectEqualStrings(want, inPlace(copy[0..input.len]));

    // Every way to cut the text in two pieces must give the same result.
    for (0..input.len + 1) |at| {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var f: Filter = .{};
        try f.feed(input[0..at], &w);
        try f.feed(input[at..], &w);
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
    // Without the inner mark the outer bytes would be C2 9B, the 8-bit ESC [.
    try expectClean("\xc2\xe2\x80\xaa\x9b2J", "2J");
    try expectClean("\xc2\xe2\x80\xe2\x80\xaa\xaa\x9b2J", "2J");
    // The same for the text direction mark.
    try expectClean("\xe2\x80\xe2\x80\xae\xae", "");
    // Broken UTF-8.
    try expectClean("a\xffb\x80c\xc0\xafd", "abcd");
}

test "fuzz filter: pieces and whole agree" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    var input: [64]u8 = undefined;
    const n = smith.valueRangeAtMost(u8, 0, input.len);
    smith.bytes(input[0..n]);
    const at = smith.valueRangeAtMost(u8, 0, n);

    var whole: [64]u8 = undefined;
    @memcpy(whole[0..n], input[0..n]);
    const want = inPlace(whole[0..n]);

    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var f: Filter = .{};
    try f.feed(input[0..at], &w);
    try f.feed(input[at..n], &w);
    try f.finish(&w);
    try std.testing.expectEqualStrings(want, w.buffered());
}

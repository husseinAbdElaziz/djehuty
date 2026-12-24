//! Remove bytes that can drive a terminal or hide what a command says.
//! Everything that comes from a model or a server goes through here before it is shown.
//!
//! Removed: control bytes (ESC, BEL, CR ...), the 8-bit controls U+0080..U+009F,
//! and the "reverse the text direction" marks U+202A..U+202E and U+2066..U+2069.

const std = @import("std");

/// How many bytes at s[i] form something to drop. 0 means: keep s[i].
/// Returns null when the text ends in the middle of a sequence we must look at.
fn badLen(s: []const u8, i: usize) ?usize {
    const c = s[i];
    if (c == '\n' or c == '\t') return 0;
    if (c < 0x20 or c == 0x7f) return 1;
    if (c == 0xC2) {
        if (i + 1 >= s.len) return null;
        return if (s[i + 1] >= 0x80 and s[i + 1] <= 0x9F) 2 else 0;
    }
    if (c == 0xE2) {
        if (i + 2 >= s.len) return null;
        const b1 = s[i + 1];
        const b2 = s[i + 2];
        if (b1 == 0x80 and b2 >= 0xAA and b2 <= 0xAE) return 3;
        if (b1 == 0x81 and b2 >= 0xA6 and b2 <= 0xA9) return 3;
        return 0;
    }
    return 0;
}

/// For text that arrives in pieces. A sequence may be cut between two pieces.
pub const Filter = struct {
    pending: [2]u8 = undefined,
    pending_len: usize = 0,

    pub fn feed(self: *Filter, input: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
        var rest = input;
        // Finish a sequence that was cut by the last piece.
        while (self.pending_len > 0 and rest.len > 0) {
            var joined: [3]u8 = undefined;
            @memcpy(joined[0..self.pending_len], self.pending[0..self.pending_len]);
            joined[self.pending_len] = rest[0];
            const have = self.pending_len + 1;
            rest = rest[1..];
            if (badLen(joined[0..have], 0)) |n| {
                self.pending_len = 0;
                if (n == 0) {
                    // Harmless: write the first byte and look at the others again.
                    try out.writeByte(joined[0]);
                    try self.feed(joined[1..have], out);
                }
            } else {
                self.pending[0] = joined[0];
                self.pending[1] = joined[1];
                self.pending_len = have;
            }
        }
        var i: usize = 0;
        while (i < rest.len) {
            const n = badLen(rest, i) orelse {
                const left = rest.len - i;
                @memcpy(self.pending[0..left], rest[i..]);
                self.pending_len = left;
                return;
            };
            if (n == 0) {
                try out.writeByte(rest[i]);
                i += 1;
            } else {
                i += n;
            }
        }
    }

    /// Call at the end. A cut sequence that never finished is harmless.
    pub fn finish(self: *Filter, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeAll(self.pending[0..self.pending_len]);
        self.pending_len = 0;
    }
};

/// Clean a whole text in place. Returns the kept part of `buf`.
pub fn inPlace(buf: []u8) []u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < buf.len) {
        const n = badLen(buf, i) orelse {
            // Cut at the end: keep the bytes, they do nothing alone.
            while (i < buf.len) : (i += 1) {
                buf[w] = buf[i];
                w += 1;
            }
            break;
        };
        if (n == 0) {
            buf[w] = buf[i];
            w += 1;
            i += 1;
        } else {
            i += n;
        }
    }
    return buf[0..w];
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

test "a cut sequence at the very end is kept as is" {
    try expectClean("ok\xe2\x80", "ok\xe2\x80");
    try expectClean("ok\xc2", "ok\xc2");
    try expectClean("\xe2\xe2\x80\xae!", "\xe2!");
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

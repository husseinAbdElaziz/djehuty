//! Remove bytes that can drive a terminal or hide what a command says.
//! Everything that comes from a model or a server goes through here before it is shown.
//!
//! Removed: control bytes (ESC, BEL, CR ...), the 8-bit controls U+0080..U+009F,
//! the "reverse the text direction" marks U+202A..U+202E and U+2066..U+2069,
//! and every byte that is not part of a real letter (broken UTF-8).

const std = @import("std");

/// What to do with the bytes at s[i].
const Step = union(enum) {
    /// Good text: write this many bytes.
    keep: usize,
    /// Leave this many bytes out.
    drop: usize,
    /// The text ends in the middle of a letter. More bytes are needed to tell.
    more,
};

/// Look at one letter. A letter can take up to four bytes.
/// Bytes that form no letter are dropped. So what is left of one dropped letter
/// can never join the bytes next to it into a new control letter.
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

/// For text that arrives in pieces. A letter may be cut between two pieces.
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
                // The first byte is bad: look at the others again.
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

    /// Call at the end. A letter that never finished is left out.
    pub fn finish(self: *Filter, out: *std.Io.Writer) std.Io.Writer.Error!void {
        _ = out;
        self.pending_len = 0;
    }
};

/// The start of `text`, at most `max` bytes long.
/// A letter that takes several bytes is never cut in half.
pub fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    // The later bytes of a letter all look like 10xxxxxx. Step back to its first byte.
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

/// Clean a whole text in place. Returns the kept part of `buf`.
pub fn inPlace(buf: []u8) []u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < buf.len) {
        switch (step(buf, i)) {
            // The text ends inside a letter: the rest is left out.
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

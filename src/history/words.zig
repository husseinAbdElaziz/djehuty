//! Words and URLs you typed before, for the menu.

const std = @import("std");
const testing = std.testing;
const history = @import("../history.zig");
const Entry = history.Entry;
const History = history.History;
const Query = history.Query;
const urls_mod = @import("urls.zig");
const helpers = @import("test_helpers.zig");
const run = helpers.run;

/// A word that came next in past commands.
pub const Word = struct {
    text: []const u8,
    w: f32,
    /// How many times it was typed at this place.
    uses: u32,
};

/// The next part of a URL you used before, with what is typed in front. See History.urlParts.
pub const UrlPart = struct {
    text: []const u8,
    w: f32,
};

/// The words that came next in past commands, with their weight. See History.words.
/// It also collects the heaviest full commands on the way, see `lines`.
pub const WordIter = struct {
    h: *History,
    i: usize,
    hi: usize,
    at: usize,
    /// Length of the line that was asked about.
    line_len: usize,
    top: [max_lines]*const Entry = undefined,
    top_w: [max_lines]f32 = undefined,
    n_top: usize = 0,

    /// More than the menu shows, because some of them can't work in this folder.
    pub const max_lines = 8;

    pub fn next(self: *WordIter) ?Word {
        const ids = self.h.order.items;
        while (self.i < self.hi) {
            const e = &self.h.entries.items[ids[self.i]];
            const text = wordAt(e.cmd, self.at);
            var w = self.h.weight(e);
            var uses = e.count;
            self.note(e, w);
            self.i += 1;
            // The list is sorted, so commands with the same word are next to each other.
            while (self.i < self.hi) : (self.i += 1) {
                const other = &self.h.entries.items[ids[self.i]];
                if (!std.mem.eql(u8, wordAt(other.cmd, self.at), text)) break;
                const other_w = self.h.weight(other);
                self.note(other, other_w);
                w += other_w;
                uses +|= other.count;
            }
            if (text.len > 0) return .{ .text = text, .w = w, .uses = uses };
        }
        return null;
    }

    fn note(self: *WordIter, e: *const Entry, w: f32) void {
        if (e.cmd.len <= self.line_len) return;
        if (self.n_top == max_lines and w <= self.top_w[max_lines - 1]) return;
        // Insert in order, the list is tiny.
        var at: usize = @min(self.n_top, max_lines - 1);
        while (at > 0 and self.top_w[at - 1] < w) : (at -= 1) {
            self.top_w[at] = self.top_w[at - 1];
            self.top[at] = self.top[at - 1];
        }
        self.top_w[at] = w;
        self.top[at] = e;
        if (self.n_top < max_lines) self.n_top += 1;
    }

    /// The heaviest commands longer than the line, heaviest first.
    /// Only complete after `next` returned null.
    pub fn lines(self: *const WordIter, out: *[max_lines][]const u8) [][]const u8 {
        for (self.top[0..self.n_top], out[0..self.n_top]) |e, *line| line.* = e.cmd;
        return out[0..self.n_top];
    }
};

/// The words that came next in past commands that start with `line`.
/// The word under the cursor starts at `word_at`.
pub fn words(self: *History, line: []const u8, word_at: usize, q: Query) WordIter {
    const r = self.range(line);
    self.prime(q);
    return .{ .h = self, .i = r.lo, .hi = r.hi, .at = @min(word_at, line.len), .line_len = line.len };
}

/// The next parts of the URLs that start with `typed`: the host, then one folder at a time.
/// The most used first. Returns how many are in `out`.
pub fn urlParts(self: *History, typed: []const u8, q: Query, out: []UrlPart) usize {
    std.debug.assert(self.sorted);
    const refs = self.urls.list.items;
    const r = self.urls.range(self.entries.items, typed);
    self.prime(q);
    var n: usize = 0;
    var i = r.lo;
    while (i < r.hi) {
        const url = urls_mod.text(self.entries.items, refs[i]);
        const part = url[0..urls_mod.partEnd(url, typed.len)];
        var w: f32 = 0;
        // The list is sorted, so URLs with the same part are next to each other.
        while (i < r.hi) : (i += 1) {
            const other = urls_mod.text(self.entries.items, refs[i]);
            if (!std.mem.eql(u8, other[0..urls_mod.partEnd(other, typed.len)], part)) break;
            w += self.weight(&self.entries.items[refs[i].id]);
        }
        // Nothing new to add.
        if (part.len == typed.len) continue;
        if (n == out.len and w <= out[n - 1].w) continue;
        var at: usize = @min(n, out.len - 1);
        while (at > 0 and out[at - 1].w < w) : (at -= 1) out[at] = out[at - 1];
        out[at] = .{ .text = part, .w = w };
        if (n < out.len) n += 1;
    }
    return n;
}

fn wordAt(cmd: []const u8, at: usize) []const u8 {
    if (at >= cmd.len) return "";
    const rest = cmd[at..];
    return rest[0 .. std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len];
}

test "words, and the heaviest lines on the way" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "git status", "");
    _ = try run(&h, "git push origin main", "");
    _ = try run(&h, "git stash", "");
    _ = try run(&h, "git stash pop", "");
    _ = try run(&h, "ls -la", "");
    _ = try run(&h, "git status", "");

    var out: [WordIter.max_lines][]const u8 = undefined;
    var all = h.words("git ", 4, .{});
    while (all.next()) |_| {}
    const lines = all.lines(&out);
    try testing.expectEqual(@as(usize, 4), lines.len);
    try testing.expectEqualStrings("git status", lines[0]);
    try testing.expectEqualStrings("git stash pop", lines[1]);
    var none = h.words("zz", 0, .{});
    while (none.next()) |_| {}
    try testing.expectEqual(@as(usize, 0), none.lines(&out).len);

    // "stash" and "stash pop" are the same next word.
    var it = h.words("git s", 4, .{});
    const stash = it.next().?;
    try testing.expectEqualStrings("stash", stash.text);
    const status = it.next().?;
    try testing.expectEqualStrings("status", status.text);
    try testing.expect(it.next() == null);
    try testing.expect(status.w > stash.w);
    // The first word works too.
    var first = h.words("l", 0, .{});
    try testing.expectEqualStrings("ls", first.next().?.text);
}

test "URL parts: the host, then one folder at a time" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try run(&h, "curl -s https://api.example.com/v1/users/42 | jq .", "");
    _ = try run(&h, "curl -X POST 'https://api.example.com/v1/orders?token=abc&x=1'", "");
    _ = try run(&h, "http GET http://localhost:3000/health", "");
    _ = try run(&h, "git clone https://github.com/ziglang/zig.git", "");
    // A name or a token can be in front of the host, so this one is skipped.
    _ = try run(&h, "git clone https://bob:pw@git.example.com/repo.git", "");
    _ = try run(&h, "curl https://api.example.com/v1/users/42", "");

    var out: [8]UrlPart = undefined;
    // The host used most is first.
    try testing.expectEqual(@as(usize, 2), h.urlParts("https://", .{}, &out));
    try testing.expectEqualStrings("https://api.example.com/", out[0].text);
    try testing.expectEqualStrings("https://github.com/", out[1].text);
    try testing.expectEqual(@as(usize, 1), h.urlParts("http://", .{}, &out));
    try testing.expectEqualStrings("http://localhost:3000/", out[0].text);

    try testing.expectEqual(@as(usize, 1), h.urlParts("https://api.example.com/", .{}, &out));
    try testing.expectEqualStrings("https://api.example.com/v1/", out[0].text);
    // What comes after "?" is never a part.
    try testing.expectEqual(@as(usize, 2), h.urlParts("https://api.example.com/v1/", .{}, &out));
    try testing.expectEqualStrings("https://api.example.com/v1/users/", out[0].text);
    try testing.expectEqualStrings("https://api.example.com/v1/orders", out[1].text);
    try testing.expectEqual(@as(usize, 1), h.urlParts("https://api.example.com/v1/us", .{}, &out));
    try testing.expectEqualStrings("https://api.example.com/v1/users/", out[0].text);
    // Nothing more to add.
    try testing.expectEqual(@as(usize, 0), h.urlParts("https://api.example.com/v1/users/42", .{}, &out));
    try testing.expectEqual(@as(usize, 0), h.urlParts("https://nope", .{}, &out));
    // Only the best ones fit.
    try testing.expectEqual(@as(usize, 1), h.urlParts("http", .{}, out[0..1]));
    try testing.expectEqualStrings("https://api.example.com/", out[0].text);
}

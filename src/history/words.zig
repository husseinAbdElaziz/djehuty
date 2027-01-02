//! Words and URLs you typed before, for the menu.

const std = @import("std");
const testing = std.testing;
const history = @import("../history.zig");
const History = history.History;
const Query = history.Query;
const escaped = @import("../shell_words.zig").escaped;
const table = @import("table.zig");
const urls_mod = @import("urls.zig");
const weights = @import("weights.zig");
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
    top: [max_lines]Line = undefined,
    n_top: usize = 0,

    /// The number of a command and its weight.
    const Line = struct { id: u32, w: f32 };

    /// More than the menu shows, because some of them can't work in this folder.
    pub const max_lines = 8;

    pub fn next(self: *WordIter) ?Word {
        const ids = self.h.order.items;
        const texts = self.h.texts();
        while (self.i < self.hi) {
            const lo = self.i;
            const text = wordAt(texts.of(ids[lo]), self.at);
            // The list is sorted, so commands with the same word are next to each other.
            self.i = weights.groupEnd(lo, self.hi, SameWord{ .texts = texts, .ids = ids, .at = self.at, .word = text });
            var w: f32 = 0;
            var uses: u32 = 0;
            for (self.h.ranks.items[lo..self.i], ids[lo..self.i]) |one, id| {
                self.note(id, one.w);
                w += one.w;
                uses +|= one.uses;
            }
            if (text.len > 0) return .{ .text = text, .w = w, .uses = uses };
        }
        return null;
    }

    fn note(self: *WordIter, id: u32, w: f32) void {
        // This first, so we don't have to look at most commands.
        if (self.n_top == max_lines and w <= self.top[max_lines - 1].w) return;
        if (self.h.entries.items[id].len <= self.line_len) return;
        self.n_top = table.keepHeaviest(Line, &self.top, self.n_top, .{ .id = id, .w = w });
    }

    /// The heaviest commands longer than the line, heaviest first.
    /// Only complete after `next` returned null.
    pub fn lines(self: *const WordIter, out: *[max_lines][]const u8) [][]const u8 {
        for (self.top[0..self.n_top], out[0..self.n_top]) |top, *line| line.* = self.h.texts().of(top.id);
        return out[0..self.n_top];
    }
};

/// The words that came next in past commands that start with `line`.
/// The word under the cursor starts at `word_at`.
pub fn words(self: *History, line: []const u8, word_at: usize, q: Query) WordIter {
    const r = self.range(line);
    self.prime(q);
    _ = weights.rank(self, r);
    return .{ .h = self, .i = r.lo, .hi = r.hi, .at = @min(word_at, line.len), .line_len = line.len };
}

/// The next parts of the URLs that start with `typed`: the host, then one folder at a time.
/// The most used first. Returns how many are in `out`.
pub fn urlParts(self: *History, typed: []const u8, q: Query, out: []UrlPart) usize {
    std.debug.assert(self.sorted);
    const refs = self.urls.list.items;
    const texts = self.texts();
    const r = self.urls.range(texts, typed);
    self.prime(q);
    const ws = weights.rankUrls(self, r);
    var n: usize = 0;
    var i = r.lo;
    while (i < r.hi) {
        const url = urls_mod.text(texts, refs[i]);
        const part = url[0..urls_mod.partEnd(url, typed.len)];
        var w: f32 = 0;
        // The list is sorted, so URLs with the same part are next to each other.
        const hi = weights.groupEnd(i, r.hi, SamePart{ .texts = texts, .refs = refs, .typed = typed.len, .part = part });
        for (ws[i - r.lo .. hi - r.lo]) |one| w += one;
        i = hi;
        // Nothing new to add.
        if (part.len == typed.len) continue;
        n = table.keepHeaviest(UrlPart, out, n, .{ .text = part, .w = w });
    }
    return n;
}

/// For the URLs with the same next part.
const SamePart = struct {
    texts: table.Texts,
    refs: []const urls_mod.Ref,
    typed: usize,
    part: []const u8,

    pub fn same(self: SamePart, i: usize) bool {
        const url = urls_mod.text(self.texts, self.refs[i]);
        return std.mem.eql(u8, url[0..urls_mod.partEnd(url, self.typed)], self.part);
    }
};

/// For the commands with the same next word.
const SameWord = struct {
    texts: table.Texts,
    ids: []const u32,
    at: usize,
    word: []const u8,

    pub fn same(self: SameWord, i: usize) bool {
        const cmd = self.texts.of(self.ids[i]);
        const end = self.at + self.word.len;
        if (self.at > cmd.len or !std.mem.startsWith(u8, cmd[self.at..], self.word)) return false;
        return end == cmd.len or endsAt(cmd, end);
    }
};

/// True when a word ends at `i`. A control character ends it too, so the same words
/// stay next to each other. An escaped space doesn't: "my\ file" is one word.
fn endsAt(cmd: []const u8, i: usize) bool {
    return cmd[i] <= ' ' and !(cmd[i] == ' ' and escaped(cmd, i));
}

fn wordAt(cmd: []const u8, at: usize) []const u8 {
    var end = at;
    while (end < cmd.len and !endsAt(cmd, end)) end += 1;
    return if (at < cmd.len) cmd[at..end] else "";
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
    try testing.expectEqual(@as(usize, 0), h.urlParts("http", .{}, out[0..0]));
    try testing.expectEqualStrings("https://api.example.com/", out[0].text);
}

test "a control character ends a word, so the same words stay together" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    for ([_][]const u8{ "ls a", "ls a\rb", "ls a c", "ls a d" }) |cmd| _ = try run(&h, cmd, "");
    var it = h.words("ls ", 3, .{});
    const word = it.next().?;
    try testing.expectEqualStrings("a", word.text);
    try testing.expectEqual(@as(u32, 4), word.uses);
    try testing.expect(it.next() == null);
}

test "a name with an escaped space is one word" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    const esc = [_]u8{@import("../platform.zig").escape};
    for ([_][]const u8{ "cat my" ++ esc ++ " file", "cat my" ++ esc ++ " file -n", "cat my" ++ esc ++ " other" }) |cmd| _ = try run(&h, cmd, "");
    var it = h.words("cat ", 4, .{});
    const file = it.next().?;
    try testing.expectEqualStrings("my" ++ esc ++ " file", file.text);
    try testing.expectEqual(@as(u32, 2), file.uses);
    try testing.expectEqualStrings("my" ++ esc ++ " other", it.next().?.text);
    try testing.expect(it.next() == null);
}

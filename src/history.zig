//! The command history in memory, used to guess what you type next.
//!
//! Every command has a weight, made of:
//!   - how recently and how often you used it. These are two counts that fade,
//!     a fast one (what you're doing now) and a slow one (your habits)
//!   - if it usually comes after the command that just ran
//!   - if you use it in this folder or project
//! The numbers are in src/history/weights.zig.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const import_mod = @import("history/import.zig");
const escaped = @import("shell_words.zig").escaped;
const places_mod = @import("history/places.zig");
const Places = places_mod.Places;
const fade = places_mod.fade;
const predict_mod = @import("history/predict.zig");
const reuse_mod = @import("history/reuse.zig");
const table = @import("history/table.zig");
const Texts = table.Texts;
const trim = @import("history/trim.zig");
const urls_mod = @import("history/urls.zig");
const weights = @import("history/weights.zig");
const words_mod = @import("history/words.zig");
const helpers = @import("history/test_helpers.zig");

pub const Spot = places_mod.Spot;
pub const UrlPart = words_mod.UrlPart;
pub const Word = words_mod.Word;
pub const WordIter = words_mod.WordIter;
pub const keepHeaviest = table.keepHeaviest;

const max_cmd_len = 4096;
/// Above this, the older half is dropped.
pub const max_entries = 50_000;

pub const Entry = struct {
    /// Where its text is in `History.text`.
    at: u32,
    len: u32,
    /// Bigger means used more recently.
    last_seq: u32,
    count: u32 = 0,
    /// Use counts that fade, as of `last_seq`.
    fast: f32 = 0,
    slow: f32 = 0,
    /// Extra weight for the current query. Only valid while `mark` is History.mark.
    bonus: f32 = 0,
    mark: u32 = 0,
};

/// Checks if a guess can work right now. "cd src" can't when there's no "src" here.
pub const Check = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, line: []const u8) bool,

    pub fn ok(self: Check, line: []const u8) bool {
        return self.func(self.ctx, line);
    }

    /// Like `ok`, but also checks each word of the first command, so "cd gone && ls" fails.
    /// The commands in the middle are skipped, in "mkdir x && cd x && ls" the folder is new.
    pub fn okAll(self: Check, line: []const u8) bool {
        const first = line[0 .. std.mem.indexOfAny(u8, line, ";|&\n") orelse line.len];
        var end: usize = 0;
        while (end < first.len) {
            while (end < first.len and first[end] == ' ') end += 1;
            while (end < first.len and (first[end] != ' ' or escaped(first, end))) end += 1;
            if (!self.ok(first[0..end])) return false;
        }
        return first.len == line.len or self.ok(line);
    }
};

/// Where the user is and what they just did.
pub const Query = struct {
    cwd: []const u8 = "",
    /// The git project around `cwd`, or empty.
    root: []const u8 = "",
    /// Number of the previous command in the same shell.
    prev: ?u32 = null,
    check: ?Check = null,
};

pub const Run = struct {
    cmd: []const u8,
    /// The folder it was typed in.
    cwd: []const u8 = "",
    root: []const u8 = "",
    prev: ?u32 = null,
};

pub const Range = struct { lo: usize, hi: usize };

pub const History = struct {
    gpa: Allocator,
    /// The text of all commands, one after the other.
    text: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    index: table.Index = .empty,
    /// Entry numbers, sorted by command text. So all commands that start the same way
    /// are next to each other.
    order: std.ArrayList(u32) = .empty,
    /// The weights for the last query, in the sequence of `order`. See weights.rank.
    ranks: std.ArrayList(weights.Rank) = .empty,
    /// False while we load many commands. We sort `order` at the end then.
    sorted: bool = true,
    /// What ran right after each command.
    follows: table.Follows = .{},
    urls: urls_mod.Urls = .{},
    places: Places,
    seq: u32 = 0,
    /// Goes up when the entry numbers change. Older numbers are wrong after that.
    epoch: u32 = 0,
    mark: u32 = 0,
    primed: ?weights.Primed = null,
    usual: reuse_mod.Usual = .{},

    pub const predict = predict_mod.predict;
    pub const next = predict_mod.next;
    pub const reuse = reuse_mod.reuse;
    pub const words = words_mod.words;
    pub const urlParts = words_mod.urlParts;
    pub const prime = weights.prime;
    pub const import = import_mod.import;

    pub fn init(gpa: Allocator) History {
        return .{ .gpa = gpa, .places = Places.init(gpa) };
    }

    pub fn deinit(self: *History) void {
        self.follows.deinit(self.gpa);
        self.urls.deinit(self.gpa);
        self.places.deinit();
        self.usual.head.deinit(self.gpa);
        self.order.deinit(self.gpa);
        self.ranks.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.index.deinit(self.gpa);
        self.text.deinit(self.gpa);
    }

    /// The text of each command. Only valid until the history changes.
    pub fn texts(self: *const History) Texts {
        return .{ .bytes = self.text.items, .entries = self.entries.items };
    }

    /// False for a command we shouldn't remember.
    pub fn wanted(cmd: []const u8) bool {
        if (cmd.len < 2 or cmd.len > max_cmd_len) return false;
        // A leading space means "don't remember this", like in zsh and bash.
        if (cmd[0] == ' ') return false;
        return true;
    }

    /// Returns the number of the command, or null when we don't keep it.
    pub fn record(self: *History, run: Run) Allocator.Error!?u32 {
        if (!wanted(run.cmd)) return null;
        const cmd = std.mem.trimEnd(u8, run.cmd, " \t\r\n");
        if (cmd.len < 2) return null;
        self.seq += 1;
        var prev = run.prev;
        const id = self.index.getKeyAdapted(cmd, table.ByText{ .texts = self.texts() }) orelse blk: {
            if (self.entries.items.len >= max_entries) {
                try trim.dropOldest(self);
                // The numbers changed, so this one is wrong now.
                prev = null;
            }
            break :blk try self.insert(cmd);
        };
        const e = &self.entries.items[id];
        const age = self.seq - e.last_seq;
        e.fast = e.fast * fade(age, weights.fast_half) + 1;
        e.slow = e.slow * fade(age, weights.slow_half) + 1;
        e.last_seq = self.seq;
        e.count +|= 1;
        // The command is counted now. Without memory we only lose a link or a folder count.
        if (prev) |p| {
            if (p < self.entries.items.len) self.follows.add(self.gpa, p, id, self.seq) catch {};
        }
        self.places.bump(run.cwd, id, self.seq) catch {};
        if (run.root.len > 0 and !std.mem.eql(u8, run.root, run.cwd)) self.places.bump(run.root, id, self.seq) catch {};
        return id;
    }

    /// Makes room for `n` more commands with `bytes` of text. So nothing moves while it grows,
    /// and adding them can't fail halfway.
    fn makeRoom(self: *History, n: usize, bytes: usize) Allocator.Error!void {
        const gpa = self.gpa;
        try self.text.ensureUnusedCapacity(gpa, bytes);
        try self.entries.ensureUnusedCapacity(gpa, n);
        try self.index.ensureUnusedCapacityContext(gpa, @intCast(n), .{ .texts = self.texts() });
        try self.order.ensureUnusedCapacity(gpa, n);
        try self.ranks.ensureUnusedCapacity(gpa, n);
        try self.follows.heads.ensureUnusedCapacity(gpa, n);
    }

    fn insert(self: *History, cmd: []const u8) Allocator.Error!u32 {
        try self.makeRoom(1, cmd.len);
        const id: u32 = @intCast(self.entries.items.len);
        const ref: TextRef = .{ .texts = self.texts(), .text = cmd };
        const at = if (self.sorted) std.sort.partitionPoint(u32, self.order.items, ref, TextRef.sortsBefore) else self.order.items.len;
        self.order.insertAssumeCapacity(at, id);
        self.entries.appendAssumeCapacity(.{ .at = @intCast(self.text.items.len), .len = @intCast(cmd.len), .last_seq = self.seq });
        self.text.appendSliceAssumeCapacity(cmd);
        self.index.putAssumeCapacityNoClobberContext(id, {}, .{ .texts = self.texts() });
        self.ranks.appendAssumeCapacity(.{});
        self.follows.heads.appendAssumeCapacity(.{});
        // Without memory we only lose a URL row in the menu.
        self.urls.add(self.gpa, self.texts(), id, self.sorted) catch {};
        return id;
    }

    /// For loading many commands. Sorts once at the end and not after each one.
    pub fn beginLoad(self: *History) void {
        self.sorted = false;
    }

    pub fn endLoad(self: *History) void {
        if (self.sorted) return;
        std.mem.sort(u32, self.order.items, self.texts(), struct {
            fn lessThan(all: Texts, a: u32, b: u32) bool {
                return std.mem.order(u8, all.of(a), all.of(b)) == .lt;
            }
        }.lessThan);
        self.urls.sort(self.texts());
        self.sorted = true;
    }

    /// The part of `order` with all commands that start with `prefix`.
    pub fn range(self: *const History, prefix: []const u8) Range {
        std.debug.assert(self.sorted);
        const ids = self.order.items;
        const ref: TextRef = .{ .texts = self.texts(), .text = prefix };
        const lo = std.sort.partitionPoint(u32, ids, ref, TextRef.sortsBefore);
        const len = std.sort.partitionPoint(u32, ids[lo..], ref, TextRef.isStartOf);
        return .{ .lo = lo, .hi = lo + len };
    }

    /// See Places.jump.
    pub fn jump(self: *const History, needle: []const u8, out: []Spot) usize {
        return self.places.jump(needle, self.seq, out);
    }

    /// The newest commands first, 8 at most. Context for the model.
    pub fn recent(self: *const History, out: [][]const u8) usize {
        const Newest = struct { id: u32, w: u32 };
        var buf: [8]Newest = undefined;
        const newest = buf[0..@min(out.len, buf.len)];
        var n: usize = 0;
        for (self.entries.items, 0..) |e, id| n = keepHeaviest(Newest, newest, n, .{ .id = @intCast(id), .w = e.last_seq });
        for (newest[0..n], out[0..n]) |one, *o| o.* = self.texts().of(one.id);
        return n;
    }
};

/// For the searches in `order`.
const TextRef = struct {
    texts: Texts,
    text: []const u8,

    fn sortsBefore(self: TextRef, id: u32) bool {
        return std.mem.order(u8, self.texts.of(id), self.text) == .lt;
    }

    fn isStartOf(self: TextRef, id: u32) bool {
        return std.mem.startsWith(u8, self.texts.of(id), self.text);
    }
};

test "jump finds the folders used most" {
    if (platform.is_windows) return error.SkipZigTest;
    var h = History.init(testing.allocator);
    defer h.deinit();
    for (0..3) |_| _ = try helpers.run(&h, "ls", "/work/tools/Djehuty");
    _ = try helpers.run(&h, "ls", "/old/djehuty-backup");
    _ = try helpers.run(&h, "ls", "/work/other");
    var spots: [4]Spot = undefined;
    try testing.expectEqual(@as(usize, 2), h.jump("dje", &spots));
    try testing.expectEqualStrings("/work/tools/Djehuty", spots[0].path);
    try testing.expectEqualStrings("/old/djehuty-backup", spots[1].path);
    try testing.expectEqual(@as(usize, 0), h.jump("nothing", &spots));
}

test "private and tiny commands are skipped" {
    if (platform.is_windows) return error.SkipZigTest;
    var h = History.init(testing.allocator);
    defer h.deinit();
    try testing.expect(try helpers.run(&h, " export SECRET=1", "/a") == null);
    try testing.expect(try helpers.run(&h, "l", "/a") == null);
    try testing.expectEqual(@as(usize, 0), h.entries.items.len);
}

test "recent returns newest first" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try helpers.run(&h, "aa", "");
    _ = try helpers.run(&h, "bb", "");
    _ = try helpers.run(&h, "cc", "");
    _ = try helpers.run(&h, "aa", "");
    var out: [2][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 2), h.recent(&out));
    try testing.expectEqualStrings("aa", out[0]);
    try testing.expectEqualStrings("cc", out[1]);

    // More room than commands.
    var many: [5][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 3), h.recent(&many));
    try testing.expectEqualStrings("bb", many[2]);
}

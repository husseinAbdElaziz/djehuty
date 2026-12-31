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
const places_mod = @import("history/places.zig");
const Places = places_mod.Places;
const fade = places_mod.fade;
const predict_mod = @import("history/predict.zig");
const reuse_mod = @import("history/reuse.zig");
const trim = @import("history/trim.zig");
const urls_mod = @import("history/urls.zig");
const weights = @import("history/weights.zig");
const words_mod = @import("history/words.zig");
const helpers = @import("history/test_helpers.zig");

pub const Spot = places_mod.Spot;
pub const UrlPart = words_mod.UrlPart;
pub const Word = words_mod.Word;
pub const WordIter = words_mod.WordIter;

pub const max_cmd_len = 4096;
/// Above this, the older half is dropped.
pub const max_entries = 50_000;

/// Max commands we remember after each command.
const max_follows = 64;

pub const Entry = struct {
    cmd: []const u8,
    /// Bigger means used more recently.
    last_seq: u64,
    count: u32 = 0,
    /// Use counts that fade, as of `last_seq`.
    fast: f32 = 0,
    slow: f32 = 0,
    /// Weight from `fast` and `slow`, as of `w_seq`.
    w: f32 = 0,
    w_seq: u64 = 0,
    /// Extra weight for the current query. Only valid while `mark` is History.mark.
    bonus: f32 = 0,
    mark: u32 = 0,
};

/// `next` ran right after this command, `count` times.
pub const Follow = struct {
    next: u32,
    count: u32,
    last_seq: u64,
};

/// What ran right after one command.
pub const Followers = struct {
    /// Counts everything that ran after it, even what didn't fit in the list.
    total: u32 = 0,
    list: std.ArrayList(Follow) = .empty,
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
            while (end < first.len and (first[end] != ' ' or first[end - 1] == '\\')) end += 1;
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

const Range = struct { lo: usize, hi: usize };

pub const History = struct {
    gpa: Allocator,
    /// Owns the command text.
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Entry numbers, sorted by command text. So all commands that start the same way
    /// are next to each other.
    order: std.ArrayList(u32) = .empty,
    /// False while we load many commands. We sort `order` at the end then.
    sorted: bool = true,
    /// What ran right after each command.
    follows: std.AutoHashMapUnmanaged(u32, Followers) = .empty,
    urls: urls_mod.Urls = .{},
    places: Places,
    seq: u64 = 0,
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
    pub const weight = weights.weight;
    pub const prime = weights.prime;
    pub const importZsh = import_mod.importZsh;
    pub const importBash = import_mod.importBash;
    pub const importPowerShell = import_mod.importPowerShell;

    pub fn init(gpa: Allocator) History {
        return .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa), .places = Places.init(gpa) };
    }

    pub fn deinit(self: *History) void {
        var all = self.follows.valueIterator();
        while (all.next()) |f| f.list.deinit(self.gpa);
        self.follows.deinit(self.gpa);
        self.urls.deinit(self.gpa);
        self.places.deinit();
        self.usual.head.deinit(self.gpa);
        self.order.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.index.deinit(self.gpa);
        self.arena.deinit();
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
        const id = self.index.get(cmd) orelse blk: {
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
        if (prev) |p| {
            if (p < self.entries.items.len) try self.bumpFollow(p, id);
        }
        try self.places.bump(run.cwd, id, self.seq);
        if (run.root.len > 0 and !std.mem.eql(u8, run.root, run.cwd)) try self.places.bump(run.root, id, self.seq);
        return id;
    }

    fn insert(self: *History, cmd: []const u8) Allocator.Error!u32 {
        const owned = try self.arena.allocator().dupe(u8, cmd);
        const id: u32 = @intCast(self.entries.items.len);
        try self.entries.append(self.gpa, .{ .cmd = owned, .last_seq = self.seq });
        errdefer _ = self.entries.pop();
        try self.index.put(self.gpa, owned, id);
        errdefer _ = self.index.remove(owned);
        if (self.sorted) {
            const at = std.sort.partitionPoint(u32, self.order.items, TextRef{ .h = self, .text = owned }, TextRef.sortsBefore);
            try self.order.insert(self.gpa, at, id);
        } else {
            try self.order.append(self.gpa, id);
        }
        // Without memory we only lose a URL row in the menu.
        self.urls.add(self.gpa, self.entries.items, id, self.sorted) catch {};
        return id;
    }

    fn bumpFollow(self: *History, prev: u32, id: u32) Allocator.Error!void {
        const slot = try self.follows.getOrPut(self.gpa, prev);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        slot.value_ptr.total +|= 1;
        const list = &slot.value_ptr.list;
        var oldest: usize = 0;
        for (list.items, 0..) |*f, i| {
            if (f.next == id) {
                f.count +|= 1;
                f.last_seq = self.seq;
                return;
            }
            if (f.last_seq < list.items[oldest].last_seq) oldest = i;
        }
        const new: Follow = .{ .next = id, .count = 1, .last_seq = self.seq };
        if (list.items.len >= max_follows) {
            list.items[oldest] = new;
        } else {
            try list.append(self.gpa, new);
        }
    }

    /// For loading many commands. Sorts once at the end and not after each one.
    pub fn beginLoad(self: *History) void {
        self.sorted = false;
    }

    pub fn endLoad(self: *History) void {
        if (self.sorted) return;
        std.mem.sort(u32, self.order.items, self, struct {
            fn lessThan(h: *History, a: u32, b: u32) bool {
                return std.mem.order(u8, h.entries.items[a].cmd, h.entries.items[b].cmd) == .lt;
            }
        }.lessThan);
        self.urls.sort(self.entries.items);
        self.sorted = true;
    }

    /// The part of `order` with all commands that start with `prefix`.
    pub fn range(self: *const History, prefix: []const u8) Range {
        std.debug.assert(self.sorted);
        const ids = self.order.items;
        const ref: TextRef = .{ .h = self, .text = prefix };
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
        var newest: [8]*const Entry = undefined;
        const max = @min(out.len, newest.len);
        var n: usize = 0;
        for (self.entries.items) |*e| {
            if (n == max and (n == 0 or e.last_seq <= newest[n - 1].last_seq)) continue;
            var i = if (n < max) n else n - 1;
            while (i > 0 and newest[i - 1].last_seq < e.last_seq) : (i -= 1) newest[i] = newest[i - 1];
            newest[i] = e;
            if (n < max) n += 1;
        }
        for (newest[0..n], out[0..n]) |e, *o| o.* = e.cmd;
        return n;
    }
};

/// For the searches in `order`.
const TextRef = struct {
    h: *const History,
    text: []const u8,

    fn sortsBefore(self: TextRef, id: u32) bool {
        return std.mem.order(u8, self.h.entries.items[id].cmd, self.text) == .lt;
    }

    fn isStartOf(self: TextRef, id: u32) bool {
        return std.mem.startsWith(u8, self.h.entries.items[id].cmd, self.text);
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

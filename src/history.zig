//! The command history in memory, used to guess what you type next.
//!
//! Every command has a weight, made of:
//!   - how recently and how often you used it. These are two counts that fade,
//!     a fast one (what you're doing now) and a slow one (your habits)
//!   - if it usually comes after the command that just ran
//!   - if you use it in this folder or project
//! The numbers below come from replaying a real shell history: zig build replay.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const redact = @import("redact.zig");
const places_mod = @import("history/places.zig");
const shape = @import("history/shape.zig");
const urls_mod = @import("history/urls.zig");
const Places = places_mod.Places;
const fade = places_mod.fade;
const gone = places_mod.gone;

pub const Spot = places_mod.Spot;

pub const max_cmd_len = 4096;
/// Above this, the older half is dropped.
pub const max_entries = 50_000;

/// A count fades to half after this many commands.
const fast_half: f32 = 5;
const slow_half: f32 = 500;
/// How much a habit counts compared to recent use.
const slow_weight: f32 = 0.02;
/// Weight for coming after the last command before, and how fast that fades.
const follow_weight: f32 = 1;
const follow_half: f32 = 100;
/// Multiplied by the command's share of what you run in this folder or project.
const place_weight: f32 = 15;
const project_weight: f32 = 7;
/// The grey text gets longer while the whole guess is at least this likely.
const sure: f32 = 0.5;
const max_guess = 240;
/// At least this percent of the matching lines must end the same way.
const usual_share = 60;
/// Max commands we remember after each command.
const max_follows = 64;
/// Keeps old commands sorted by last use when their weight is almost zero.
const tiny: f32 = 1e-30;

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
const Follow = struct {
    next: u32,
    count: u32,
    last_seq: u64,
};

/// What ran right after one command.
const Followers = struct {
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

    pub const max_lines = 3;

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

const Range = struct { lo: usize, hi: usize };

/// Commands that continue with the same text.
const Group = struct {
    lo: usize = 0,
    hi: usize = 0,
    /// Where the piece ends in the command text.
    end: usize = 0,
    w: f32 = -1,
};

/// The heaviest groups, heaviest first.
const Top = struct {
    items: [4]Group = @splat(.{}),
    len: usize = 0,

    fn add(self: *Top, g: Group) void {
        if (self.len == self.items.len and g.w <= self.items[self.len - 1].w) return;
        var i = @min(self.len, self.items.len - 1);
        while (i > 0 and self.items[i - 1].w < g.w) : (i -= 1) self.items[i] = self.items[i - 1];
        self.items[i] = g;
        if (self.len < self.items.len) self.len += 1;
    }
};

/// The last answer of `usualRest`, because the next key usually asks the same.
const Usual = struct {
    head: std.ArrayList(u8) = .empty,
    rest: ?[]const u8 = null,
    /// Valid until the history changes.
    seq: u64 = 0,
    epoch: u32 = 0,
    known: bool = false,
};

/// The query that the bonus values belong to.
const Primed = struct {
    prev: ?u32,
    cwd: u64,
    root: u64,
    seq: u64,
};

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
    primed: ?Primed = null,
    usual: Usual = .{},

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
                try self.dropOldest();
                // The numbers changed, so this one is wrong now.
                prev = null;
            }
            break :blk try self.insert(cmd);
        };
        const e = &self.entries.items[id];
        const age = self.seq - e.last_seq;
        e.fast = e.fast * fade(age, fast_half) + 1;
        e.slow = e.slow * fade(age, slow_half) + 1;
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

    /// Keeps the newer half, so memory and search time stay limited.
    fn dropOldest(self: *History) Allocator.Error!void {
        const gpa = self.gpa;
        const n = self.entries.items.len;
        // Everything that can fail comes first, so running out of memory changes nothing.
        const seqs = try gpa.alloc(u64, n);
        defer gpa.free(seqs);
        for (self.entries.items, seqs) |e, *s| s.* = e.last_seq;
        std.mem.sort(u64, seqs, {}, std.sort.desc(u64));
        // Every `last_seq` is different, so this keeps exactly half.
        const cut = seqs[n / 2];

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        errdefer index.deinit(gpa);
        try index.ensureTotalCapacity(gpa, @intCast(n / 2 + 1));
        var follows: std.AutoHashMapUnmanaged(u32, Followers) = .empty;
        errdefer follows.deinit(gpa);
        try follows.ensureTotalCapacity(gpa, self.follows.count());
        const new_ids = try gpa.alloc(u32, n);
        defer gpa.free(new_ids);
        const texts = try gpa.alloc([]const u8, n);
        defer gpa.free(texts);
        var kept: u32 = 0;
        for (self.entries.items, texts, new_ids) |e, *text, *id| {
            if (e.last_seq > cut) {
                text.* = try arena.allocator().dupe(u8, e.cmd);
                id.* = kept;
                kept += 1;
            } else {
                id.* = gone;
            }
        }

        for (self.entries.items, texts, new_ids) |e, text, id| {
            if (id == gone) continue;
            var moved = e;
            moved.cmd = text;
            self.entries.items[id] = moved;
            index.putAssumeCapacity(text, id);
        }
        self.entries.shrinkRetainingCapacity(kept);

        // The commands that are left keep their order, so we don't sort again.
        var left: usize = 0;
        for (self.order.items) |old| {
            if (new_ids[old] == gone) continue;
            self.order.items[left] = new_ids[old];
            left += 1;
        }
        self.order.shrinkRetainingCapacity(left);

        var it = self.follows.iterator();
        while (it.next()) |kv| {
            const list = &kv.value_ptr.list;
            const prev = new_ids[kv.key_ptr.*];
            var n_left: usize = 0;
            for (list.items) |f| {
                if (new_ids[f.next] == gone) continue;
                list.items[n_left] = .{ .next = new_ids[f.next], .count = f.count, .last_seq = f.last_seq };
                n_left += 1;
            }
            list.shrinkRetainingCapacity(n_left);
            if (prev == gone or n_left == 0) {
                list.deinit(gpa);
            } else {
                follows.putAssumeCapacity(prev, kv.value_ptr.*);
            }
        }
        self.follows.deinit(gpa);
        self.follows = follows;
        self.places.remap(new_ids);
        self.urls.remap(new_ids);

        self.index.deinit(gpa);
        self.index = index;
        self.arena.deinit();
        self.arena = arena;
        self.epoch +%= 1;
        self.primed = null;
    }

    /// The part of `order` with all commands that start with `prefix`.
    fn range(self: *const History, prefix: []const u8) Range {
        std.debug.assert(self.sorted);
        const ids = self.order.items;
        const ref: TextRef = .{ .h = self, .text = prefix };
        const lo = std.sort.partitionPoint(u32, ids, ref, TextRef.sortsBefore);
        const len = std.sort.partitionPoint(u32, ids[lo..], ref, TextRef.isStartOf);
        return .{ .lo = lo, .hi = lo + len };
    }

    fn weight(self: *History, e: *Entry) f32 {
        if (e.w_seq != self.seq) {
            const age = self.seq - e.last_seq;
            e.w = e.fast * fade(age, fast_half) + slow_weight * e.slow * fade(age, slow_half) +
                tiny * @as(f32, @floatFromInt(e.last_seq));
            e.w_seq = self.seq;
        }
        return if (e.mark == self.mark) e.w + e.bonus else e.w;
    }

    fn boost(self: *History, id: u32, amount: f32) void {
        const e = &self.entries.items[id];
        if (e.mark != self.mark) {
            e.mark = self.mark;
            e.bonus = 0;
        }
        e.bonus += amount;
    }

    fn boostPlace(self: *History, place: *const places_mod.Place, scale: f32) void {
        const total = place.weight(self.seq);
        if (total <= 0) return;
        for (place.uses.items) |u| {
            self.boost(u.id, scale * u.w * fade(self.seq - u.last_seq, places_mod.half) / total);
        }
    }

    /// Sets the extra weight of the commands that fit this query.
    /// Every key of a word asks the same query, so we keep the last result.
    fn prime(self: *History, q: Query) void {
        const key: Primed = .{
            .prev = q.prev,
            .cwd = std.hash.Wyhash.hash(0, q.cwd),
            .root = std.hash.Wyhash.hash(0, q.root),
            .seq = self.seq,
        };
        if (self.primed) |p| {
            if (std.meta.eql(p, key)) return;
        }
        self.primed = key;
        self.mark +%= 1;
        if (self.mark == 0) {
            for (self.entries.items) |*e| e.mark = 0;
            self.mark = 1;
        }
        if (q.prev) |prev| {
            if (self.follows.getPtr(prev)) |after| {
                for (after.list.items) |f| {
                    const times: f32 = @floatFromInt(f.count);
                    self.boost(f.next, follow_weight * times * fade(self.seq - f.last_seq, follow_half));
                }
            }
        }
        if (self.places.find(q.cwd)) |place| self.boostPlace(place, place_weight);
        if (q.root.len > 0 and !std.mem.eql(u8, q.root, q.cwd)) {
            if (self.places.find(q.root)) |place| self.boostPlace(place, project_weight);
        }
    }

    /// The grey text for a line: what most likely comes after `prefix`.
    /// It grows piece by piece, and each time the most common choice wins. It stops when
    /// past commands differ too much, so the whole guess is probably right.
    /// The result points into the history, so copy it before the history changes.
    pub fn predict(self: *History, prefix: []const u8, q: Query) ?[]const u8 {
        if (prefix.len == 0) return null;
        var r = self.range(prefix);
        if (r.lo == r.hi) return null;
        self.prime(q);
        const ids = self.order.items;

        var pos = prefix.len;
        var owner: u32 = 0;
        var likely: f32 = 1;
        var first = true;
        while (pos - prefix.len < max_guess) {
            var total: f32 = 0;
            var ends_here: f32 = 0;
            var top: Top = .{};
            var i = r.lo;
            while (i < r.hi) {
                const e = &self.entries.items[ids[i]];
                var g: Group = .{ .lo = i, .end = pieceEnd(e.cmd, pos), .w = self.weight(e) };
                i += 1;
                if (g.end == pos) {
                    ends_here += g.w;
                    total += g.w;
                    continue;
                }
                const piece = e.cmd[pos..g.end];
                while (i < r.hi) : (i += 1) {
                    const other = &self.entries.items[ids[i]];
                    if (!hasPiece(other.cmd, pos, piece)) break;
                    g.w += self.weight(other);
                }
                g.hi = i;
                total += g.w;
                top.add(g);
            }

            var picked: ?Group = null;
            for (top.items[0..top.len]) |g| {
                // More commands end here than continue, so stop.
                if (!first and ends_here >= g.w) break;
                if (q.check) |check| {
                    if (!check.ok(self.entries.items[ids[g.lo]].cmd[0..g.end])) {
                        total -= g.w;
                        continue;
                    }
                }
                picked = g;
                break;
            }
            const g = picked orelse break;
            likely *= if (total > 0) @min(g.w / total, 1) else 1;
            // Always show the first piece. After that the whole guess has to be likely.
            if (!first and likely < sure) break;
            r = .{ .lo = g.lo, .hi = g.hi };
            pos = g.end;
            owner = ids[g.lo];
            first = false;
        }
        if (first) return null;
        return self.entries.items[owner].cmd[prefix.len..pos];
    }

    /// For a line you never typed, but that looks like an old one with one word changed:
    /// "curl site/users/2 " after "curl site/users/1 -H 'Accept: text/plain'".
    /// Returns the rest of the old line.
    pub fn reuse(self: *History, arena: Allocator, line: []const u8, q: Query) Allocator.Error!?[]const u8 {
        if (std.mem.indexOfScalar(u8, line, '\n') != null) return null;
        const cut = (std.mem.lastIndexOfScalar(u8, line, ' ') orelse return null) + 1;
        const head = line[0..cut];
        // Only the program name so far, so no word can have changed.
        if (std.mem.indexOfScalar(u8, std.mem.trim(u8, head, " "), ' ') == null) return null;
        // The next word is already started, so the guess has to continue it.
        const word = line[cut..];
        if (self.lastRest(head, q)) |rest| {
            if (try goesOn(arena, line, word, rest, q)) |more| return more;
        }
        if (self.usualRest(head)) |rest| {
            if (try goesOn(arena, line, word, rest, q)) |more| return more;
        }
        return null;
    }

    /// Uses the last command, when it's `head` with one word changed to a similar one.
    fn lastRest(self: *const History, head: []const u8, q: Query) ?[]const u8 {
        const prev = q.prev orelse return null;
        if (prev >= self.entries.items.len) return null;
        const f = shape.fit(self.entries.items[prev].cmd, head) orelse return null;
        return if (shape.alike(f.old, f.new)) f.rest else null;
    }

    /// `findUsualRest` reads many lines, so keep its answer for the next key.
    /// `head` only changes after a full word.
    fn usualRest(self: *History, head: []const u8) ?[]const u8 {
        const u = &self.usual;
        if (u.known and u.seq == self.seq and u.epoch == self.epoch and std.mem.eql(u8, u.head.items, head)) return u.rest;
        u.known = false;
        u.rest = self.findUsualRest(head);
        u.head.clearRetainingCapacity();
        u.head.appendSlice(self.gpa, head) catch return u.rest;
        u.seq = self.seq;
        u.epoch = self.epoch;
        u.known = true;
        return u.rest;
    }

    /// Looks at all old lines that are `head` with one word changed. If most of them end
    /// the same way, and the changed word isn't always the same, that's the guess.
    /// Only reads lines that start with the same two words. That's fast, and nearly all
    /// good guesses come from them.
    fn findUsualRest(self: *const History, head: []const u8) ?[]const u8 {
        const first = (std.mem.indexOfScalar(u8, head, ' ') orelse return null) + 1;
        const second = (std.mem.indexOfScalarPos(u8, head, first, ' ') orelse return null) + 1;
        // The first two words have to match, so with only two nothing can have changed.
        if (second == head.len) return null;
        const r = self.range(head[0..second]);
        const ids = self.order.items[r.lo..r.hi];
        // Find the ending that more than half of them share, in one pass.
        var usual: []const u8 = "";
        var lead: usize = 0;
        var all: usize = 0;
        for (ids) |id| {
            const f = shape.fit(self.entries.items[id].cmd, head) orelse continue;
            all += 1;
            if (lead == 0) {
                usual = f.rest;
                lead = 1;
            } else if (std.mem.eql(u8, usual, f.rest)) {
                lead += 1;
            } else {
                lead -= 1;
            }
        }
        if (all < 2 or lead == 0) return null;
        // Count them, and check that the changed word isn't always the same.
        var same: usize = 0;
        var changed: []const u8 = "";
        var many_words = false;
        for (ids) |id| {
            const f = shape.fit(self.entries.items[id].cmd, head) orelse continue;
            if (!std.mem.eql(u8, usual, f.rest)) continue;
            same += 1;
            if (changed.len == 0) changed = f.old;
            if (!std.mem.eql(u8, changed, f.old)) many_words = true;
        }
        if (!many_words or same * 100 < all * usual_share) return null;
        return usual;
    }

    /// What usually comes after the last command, for an empty line.
    /// Only a sure guess: it came next 3 times or more, and at least half of the time.
    pub fn next(self: *History, q: Query) ?[]const u8 {
        const prev = q.prev orelse return null;
        const after = self.follows.getPtr(prev) orelse return null;
        var best_follow: ?Follow = null;
        for (after.list.items) |f| {
            const b = best_follow orelse {
                best_follow = f;
                continue;
            };
            if (f.count > b.count or (f.count == b.count and f.last_seq > b.last_seq)) best_follow = f;
        }
        const b = best_follow orelse return null;
        if (b.count < 3 or @as(u64, b.count) * 2 < after.total) return null;
        const cmd = self.entries.items[b.next].cmd;
        if (std.mem.indexOfScalar(u8, cmd, '\n') != null) return null;
        if (q.check) |check| {
            if (!check.ok(cmd)) return null;
        }
        return cmd;
    }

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

    /// Reads the plain and the extended format.
    /// `known` is how often each command is in our own file. We skip that many of its
    /// newest runs, so they don't count twice.
    pub fn importZsh(self: *History, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
        return self.importFile(ZshReader, text, known);
    }

    /// `known` works like in `importZsh`.
    pub fn importBash(self: *History, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
        return self.importFile(BashReader, text, known);
    }

    pub fn importPowerShell(self: *History, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
        return self.importFile(PowerShellReader, text, known);
    }

    fn importFile(self: *History, comptime Reader: type, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var cmds: std.ArrayList([]const u8) = .empty;
        var reader = Reader.init(text);
        defer reader.deinit(self.gpa);
        while (try reader.next(self.gpa)) |cmd| {
            if (!wanted(cmd)) continue;
            // Skip commands with a secret, same as for live ones.
            const clean = try redact.redact(self.gpa, cmd);
            defer self.gpa.free(clean);
            if (std.mem.eql(u8, clean, cmd)) try cmds.append(arena, try arena.dupe(u8, std.mem.trimEnd(u8, cmd, " \t\r\n")));
        }
        if (known) |counts| {
            var i = cmds.items.len;
            while (i > 0) {
                i -= 1;
                const left = counts.getPtr(cmds.items[i]) orelse continue;
                if (left.* == 0) continue;
                left.* -= 1;
                cmds.items[i] = "";
            }
        }

        const started_here = self.sorted;
        self.beginLoad();
        defer if (started_here) self.endLoad();
        // The file doesn't say which shell ran what, so use the line before.
        var prev: ?u32 = null;
        for (cmds.items) |cmd| {
            prev = if (cmd.len > 0) try self.record(.{ .cmd = cmd, .prev = prev }) else null;
        }
    }
};

/// Reads a zsh history file, one command at a time.
pub const ZshReader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    cmd: std.ArrayList(u8) = .empty,

    pub fn init(text: []const u8) ZshReader {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn deinit(self: *ZshReader, gpa: Allocator) void {
        self.cmd.deinit(gpa);
    }

    /// Null at the end. The text is valid until the next call.
    pub fn next(self: *ZshReader, gpa: Allocator) Allocator.Error!?[]const u8 {
        self.cmd.clearRetainingCapacity();
        while (self.lines.next()) |raw| {
            var line = raw;
            if (self.cmd.items.len == 0) line = afterTimestamp(line) orelse line;
            // A backslash at the end means the command continues on the next line.
            if (line.len > 0 and line[line.len - 1] == '\\') {
                try appendUnmeta(gpa, &self.cmd, line[0 .. line.len - 1]);
                try self.cmd.append(gpa, '\n');
                continue;
            }
            try appendUnmeta(gpa, &self.cmd, line);
            return self.cmd.items;
        }
        return null;
    }
};

/// Reads a bash history file, one command at a time.
/// With HISTTIMEFORMAT there's a line like "#1700000000" before each command,
/// and a command can have many lines. Without it, each line is one command.
pub const BashReader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    cmd: std.ArrayList(u8) = .empty,
    /// True when the file has timestamps.
    timed: bool = false,

    pub fn init(text: []const u8) BashReader {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn deinit(self: *BashReader, gpa: Allocator) void {
        self.cmd.deinit(gpa);
    }

    /// Null at the end. The text is valid until the next call.
    pub fn next(self: *BashReader, gpa: Allocator) Allocator.Error!?[]const u8 {
        self.cmd.clearRetainingCapacity();
        while (self.lines.next()) |line| {
            if (isTimeLine(line)) {
                self.timed = true;
                if (self.cmd.items.len > 0) return self.cmd.items;
                continue;
            }
            if (!self.timed) return line;
            if (self.cmd.items.len > 0) try self.cmd.append(gpa, '\n');
            try self.cmd.appendSlice(gpa, line);
        }
        // Drop the newline at the end of the file.
        const last = std.mem.trimEnd(u8, self.cmd.items, "\n");
        return if (last.len > 0) last else null;
    }

    /// Like "#1700000000".
    fn isTimeLine(line: []const u8) bool {
        if (line.len < 2 or line[0] != '#') return false;
        for (line[1..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
};

/// Reads the history file of PowerShell, one command at a time.
/// In a command with many lines, each line except the last one ends with a "`".
pub const PowerShellReader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    cmd: std.ArrayList(u8) = .empty,

    pub fn init(text: []const u8) PowerShellReader {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn deinit(self: *PowerShellReader, gpa: Allocator) void {
        self.cmd.deinit(gpa);
    }

    /// Null at the end. The text is valid until the next call.
    pub fn next(self: *PowerShellReader, gpa: Allocator) Allocator.Error!?[]const u8 {
        self.cmd.clearRetainingCapacity();
        while (self.lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (!std.mem.endsWith(u8, line, "`")) {
                try self.cmd.appendSlice(gpa, line);
                return self.cmd.items;
            }
            try self.cmd.appendSlice(gpa, line[0 .. line.len - 1]);
            try self.cmd.append(gpa, '\n');
        }
        return if (self.cmd.items.len > 0) self.cmd.items else null;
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

/// `rest` without `word`, which is already typed.
/// Null when it doesn't start with `word`, or when one of its words fails the check.
fn goesOn(arena: Allocator, line: []const u8, word: []const u8, rest: []const u8, q: Query) Allocator.Error!?[]const u8 {
    if (rest.len <= word.len or !std.mem.startsWith(u8, rest, word)) return null;
    const more = rest[word.len..];
    const check = q.check orelse return more;
    const full = try std.mem.concat(arena, u8, &.{ line, more });
    var end = line.len;
    while (end < full.len) {
        while (end < full.len and full[end] == ' ') end += 1;
        while (end < full.len and full[end] != ' ') end += 1;
        if (!check.ok(full[0..end])) return null;
    }
    return more;
}

/// Where the next piece of `cmd` ends. A piece is a word with the spaces before it.
/// It also ends after "/", "=" and a quote, so "src/" and "--name=" are pieces.
/// Returns `pos` when the command or its line ends there.
fn pieceEnd(cmd: []const u8, pos: usize) usize {
    var i = pos;
    while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t')) i += 1;
    if (i == cmd.len or cmd[i] == '\n') return pos;
    while (i < cmd.len) : (i += 1) {
        switch (cmd[i]) {
            ' ', '\t', '\n' => return i,
            '/', '=', '"', '\'' => return i + 1,
            else => |c| if (platform.is_windows and c == '\\') return i + 1,
        }
    }
    return i;
}

fn hasPiece(cmd: []const u8, pos: usize, piece: []const u8) bool {
    const end = pos + piece.len;
    if (cmd.len < end or !std.mem.eql(u8, cmd[pos..end], piece)) return false;
    return pieceEnd(cmd, pos) == end;
}

fn wordAt(cmd: []const u8, at: usize) []const u8 {
    if (at >= cmd.len) return "";
    const rest = cmd[at..];
    return rest[0 .. std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len];
}

/// The command in an extended line like ": 1700000000:0;command".
/// Null for a plain line, and ": > file; ls" is a plain line too.
fn afterTimestamp(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, ": ")) return null;
    var i: usize = 2;
    // Start time, then how long it ran.
    for ([_]u8{ ':', ';' }) |end| {
        const from = i;
        while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
        if (i == from or i == line.len or line[i] != end) return null;
        i += 1;
    }
    return line[i..];
}

/// zsh stores some bytes as 0x83 followed by the byte xor 32.
fn appendUnmeta(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == 0x83 and i + 1 < s.len) {
            i += 1;
            try out.append(gpa, s[i] ^ 32);
        } else {
            try out.append(gpa, s[i]);
        }
    }
}

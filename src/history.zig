//! Command history kept in memory by the daemon.
//! It answers: "what will the user most likely type next?"
//!
//! Every command has a weight. It is made of:
//!   - how lately and how often it was used: two counts that fade,
//!     a fast one (what you do right now) and a slow one (your habits),
//!   - whether it usually comes after the command that just ran,
//!   - whether it is used in this folder, or in this project.
//! The numbers below were picked by replaying a real shell history: zig build replay.

const std = @import("std");
const Allocator = std.mem.Allocator;
const redact = @import("redact.zig");
const places_mod = @import("history/places.zig");
const shape = @import("history/shape.zig");
const Places = places_mod.Places;
const fade = places_mod.fade;
const gone = places_mod.gone;

pub const Spot = places_mod.Spot;

pub const max_cmd_len = 4096;
/// More than this and the older half is dropped.
pub const max_entries = 50_000;

/// A count fades to half after this many commands.
const fast_half: f32 = 5;
const slow_half: f32 = 500;
/// How much a habit counts next to what was just used.
const slow_weight: f32 = 0.02;
/// "This came after the last command before": weight per time, and how fast that fades.
const follow_weight: f32 = 1;
const follow_half: f32 = 100;
/// "This is what you run in this folder / in this project."
/// The share of the folder's commands is multiplied by this.
const place_weight: f32 = 15;
const project_weight: f32 = 7;
/// The grey text goes on while it is at least this likely to be right as a whole.
const sure: f32 = 0.5;
/// The grey text is never longer than this.
const max_guess = 240;
/// A rest that is reused must be the rest of this share of the lines that fit, in percent.
const usual_share = 60;
/// A command keeps at most this many "comes after it" records.
const max_follows = 64;
/// Keeps old commands in order of last use when their weight has faded to nothing.
const tiny: f32 = 1e-30;

pub const Entry = struct {
    cmd: []const u8,
    /// Bigger means used more recently.
    last_seq: u64,
    count: u32 = 0,
    /// Use counts that fade, one fast and one slowly. Both are the values at `last_seq`.
    fast: f32 = 0,
    slow: f32 = 0,
    /// Weight from `fast` and `slow`, worked out for the moment `w_seq`.
    w: f32 = 0,
    w_seq: u64 = 0,
    /// Extra weight for the question being answered now. Good while `mark` is History.mark.
    bonus: f32 = 0,
    mark: u32 = 0,
};

/// "`next` ran right after this command, `count` times."
const Follow = struct {
    next: u32,
    count: u32,
    last_seq: u64,
};

/// What ran right after one command.
const Followers = struct {
    /// How often anything ran after it. More than the list holds when the list is full.
    total: u32 = 0,
    list: std.ArrayList(Follow) = .empty,
};

/// Says if a guess can work right now. "cd src" is no good when there is no "src" here.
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
    /// Top folder of the project around `cwd`. Empty when there is none.
    root: []const u8 = "",
    /// Number of the command that ran before, in the same shell.
    prev: ?u32 = null,
    check: ?Check = null,
};

/// One command that was run.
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

/// The words that came next in past commands, each with its weight. See History.words.
/// On its way it also notes the heaviest whole commands. See `lines`.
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
            // The list is sorted: commands with the same word are neighbours.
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
        // Insert in order. The list is tiny.
        var at: usize = @min(self.n_top, max_lines - 1);
        while (at > 0 and self.top_w[at - 1] < w) : (at -= 1) {
            self.top_w[at] = self.top_w[at - 1];
            self.top[at] = self.top[at - 1];
        }
        self.top_w[at] = w;
        self.top[at] = e;
        if (self.n_top < max_lines) self.n_top += 1;
    }

    /// The heaviest commands that are longer than the line, heaviest first.
    /// Complete only after `next` gave null.
    pub fn lines(self: *const WordIter, out: *[max_lines][]const u8) [][]const u8 {
        for (self.top[0..self.n_top], out[0..self.n_top]) |e, *line| line.* = e.cmd;
        return out[0..self.n_top];
    }
};

const Range = struct { lo: usize, hi: usize };

/// Commands that go on with the same piece of text.
const Group = struct {
    lo: usize = 0,
    hi: usize = 0,
    /// Where the piece ends in the command text.
    end: usize = 0,
    w: f32 = -1,
};

/// The few heaviest groups, heaviest first.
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

/// The question the bonus values were worked out for.
/// The last answer of `usualRest`. One key press later the question is the same.
const Usual = struct {
    head: std.ArrayList(u8) = .empty,
    rest: ?[]const u8 = null,
    /// The answer is good while the history did not change.
    seq: u64 = 0,
    epoch: u32 = 0,
    known: bool = false,
};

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
    /// Entry numbers, sorted by command text. Commands that start the same are neighbours,
    /// so "all commands that start with X" is one piece of this list.
    order: std.ArrayList(u32) = .empty,
    /// False while many commands are loaded at once. `order` is sorted at the end then.
    sorted: bool = true,
    /// For each command: what ran right after it.
    follows: std.AutoHashMapUnmanaged(u32, Followers) = .empty,
    places: Places,
    seq: u64 = 0,
    /// Goes up when the entry numbers change. A number from before is no good then.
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
        self.places.deinit();
        self.usual.head.deinit(self.gpa);
        self.order.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        self.index.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Should this command be remembered at all?
    pub fn wanted(cmd: []const u8) bool {
        if (cmd.len < 2 or cmd.len > max_cmd_len) return false;
        // A leading space means "do not remember this", like in zsh and bash.
        if (cmd[0] == ' ') return false;
        return true;
    }

    /// Remember that a command was run. Returns its number, or null when it is not kept.
    pub fn record(self: *History, run: Run) Allocator.Error!?u32 {
        if (!wanted(run.cmd)) return null;
        const cmd = std.mem.trimEnd(u8, run.cmd, " \t\r\n");
        if (cmd.len < 2) return null;
        self.seq += 1;
        var prev = run.prev;
        const id = self.index.get(cmd) orelse blk: {
            if (self.entries.items.len >= max_entries) {
                try self.dropOldest();
                // The numbers changed. The one we were given is no good now.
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

    /// Many commands come in at once: sort the list once at the end, not for every command.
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
        self.sorted = true;
    }

    /// Keep the newer half. Memory and search time stay bounded.
    fn dropOldest(self: *History) Allocator.Error!void {
        const gpa = self.gpa;
        const n = self.entries.items.len;
        // Everything that can fail comes first. Nothing of ours changes if memory runs out.
        const seqs = try gpa.alloc(u64, n);
        defer gpa.free(seqs);
        for (self.entries.items, seqs) |e, *s| s.* = e.last_seq;
        std.mem.sort(u64, seqs, {}, std.sort.desc(u64));
        // Every command has its own `last_seq`, so this keeps exactly half.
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

        // The sorted list stays sorted: the commands that are left keep their order.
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

        self.index.deinit(gpa);
        self.index = index;
        self.arena.deinit();
        self.arena = arena;
        self.epoch +%= 1;
        self.primed = null;
    }

    /// The piece of `order` with all commands that start with `prefix`.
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

    /// Give the commands that fit the moment their extra weight.
    /// Typing a word asks the same question on every key, so the last answer is kept.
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
    /// It is built piece by piece. At each piece the choice that most past commands share wins.
    /// It stops where they start to differ too much, so the whole guess is likely right.
    /// Returns text inside the history. Copy it before the history changes.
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
                // More commands stop here than go on: so does the guess.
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
            // The first piece is always shown. After it, only what is likely right as a whole.
            if (!first and likely < sure) break;
            r = .{ .lo = g.lo, .hi = g.hi };
            pos = g.end;
            owner = ids[g.lo];
            first = false;
        }
        if (first) return null;
        return self.entries.items[owner].cmd[prefix.len..pos];
    }

    /// For a line that was never typed. Maybe it is an old line with one word changed:
    /// "curl site/users/2 " after "curl site/users/1 -H 'Accept: text/plain'".
    /// Then the rest of the old line is the guess.
    pub fn reuse(self: *History, arena: Allocator, line: []const u8, q: Query) Allocator.Error!?[]const u8 {
        if (std.mem.indexOfScalar(u8, line, '\n') != null) return null;
        const cut = (std.mem.lastIndexOfScalar(u8, line, ' ') orelse return null) + 1;
        const head = line[0..cut];
        // One word is only the program: no word can have changed yet.
        if (std.mem.indexOfScalar(u8, std.mem.trim(u8, head, " "), ' ') == null) return null;
        // The start of the next word is typed already. The guess must go on from it.
        const word = line[cut..];
        if (self.lastRest(head, q)) |rest| {
            if (try goesOn(arena, line, word, rest, q)) |more| return more;
        }
        if (self.usualRest(head)) |rest| {
            if (try goesOn(arena, line, word, rest, q)) |more| return more;
        }
        return null;
    }

    /// The command that ran just before, when it is `head` with one word changed
    /// to a word that looks like it.
    fn lastRest(self: *const History, head: []const u8, q: Query) ?[]const u8 {
        const prev = q.prev orelse return null;
        if (prev >= self.entries.items.len) return null;
        const f = shape.fit(self.entries.items[prev].cmd, head) orelse return null;
        return if (shape.alike(f.old, f.new)) f.rest else null;
    }

    /// `findUsualRest` reads many lines. The answer is kept for the next key press:
    /// `head` only changes when a word is done.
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

    /// All old lines that are `head` with one word changed. When most of them go on
    /// the same way, and with different words in that place, that is the guess.
    /// Only lines that start with the same two words are read. That keeps it fast,
    /// and nearly all good guesses come from them.
    fn findUsualRest(self: *const History, head: []const u8) ?[]const u8 {
        const first = (std.mem.indexOfScalar(u8, head, ' ') orelse return null) + 1;
        const second = (std.mem.indexOfScalarPos(u8, head, first, ' ') orelse return null) + 1;
        // Two words typed: the changed word would be the third.
        if (second == head.len) return null;
        const r = self.range(head[0..second]);
        const ids = self.order.items[r.lo..r.hi];
        // Which rest do more than half of them have? One walk finds it.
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
        // Count them, and look for two different words in the changed place.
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

    /// What usually comes right after the last command. This is for an empty line.
    /// Only a sure guess is given: it came after that command 3 times or more,
    /// and at least every second time.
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

    /// The most used folders that have `needle` in their name. See Places.jump.
    pub fn jump(self: *const History, needle: []const u8, out: []Spot) usize {
        return self.places.jump(needle, self.seq, out);
    }

    /// The newest `n` commands, newest first. For model context.
    pub fn recent(self: *const History, out: [][]const u8) usize {
        var filled: usize = 0;
        var limit: u64 = std.math.maxInt(u64);
        while (filled < out.len) {
            var newest: ?*const Entry = null;
            for (self.entries.items) |*e| {
                if (e.last_seq >= limit) continue;
                if (newest == null or e.last_seq > newest.?.last_seq) newest = e;
            }
            const b = newest orelse break;
            out[filled] = b.cmd;
            filled += 1;
            limit = b.last_seq;
        }
        return filled;
    }

    /// Load a zsh history file. Both the plain and the extended format work.
    /// `known` says how often each command is in the daemon's own file.
    /// That many of its newest runs are left out here, so they do not count twice.
    pub fn importZsh(self: *History, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
        return self.importFile(ZshReader, text, known);
    }

    /// Load a bash history file. `known` is as in `importZsh`.
    pub fn importBash(self: *History, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
        return self.importFile(BashReader, text, known);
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
            // Same rule as for live commands: one with a secret is not kept.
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
        // The file has no shell names in it. The line before is the best guess for "ran before".
        var prev: ?u32 = null;
        for (cmds.items) |cmd| {
            prev = if (cmd.len > 0) try self.record(.{ .cmd = cmd, .prev = prev }) else null;
        }
    }
};

/// Reads the commands out of a zsh history file, one by one.
pub const ZshReader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    cmd: std.ArrayList(u8) = .empty,

    pub fn init(text: []const u8) ZshReader {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn deinit(self: *ZshReader, gpa: Allocator) void {
        self.cmd.deinit(gpa);
    }

    /// The next command, or null at the end. The text is good until the next call.
    pub fn next(self: *ZshReader, gpa: Allocator) Allocator.Error!?[]const u8 {
        self.cmd.clearRetainingCapacity();
        while (self.lines.next()) |raw| {
            var line = raw;
            if (self.cmd.items.len == 0) line = afterTimestamp(line) orelse line;
            // A backslash at the end means the command goes on.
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

/// Reads the commands out of a bash history file, one by one.
/// With HISTTIMEFORMAT set, bash writes a line like "#1700000000" before each command.
/// Then a command is all the lines up to the next such line. Without it, each line is a command.
pub const BashReader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    cmd: std.ArrayList(u8) = .empty,
    /// True once a line with a time was seen.
    timed: bool = false,

    pub fn init(text: []const u8) BashReader {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn deinit(self: *BashReader, gpa: Allocator) void {
        self.cmd.deinit(gpa);
    }

    /// The next command, or null at the end. The text is good until the next call.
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
        // The file ends with a line break. That is not a part of the last command.
        const last = std.mem.trimEnd(u8, self.cmd.items, "\n");
        return if (last.len > 0) last else null;
    }

    /// "#" and then digits only.
    fn isTimeLine(line: []const u8) bool {
        if (line.len < 2 or line[0] != '#') return false;
        for (line[1..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
};

/// Compares the text of an entry with a given text. For the searches in `order`.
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

/// The part of `rest` after the letters of `word`, which are typed already.
/// Null when it does not start with them, or when one of its words fails the check.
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

/// Where the next piece of `cmd` ends, starting at `pos`.
/// A piece is a word with the blanks in front of it.
/// Inside a word a piece also ends after "/", "=" and a quote:
/// "src/" is a piece, so is "--name=", and so is the quote that opens a text.
/// Returns `pos` when the command or its line ends there.
fn pieceEnd(cmd: []const u8, pos: usize) usize {
    var i = pos;
    while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t')) i += 1;
    if (i == cmd.len or cmd[i] == '\n') return pos;
    while (i < cmd.len) : (i += 1) {
        switch (cmd[i]) {
            ' ', '\t', '\n' => return i,
            '/', '=', '"', '\'' => return i + 1,
            else => {},
        }
    }
    return i;
}

/// True when the piece of `cmd` at `pos` is exactly `piece`.
fn hasPiece(cmd: []const u8, pos: usize, piece: []const u8) bool {
    const end = pos + piece.len;
    if (cmd.len < end or !std.mem.eql(u8, cmd[pos..end], piece)) return false;
    return pieceEnd(cmd, pos) == end;
}

/// The word of `cmd` that starts at `at`.
fn wordAt(cmd: []const u8, at: usize) []const u8 {
    if (at >= cmd.len) return "";
    const rest = cmd[at..];
    return rest[0 .. std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len];
}

/// The command of a line in the extended format: ": 1700000000:0;command".
/// Null for a plain line. ": > file; ls" is a plain line too.
fn afterTimestamp(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, ": ")) return null;
    var i: usize = 2;
    // Two numbers: when it started, and how long it ran.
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

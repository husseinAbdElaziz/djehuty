//! How likely each command is right now.
//! The numbers come from replaying a real shell history: zig build replay.

const std = @import("std");
const testing = std.testing;
const history = @import("../history.zig");
const Entry = history.Entry;
const History = history.History;
const Range = history.Range;
const Query = history.Query;
const places_mod = @import("places.zig");
const fade = places_mod.fade;

/// A count fades to half after this many commands.
pub const fast_half: f32 = 5;
pub const slow_half: f32 = 500;
/// How much a habit counts compared to recent use.
const slow_weight: f32 = 0.02;
/// Weight for coming after the last command before, and how fast that fades.
const follow_weight: f32 = 1;
const follow_half: f32 = 100;
/// Multiplied by the command's share of what you run in this folder or project.
const place_weight: f32 = 15;
const project_weight: f32 = 7;

/// Keeps old commands sorted by last use when their weight is almost zero.
const tiny: f32 = 1e-30;

/// The query that the bonus values belong to.
pub const Primed = struct {
    prev: ?u32,
    cwd: u64,
    root: u64,
    seq: u32,
};

fn weight(self: *const History, id: u32) f32 {
    const e = &self.entries.items[id];
    const age = self.seq - e.last_seq;
    const w = e.fast * fade(age, fast_half) + slow_weight * e.slow * fade(age, slow_half) +
        tiny * @as(f32, @floatFromInt(e.last_seq));
    return if (e.mark == self.mark) w + e.bonus else w;
}

/// The weight and the count of one command. `uses` is 0 when we didn't need it yet.
pub const Rank = struct { w: f32 = 0, uses: u32 = 0 };

/// The ranks for a part of `order`. Call `prime` first.
/// A key reads thousands of them, and the next key mostly the same ones. So they are close
/// together, and we only calculate each one once per prompt.
pub fn rank(self: *History, r: Range) []const Rank {
    const ranks = self.ranks.items[r.lo..r.hi];
    for (ranks, self.order.items[r.lo..r.hi]) |*one, id| {
        if (one.uses == 0) one.* = .{ .w = weight(self, id), .uses = self.entries.items[id].count };
    }
    return ranks;
}

/// Real weights are never below zero.
const not_yet: f32 = -1;

/// The same for a part of `urls`, only the weights.
pub fn rankUrls(self: *History, r: Range) []const f32 {
    const ws = self.urls.weights.items[r.lo..r.hi];
    for (ws, self.urls.list.items[r.lo..r.hi]) |*w, ref| {
        if (w.* == not_yet) w.* = weight(self, ref.id);
    }
    return ws;
}

/// Where the group that starts at `lo` ends. `ctx.same(i)` says if a place is still in the group.
/// The list is sorted, so this can jump and doesn't look at each one.
pub fn groupEnd(lo: usize, hi: usize, ctx: anytype) usize {
    var known = lo;
    var step: usize = 1;
    while (known + step < hi and ctx.same(known + step)) : (step *= 2) known += step;
    var from = known + 1;
    var to = @min(known + step, hi);
    while (from < to) {
        const mid = from + (to - from) / 2;
        if (ctx.same(mid)) from = mid + 1 else to = mid;
    }
    return from;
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
        boost(self, u.id, scale * u.w * fade(self.seq - u.last_seq, places_mod.half) / total);
    }
}

/// Sets the extra weight of the commands that fit this query.
/// Every key of a word asks the same query, so we keep the last result.
pub fn prime(self: *History, q: Query) void {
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
    @memset(self.ranks.items, .{});
    @memset(self.urls.weights.items, not_yet);
    self.mark +%= 1;
    if (self.mark == 0) {
        for (self.entries.items) |*e| e.mark = 0;
        self.mark = 1;
    }
    if (q.prev) |prev| {
        var after = self.follows.after(prev);
        while (after.next()) |f| {
            const times: f32 = @floatFromInt(f.count);
            boost(self, f.cmd, follow_weight * times * fade(self.seq - f.last_seq, follow_half));
        }
    }
    if (self.places.find(q.cwd)) |place| boostPlace(self, place, place_weight);
    if (q.root.len > 0 and !std.mem.eql(u8, q.root, q.cwd)) {
        if (self.places.find(q.root)) |place| boostPlace(self, place, project_weight);
    }
}

test "the end of a group is found in any place" {
    const Below = struct {
        end: usize,
        fn same(self: @This(), i: usize) bool {
            return i < self.end;
        }
    };
    for (1..40) |end| {
        for (end..40) |hi| try testing.expectEqual(end, groupEnd(0, hi, Below{ .end = end }));
    }
    try testing.expectEqual(@as(usize, 8), groupEnd(7, 8, Below{ .end = 99 }));
}

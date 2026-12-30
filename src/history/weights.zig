//! How likely each command is right now.
//! The numbers come from replaying a real shell history: zig build replay.

const std = @import("std");
const history = @import("../history.zig");
const Entry = history.Entry;
const History = history.History;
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
    seq: u64,
};

pub fn weight(self: *History, e: *Entry) f32 {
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
    self.mark +%= 1;
    if (self.mark == 0) {
        for (self.entries.items) |*e| e.mark = 0;
        self.mark = 1;
    }
    if (q.prev) |prev| {
        if (self.follows.getPtr(prev)) |after| {
            for (after.list.items) |f| {
                const times: f32 = @floatFromInt(f.count);
                boost(self, f.next, follow_weight * times * fade(self.seq - f.last_seq, follow_half));
            }
        }
    }
    if (self.places.find(q.cwd)) |place| boostPlace(self, place, place_weight);
    if (q.root.len > 0 and !std.mem.eql(u8, q.root, q.cwd)) {
        if (self.places.find(q.root)) |place| boostPlace(self, place, project_weight);
    }
}

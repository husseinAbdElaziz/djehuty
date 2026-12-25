//! The folders the user works in, and which commands are run where.
//! It answers two questions:
//!   "what is usually run in this folder?"   (for the grey text and the list)
//!   "which folder has this in its name?"    (to jump there with "cd")

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A count fades to half after this many commands.
pub const half: f32 = 2000;
const max_places = 2048;
const max_uses = 512;
/// The number of a command that is gone. See `remap`.
pub const gone = std.math.maxInt(u32);

/// How much of a count is left after `age` commands: 2^(-age / half_life).
pub fn fade(age: u64, half_life: f32) f32 {
    const x = @as(f32, @floatFromInt(@min(age, 1 << 24))) / half_life;
    // Never all the way to zero: a very old count is still more than none.
    return @exp2(-@min(x, 120));
}

/// One command that was run in a folder.
pub const Use = struct {
    id: u32,
    /// Fading count. This is the value at `last_seq`.
    w: f32,
    last_seq: u64,
};

pub const Place = struct {
    path: []const u8,
    /// Fading count of all commands run here. This is the value at `last_seq`.
    total: f32 = 0,
    last_seq: u64 = 0,
    uses: std.ArrayList(Use) = .empty,

    pub fn weight(self: *const Place, seq: u64) f32 {
        return self.total * fade(seq - self.last_seq, half);
    }
};

pub const Spot = struct {
    path: []const u8,
    w: f32,
};

pub const Places = struct {
    gpa: Allocator,
    /// Owns the paths.
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(Place) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn init(gpa: Allocator) Places {
        return .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Places) void {
        for (self.list.items) |*p| p.uses.deinit(self.gpa);
        self.list.deinit(self.gpa);
        self.index.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn find(self: *const Places, path: []const u8) ?*const Place {
        const i = self.index.get(path) orelse return null;
        return &self.list.items[i];
    }

    /// Command number `id` was run in `path`, as command number `seq` overall.
    pub fn bump(self: *Places, path: []const u8, id: u32, seq: u64) Allocator.Error!void {
        if (path.len == 0 or path[0] != '/') return;
        const at = self.index.get(path) orelse blk: {
            if (self.list.items.len >= max_places) try self.dropWeak(seq);
            const owned = try self.arena.allocator().dupe(u8, path);
            try self.list.append(self.gpa, .{ .path = owned, .last_seq = seq });
            errdefer _ = self.list.pop();
            const i: u32 = @intCast(self.list.items.len - 1);
            try self.index.put(self.gpa, owned, i);
            break :blk i;
        };
        const p = &self.list.items[at];
        p.total = p.weight(seq) + 1;
        p.last_seq = seq;
        for (p.uses.items) |*u| {
            if (u.id != id) continue;
            u.w = u.w * fade(seq - u.last_seq, half) + 1;
            u.last_seq = seq;
            return;
        }
        if (p.uses.items.len >= max_uses) dropWeakUses(p, seq);
        try p.uses.append(self.gpa, .{ .id = id, .w = 1, .last_seq = seq });
    }

    /// Keep the half of the commands that is used most in this folder.
    fn dropWeakUses(p: *Place, seq: u64) void {
        std.mem.sort(Use, p.uses.items, seq, struct {
            fn heavier(s: u64, a: Use, b: Use) bool {
                return a.w * fade(s - a.last_seq, half) > b.w * fade(s - b.last_seq, half);
            }
        }.heavier);
        p.uses.shrinkRetainingCapacity(p.uses.items.len / 2);
    }

    /// Keep the half of the folders that is used most. Memory stays bounded.
    fn dropWeak(self: *Places, seq: u64) Allocator.Error!void {
        const gpa = self.gpa;
        const n = self.list.items.len;
        // Everything that can fail comes first. Nothing of ours changes if memory runs out.
        const weights = try gpa.alloc(f32, n);
        defer gpa.free(weights);
        for (self.list.items, weights) |*p, *w| w.* = p.weight(seq);
        std.mem.sort(f32, weights, {}, std.sort.desc(f32));
        const cut = weights[n / 2];
        // Folders with exactly the weight of the cut fill the places that are left.
        var above: usize = 0;
        while (above < n and weights[above] > cut) above += 1;
        var ties_left = n / 2 - @min(above, n / 2);

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        errdefer index.deinit(gpa);
        try index.ensureTotalCapacity(gpa, @intCast(n));
        const paths = try gpa.alloc([]const u8, n);
        defer gpa.free(paths);
        for (self.list.items, paths) |*p, *dst| {
            const w = p.weight(seq);
            var keep = w > cut;
            if (!keep and w == cut and ties_left > 0) {
                ties_left -= 1;
                keep = true;
            }
            dst.* = if (keep) try arena.allocator().dupe(u8, p.path) else "";
        }

        var kept: usize = 0;
        for (self.list.items, paths) |*p, path| {
            if (path.len == 0) {
                p.uses.deinit(gpa);
                continue;
            }
            p.path = path;
            index.putAssumeCapacity(path, @intCast(kept));
            self.list.items[kept] = p.*;
            kept += 1;
        }
        self.list.shrinkRetainingCapacity(kept);
        self.index.deinit(gpa);
        self.index = index;
        self.arena.deinit();
        self.arena = arena;
    }

    /// The commands got new numbers. `new_ids[old]` is the new one, or `gone`.
    pub fn remap(self: *Places, new_ids: []const u32) void {
        for (self.list.items) |*p| {
            var kept: usize = 0;
            for (p.uses.items) |u| {
                const id = new_ids[u.id];
                if (id == gone) continue;
                p.uses.items[kept] = .{ .id = id, .w = u.w, .last_seq = u.last_seq };
                kept += 1;
            }
            p.uses.shrinkRetainingCapacity(kept);
        }
    }

    /// The most used folders that have `needle` in their name. Big and small letters are the same.
    /// Fills `out`, best first. Returns how many. The paths live until the next `bump`.
    pub fn jump(self: *const Places, needle: []const u8, seq: u64, out: []Spot) usize {
        if (needle.len == 0 or out.len == 0) return 0;
        var n: usize = 0;
        for (self.list.items) |*p| {
            const name = std.fs.path.basename(p.path);
            const at = indexOfIgnoreCase(name, needle) orelse continue;
            // A name that starts with what was typed is the better match.
            const w = p.weight(seq) * @as(f32, if (at == 0) 2 else 1);
            if (n == out.len and w <= out[n - 1].w) continue;
            var i: usize = @min(n, out.len - 1);
            while (i > 0 and out[i - 1].w < w) : (i -= 1) out[i] = out[i - 1];
            out[i] = .{ .path = p.path, .w = w };
            if (n < out.len) n += 1;
        }
        return n;
    }
};

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

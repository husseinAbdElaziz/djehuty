//! The URLs in past commands, sorted by their text.
//! So "curl https://api." finds the hosts and paths you used before.

const std = @import("std");
const Allocator = std.mem.Allocator;
const table = @import("table.zig");
const Texts = table.Texts;
const none = table.none;

const schemes = [_][]const u8{ "https://", "http://" };

/// Where a URL is inside a command.
pub const Ref = struct { id: u32, start: u16, len: u16 };

const Range = @import("../history.zig").Range;

pub const Urls = struct {
    /// Sorted by the URL text, except while we load many commands.
    list: std.ArrayList(Ref) = .empty,
    /// The weights for the last query, in the sequence of `list`. See weights.rankUrls.
    weights: std.ArrayList(f32) = .empty,

    pub fn deinit(self: *Urls, gpa: Allocator) void {
        self.list.deinit(gpa);
        self.weights.deinit(gpa);
    }

    /// Adds the URLs of command `id`. With `sorted` false, call `sort` at the end.
    pub fn add(self: *Urls, gpa: Allocator, texts: Texts, id: u32, sorted: bool) Allocator.Error!void {
        const cmd = texts.of(id);
        var from: usize = 0;
        while (find(cmd, from)) |span| : (from = span.start + span.len) {
            const ref: Ref = .{ .id = id, .start = @intCast(span.start), .len = @intCast(span.len) };
            const at = if (sorted)
                std.sort.partitionPoint(Ref, self.list.items, TextRef{ .texts = texts, .text = text(texts, ref) }, TextRef.sortsBefore)
            else
                self.list.items.len;
            try self.weights.append(gpa, 0);
            errdefer _ = self.weights.pop();
            try self.list.insert(gpa, at, ref);
        }
    }

    pub fn sort(self: *Urls, texts: Texts) void {
        std.mem.sort(Ref, self.list.items, texts, struct {
            fn lessThan(all: Texts, a: Ref, b: Ref) bool {
                return std.mem.order(u8, text(all, a), text(all, b)) == .lt;
            }
        }.lessThan);
    }

    /// The history renumbered its commands. `new_ids[old]` is the new number, or `none`.
    /// The text didn't change, so the order stays.
    pub fn remap(self: *Urls, new_ids: []const u32) void {
        var kept: usize = 0;
        for (self.list.items) |ref| {
            const id = new_ids[ref.id];
            if (id == none) continue;
            self.list.items[kept] = .{ .id = id, .start = ref.start, .len = ref.len };
            kept += 1;
        }
        self.list.shrinkRetainingCapacity(kept);
        self.weights.shrinkRetainingCapacity(kept);
    }

    /// The URLs that start with `typed`.
    pub fn range(self: *const Urls, texts: Texts, typed: []const u8) Range {
        const ref: TextRef = .{ .texts = texts, .text = typed };
        const lo = std.sort.partitionPoint(Ref, self.list.items, ref, TextRef.sortsBefore);
        const len = std.sort.partitionPoint(Ref, self.list.items[lo..], ref, TextRef.isStartOf);
        return .{ .lo = lo, .hi = lo + len };
    }
};

pub fn text(texts: Texts, ref: Ref) []const u8 {
    return texts.of(ref.id)[ref.start..][0..ref.len];
}

const TextRef = struct {
    texts: Texts,
    text: []const u8,

    fn sortsBefore(self: TextRef, ref: Ref) bool {
        return std.mem.order(u8, text(self.texts, ref), self.text) == .lt;
    }

    fn isStartOf(self: TextRef, ref: Ref) bool {
        return std.mem.startsWith(u8, text(self.texts, ref), self.text);
    }
};

/// True when `word` can be the start of a URL: "http", "https:/", "https://api.".
pub fn startsUrl(word: []const u8) bool {
    if (!std.mem.startsWith(u8, word, "http")) return false;
    for (schemes) |scheme| {
        if (std.mem.startsWith(u8, word, scheme) or std.mem.startsWith(u8, scheme, word)) return true;
    }
    return false;
}

/// Where the next part of `url` ends, after the first `typed` letters.
/// A part is the host or one folder, with its slash.
pub fn partEnd(url: []const u8, typed: usize) usize {
    const host = (std.mem.indexOf(u8, url, "://") orelse return url.len) + 3;
    const slash = std.mem.indexOfScalarPos(u8, url, @max(typed, host), '/') orelse return url.len;
    return slash + 1;
}

const Span = struct { start: usize, len: usize };

/// The next URL in `cmd`, from `from` on.
/// It ends before "?" and "#", so what comes after is never suggested.
fn find(cmd: []const u8, from: usize) ?Span {
    var at = from;
    while (std.mem.indexOfPos(u8, cmd, at, "http")) |start| {
        at = start + 4;
        if (start > 0 and std.ascii.isAlphanumeric(cmd[start - 1])) continue;
        const rest = cmd[start..];
        const host_at = for (schemes) |scheme| {
            if (std.mem.startsWith(u8, rest, scheme)) break scheme.len;
        } else continue;
        var end = host_at;
        while (end < rest.len and isUrlChar(rest[end])) end += 1;
        at = start + end;
        const host = rest[host_at..end];
        const host_len = std.mem.indexOfScalar(u8, host, '/') orelse host.len;
        // "user@host" can hold a name or a token, so we skip it.
        if (host_len == 0 or std.mem.indexOfScalar(u8, host[0..host_len], '@') != null) continue;
        return .{ .start = start, .len = end };
    }
    return null;
}

fn isUrlChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~:/@%+=,", c) != null;
}

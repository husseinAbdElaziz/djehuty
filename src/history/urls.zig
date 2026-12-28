//! The URLs in past commands, sorted by their text.
//! So "curl https://api." finds the hosts and paths you used before.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Entry = @import("../history.zig").Entry;
const gone = @import("places.zig").gone;

const schemes = [_][]const u8{ "https://", "http://" };

/// Where a URL is inside a command.
pub const Ref = struct { id: u32, start: u16, len: u16 };

pub const Range = struct { lo: usize, hi: usize };

pub const Urls = struct {
    /// Sorted by the URL text, except while we load many commands.
    list: std.ArrayList(Ref) = .empty,

    pub fn deinit(self: *Urls, gpa: Allocator) void {
        self.list.deinit(gpa);
    }

    /// Adds the URLs of command `id`. With `sorted` false, call `sort` at the end.
    pub fn add(self: *Urls, gpa: Allocator, entries: []const Entry, id: u32, sorted: bool) Allocator.Error!void {
        const cmd = entries[id].cmd;
        var from: usize = 0;
        while (find(cmd, from)) |span| : (from = span.start + span.len) {
            const ref: Ref = .{ .id = id, .start = @intCast(span.start), .len = @intCast(span.len) };
            const at = if (sorted)
                std.sort.partitionPoint(Ref, self.list.items, TextRef{ .entries = entries, .text = text(entries, ref) }, TextRef.sortsBefore)
            else
                self.list.items.len;
            try self.list.insert(gpa, at, ref);
        }
    }

    pub fn sort(self: *Urls, entries: []const Entry) void {
        std.mem.sort(Ref, self.list.items, entries, struct {
            fn lessThan(all: []const Entry, a: Ref, b: Ref) bool {
                return std.mem.order(u8, text(all, a), text(all, b)) == .lt;
            }
        }.lessThan);
    }

    /// The history renumbered its commands. `new_ids[old]` is the new number, or `gone`.
    /// The text didn't change, so the order stays.
    pub fn remap(self: *Urls, new_ids: []const u32) void {
        var kept: usize = 0;
        for (self.list.items) |ref| {
            const id = new_ids[ref.id];
            if (id == gone) continue;
            self.list.items[kept] = .{ .id = id, .start = ref.start, .len = ref.len };
            kept += 1;
        }
        self.list.shrinkRetainingCapacity(kept);
    }

    /// The URLs that start with `typed`.
    pub fn range(self: *const Urls, entries: []const Entry, typed: []const u8) Range {
        const ref: TextRef = .{ .entries = entries, .text = typed };
        const lo = std.sort.partitionPoint(Ref, self.list.items, ref, TextRef.sortsBefore);
        const len = std.sort.partitionPoint(Ref, self.list.items[lo..], ref, TextRef.isStartOf);
        return .{ .lo = lo, .hi = lo + len };
    }
};

pub fn text(entries: []const Entry, ref: Ref) []const u8 {
    return entries[ref.id].cmd[ref.start..][0..ref.len];
}

const TextRef = struct {
    entries: []const Entry,
    text: []const u8,

    fn sortsBefore(self: TextRef, ref: Ref) bool {
        return std.mem.order(u8, text(self.entries, ref), self.text) == .lt;
    }

    fn isStartOf(self: TextRef, ref: Ref) bool {
        return std.mem.startsWith(u8, text(self.entries, ref), self.text);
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

//! An old line with one word changed.
//! "curl site/users/1 -H 'Accept: text/plain'" fits "curl site/users/2 ".

const std = @import("std");

pub const Fit = struct {
    /// What the old line has after the typed words.
    rest: []const u8,
    /// The word that changed: in the old line, and as typed now.
    old: []const u8,
    new: []const u8,
};

/// `head` is what was typed, up to the last space.
/// The old line fits when it starts with the same words, but one, and then goes on.
/// The first word is the program. It must be the same.
pub fn fit(old_line: []const u8, head: []const u8) ?Fit {
    var old_words = std.mem.tokenizeScalar(u8, old_line, ' ');
    var typed_words = std.mem.tokenizeScalar(u8, head, ' ');
    var found: Fit = .{ .rest = "", .old = "", .new = "" };
    var first = true;
    while (typed_words.next()) |typed| {
        const old = old_words.next() orelse return null;
        defer first = false;
        if (std.mem.eql(u8, old, typed)) continue;
        if (first or found.old.len > 0) return null;
        found.old = old;
        found.new = typed;
    }
    if (found.old.len == 0) return null;
    found.rest = old_words.rest();
    if (found.rest.len == 0 or std.mem.indexOfScalar(u8, found.rest, '\n') != null) return null;
    return found;
}

/// True when two words start or end with the same two letters: "users/1" and "users/2".
/// A flag is never like another flag: "-m" and "-a" want different things after them.
pub fn alike(a: []const u8, b: []const u8) bool {
    if (a.len < 2 or b.len < 2) return false;
    if (a[0] == '-' or b[0] == '-') return false;
    return std.mem.eql(u8, a[0..2], b[0..2]) or std.mem.eql(u8, a[a.len - 2 ..], b[b.len - 2 ..]);
}

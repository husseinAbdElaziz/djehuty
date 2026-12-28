//! Names for a new branch, from your changes.
//! After `git checkout -b ` or `git switch -c ` a local model writes a commit subject,
//! and we make the name from it: "fix: check the version" becomes "fix/check-version".
//! Asked for a name directly, the small Apple model gave much worse ones.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const menu = @import("../menu.zig");
const commit = @import("commit.zig");

const max_words = 5;
const max_name = 50;

/// The cursor is in the name of a new branch, at the end of the line.
pub const Spot = struct {
    typed_len: usize,
};

/// The new name on this line, when this model may read the changes.
/// `expanded` is the line with the alias replaced. Both end with the name.
pub fn spotFor(provider: *const config.Provider, buffer: []const u8, expanded: []const u8) ?Spot {
    // The changes are the user's code, so they stay on this machine.
    if (!provider.isLocal()) return null;
    const spot = find(expanded) orelse return null;
    // The name, with the space before it.
    const tail = expanded[expanded.len - spot.typed_len - 1 ..];
    return if (std.mem.endsWith(u8, buffer, tail)) spot else null;
}

/// Null when the line doesn't end in the name of a new branch.
pub fn find(line: []const u8) ?Spot {
    const found = scan(line) orelse return null;
    if (found.end != line.len) return null;
    const typed = line[found.start..];
    if (typed.len > max_name or (typed.len > 0 and !menu.isSafeRef(typed))) return null;
    return .{ .typed_len = typed.len };
}

/// Cuts an old name off the grey text: "git ch" gets "eckout -b " and not the
/// branch of last week. That one exists already.
pub fn cutOldName(provider: *const config.Provider, arena: Allocator, line: []const u8, ghost: []const u8) Allocator.Error![]const u8 {
    if (ghost.len == 0 or !provider.isLocal()) return ghost;
    const found = scan(try std.mem.concat(arena, u8, &.{ line, ghost })) orelse return ghost;
    return if (found.start >= line.len) ghost[0 .. found.start - line.len] else ghost;
}

const Found = struct { start: usize, end: usize };

const State = enum { start, git, checkout, @"switch", name, other };

/// The last new branch name on the line.
fn scan(line: []const u8) ?Found {
    var state: State = .start;
    var found: ?Found = null;
    var i: usize = 0;
    while (true) {
        while (i < line.len and commit.isBlank(line[i])) i += 1;
        if (i == line.len) break;
        const word = commit.nextWord(line, i);
        i = word.end;
        if (word.separator) {
            state = .start;
            continue;
        }
        const text = line[word.start..word.end];
        switch (state) {
            .start => state = if (std.mem.eql(u8, text, "git")) .git else .other,
            // Skip "git -C folder checkout", it runs in another folder.
            .git => state = if (std.mem.eql(u8, text, "checkout")) .checkout else if (std.mem.eql(u8, text, "switch")) .@"switch" else .other,
            .checkout => if (menu.inList(&.{ "-b", "-B" }, text)) {
                state = .name;
            },
            .@"switch" => if (menu.inList(&.{ "-c", "-C", "--create", "--force-create" }, text)) {
                state = .name;
            },
            .name => {
                found = .{ .start = word.start, .end = word.end };
                state = .other;
            },
            .other => {},
        }
    }
    // The line ends with "-b ", so the name starts here.
    if (state == .name and commit.isBlank(line[line.len - 1])) return .{ .start = line.len, .end = line.len };
    return found;
}

/// How the commit subject must start, to go on from the typed name.
/// "fix/tab-ui" gives "fix: tab ui".
pub fn subjectStart(arena: Allocator, typed: []const u8) Allocator.Error![]const u8 {
    const dir, const rest = split(typed);
    const words = try arena.dupe(u8, std.mem.trim(u8, rest, "-"));
    std.mem.replaceScalar(u8, words, '-', ' ');
    // Other folders, like "feature/" or a user name, mean nothing in a subject.
    if (dir.len == 0 or !menu.inList(&.{ "feat", "fix", "docs", "test", "refactor", "chore" }, dir[0 .. dir.len - 1])) return words;
    return std.fmt.allocPrint(arena, "{s}: {s}", .{ dir[0 .. dir.len - 1], words });
}

/// The rest of the name, as grey text. `taken` has the branches that exist.
/// Null when the subject gives no new name that starts with `typed`.
pub fn suffix(arena: Allocator, typed: []const u8, answer: []const u8, taken: []const []const u8) Allocator.Error!?[]const u8 {
    const subject = commit.subjectOf(answer);
    const has_type = commit.hasType(subject);
    const words = try slug(arena, if (has_type) subject[std.mem.indexOfScalar(u8, subject, ':').? + 1 ..] else subject);
    if (words.len == 0) return null;

    const dir, _ = split(typed);
    var lead = dir;
    if (dir.len == 0 and has_type and usesFolders(taken)) {
        const kind = subject[0..std.mem.indexOfNone(u8, subject, "abcdefghijklmnopqrstuvwxyz").?];
        lead = try std.fmt.allocPrint(arena, "{s}/", .{kind});
    }
    const full = try std.mem.concat(arena, u8, &.{ lead, words });
    // The user can also leave the type out.
    for ([_][]const u8{ full, words }) |name| {
        // Ignore case, but keep what the user typed.
        if (name.len <= typed.len or !std.ascii.startsWithIgnoreCase(name, typed)) continue;
        for (taken) |old| {
            if (std.ascii.eqlIgnoreCase(old, name)) return null;
        }
        return name[typed.len..];
    }
    return null;
}

/// "fix/tab" is "fix/" and "tab".
fn split(name: []const u8) struct { []const u8, []const u8 } {
    const at = if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| slash + 1 else 0;
    return .{ name[0..at], name[at..] };
}

/// True when the project has names like "fix/text", or no other names to look at.
fn usesFolders(taken: []const []const u8) bool {
    var others: usize = 0;
    for (taken) |name| {
        if (std.mem.indexOfScalar(u8, name, '/') != null) return true;
        if (!menu.inList(&.{ "main", "master", "develop" }, name)) others += 1;
    }
    return others == 0;
}

/// "Check the Zig version" gives "check-zig-version". Only plain letters, digits and "-",
/// so the shell can't read anything else in it.
fn slug(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const small = [_][]const u8{ "a", "an", "and", "by", "for", "from", "in", "is", "it", "its", "of", "on", "the", "to", "with" };
    // What comes after these is a detail, so a name can stop there.
    const stops = [_][]const u8{ "after", "because", "before", "from", "if", "instead", "so", "when", "while", "without" };
    const lower = try std.ascii.allocLowerString(arena, text);
    for (lower) |*c| {
        if (!std.ascii.isAlphanumeric(c.*)) c.* = ' ';
    }
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var words = std.mem.tokenizeScalar(u8, lower, ' ');
    while (words.next()) |word| {
        if (n >= 2 and menu.inList(&stops, word)) break;
        if (menu.inList(&small, word)) continue;
        if (n == max_words or out.items.len + word.len + 1 > max_name) break;
        if (n > 0) try out.append(arena, '-');
        try out.appendSlice(arena, word);
        n += 1;
    }
    return out.items;
}

//! Names for a new branch, from your changes.
//! After `git checkout -b ` or `git switch -c ` a local model writes a commit subject,
//! and we make the name from it: "fix: check the version" becomes "fix/check-version".
//! Asked for a name directly, the small Apple model gave much worse ones.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const menu = @import("../menu.zig");
const commit = @import("commit.zig");
const isBlank = @import("words.zig").isBlank;
const nextWord = @import("words.zig").nextWord;

const max_words = 5;
const max_name = 50;

/// The cursor is in the name of a new branch, at the end of the line.
pub const Spot = struct {
    typed_len: usize,
};

/// The new name on this line.
/// `expanded` is the line with the alias replaced. Both end with the name.
pub fn spotFor(buffer: []const u8, expanded: []const u8) ?Spot {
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
pub fn cutOldName(arena: Allocator, line: []const u8, ghost: []const u8) Allocator.Error![]const u8 {
    if (ghost.len == 0) return ghost;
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
        while (i < line.len and isBlank(line[i])) i += 1;
        if (i == line.len) break;
        const word = nextWord(line, i);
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
    if (state == .name and isBlank(line[line.len - 1])) return .{ .start = line.len, .end = line.len };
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
    const stops = [_][]const u8{ "after", "because", "before", "from", "if", "instead", "into", "so", "when", "while", "without" };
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

test "the name of a new branch is found" {
    const lines = [_]struct { []const u8, []const u8 }{
        .{ "git checkout -b ", "" },
        .{ "git checkout -b fix/lo", "fix/lo" },
        .{ "git checkout --track -B x", "x" },
        .{ "git switch -c ", "" },
        .{ "git switch --create feat/", "feat/" },
        .{ "git stash && git checkout -b a", "a" },
    };
    for (lines) |line| {
        const spot = find(line[0]) orelse return error.NoSpot;
        try testing.expectEqualStrings(line[1], line[0][line[0].len - spot.typed_len ..]);
    }
    for ([_][]const u8{
        "",
        "git checkout ",
        // No space after "-b" yet.
        "git checkout -b",
        "git checkout main",
        // The name is done.
        "git checkout -b new ",
        "git checkout -b new origin/main",
        // "-c" and "-b" mean something else here.
        "git checkout -c ",
        "git switch -b ",
        "git commit -b ",
        "git -C other checkout -b ",
        "echo git checkout -b ",
        "git checkout -b $(date",
        "git checkout -b \"a",
        "git checkout -b x; ls ",
    }) |line| {
        testing.expect(find(line) == null) catch |err| {
            std.debug.print("found a name in: {s}\n", .{line});
            return err;
        };
    }
}

test "the name is found with an alias too" {
    const line = "git checkout -b ";
    try testing.expect(spotFor(line, line) != null);
    try testing.expect(spotFor("gcb fix", "git checkout -b fix") != null);
}

test "an old branch name is cut off the grey text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("eckout -b ", try cutOldName(arena, "git ch", "eckout -b feat/old"));
    try testing.expectEqualStrings("eckout main", try cutOldName(arena, "git ch", "eckout main"));
}

fn expectSuffix(want: ?[]const u8, typed: []const u8, answer: []const u8, taken: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const got = try suffix(arena_state.allocator(), typed, answer, taken);
    if (want) |w| try testing.expectEqualStrings(w, got orelse return error.NoName) else try testing.expect(got == null);
}

test "a commit subject becomes a branch name" {
    const folders = &.{ "main", "feat/old" };
    try expectSuffix("fix/check-powershell-version", "", "fix: check PowerShell version before installing", folders);
    try expectSuffix("feat/add-logout-menu", "", "\"feat(ui): Add a logout to the menu.\"", folders);
    // The first branch of a project.
    try expectSuffix("fix/check-version", "", "fix: check version", &.{"main"});
    // This project has no "/" in its names.
    try expectSuffix("check-version", "", "fix: check version", &.{ "main", "login" });
    try expectSuffix("add-logout", "", "Add logout", folders);
    // Goes on from what is typed.
    try expectSuffix("eck-version", "fix/ch", "fix: check version", folders);
    try expectSuffix("eck-version", "ch", "fix: check version", folders);
    try expectSuffix("check-version", "feature/", "fix: check version", folders);
    try expectSuffix(null, "fix/other", "fix: check version", folders);
    // It exists already.
    try expectSuffix(null, "", "feat: old", folders);
    // Only five words, and nothing that means something to the shell.
    try expectSuffix("one-two-three-four-five", "", "one two three four five six", folders);
    try expectSuffix("refactor/split-history-commit", "", "refactor: split history and commit into modules", folders);
    try expectSuffix("rm-rf-home", "", "$(rm -rf ~/home); `", folders);
    try expectSuffix(null, "", "", folders);
    try expectSuffix(null, "", "!!!", folders);
}

test "the typed name becomes the start of a subject" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("fix: tab ui", try subjectStart(arena, "fix/tab-ui"));
    try testing.expectEqualStrings("fix: ", try subjectStart(arena, "fix/"));
    try testing.expectEqualStrings("", try subjectStart(arena, "feature/"));
    try testing.expectEqualStrings("tab", try subjectStart(arena, "tab-"));
}

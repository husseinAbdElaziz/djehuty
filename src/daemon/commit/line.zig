//! Finds the message of `git commit -m "..."` on a command line.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const words = @import("../../shell_words.zig");
const max_subject = @import("subject.zig").max_subject;

/// The cursor is in the open message of `git commit -m "..."`.
pub const Spot = struct {
    /// How much of the message is typed. It's always at the end of the line.
    typed_len: usize,
    /// The quote that is open: " or '. 0 when no quote is typed yet.
    quote: u8,
    /// With "-a" git also commits changed files that aren't staged.
    all: bool,
};

/// The commit message on this line.
/// `expanded` is the line with the alias replaced. Both end with the message.
pub fn spotFor(buffer: []const u8, expanded: []const u8) ?Spot {
    const spot = find(expanded) orelse return null;
    // The message, with the quote or space before it.
    return if (words.sameEnd(buffer, expanded, spot.typed_len)) spot else null;
}

/// Null when the line isn't in a commit message.
pub fn find(line: []const u8) ?Spot {
    // The user is typing the last message on the line.
    var found = scan(line, 0) orelse return null;
    while (scan(line, found.start)) |later| found = later;
    if (!found.open) return null;
    const typed = line[found.start..];
    if (typed.len > max_subject) return null;
    // Skip messages with more lines or with text the shell expands.
    if (std.mem.indexOfAny(u8, typed, "\n$`") != null) return null;
    return .{ .typed_len = typed.len, .quote = found.quote, .all = found.all };
}

pub const Ahead = struct {
    /// The grey text, up to where an old commit message starts.
    ghost: []const u8,
    /// Set when a new commit message comes next. True when it has "-a".
    all: ?bool = null,
};

/// Cuts an old commit message off the grey text:
/// "git comm" gets "it -m \"" and not "it -m \"the message of last week\"".
/// The model writes a new one from there. `line` is what's typed.
pub fn cutOldMessage(arena: Allocator, line: []const u8, ghost: []const u8) Allocator.Error!Ahead {
    if (ghost.len == 0) return .{ .ghost = ghost };
    const whole = try std.mem.concat(arena, u8, &.{ line, ghost });
    const found = scan(whole, line.len) orelse return .{ .ghost = ghost };
    const kept = if (found.quote != 0) ghost[0 .. found.start - line.len] else ghost;
    return .{ .ghost = kept, .all = found.all };
}

const Found = struct {
    /// Right after the opening quote, or the end of the line when there's no quote yet.
    start: usize,
    quote: u8,
    all: bool,
    /// False when the message is already closed.
    open: bool,
};

/// The first commit message that starts after `after`.
/// A line can have more commands: "git add . && git commit -m ".
fn scan(line: []const u8, after: usize) ?Found {
    // "done": this commit has its message. A second "-m" is the body, and we skip that.
    var state: enum { start, git, commit, done, other } = .start;
    var all = false;
    // True after "-m", so the next word is the message.
    var message_next = false;
    var it: words.WordIter = .{ .line = line };
    while (it.next()) |word| {
        if (word.separator) {
            state = .start;
            all = false;
            message_next = false;
            continue;
        }
        const text = line[word.start..word.end];
        switch (state) {
            .start => state = if (std.mem.eql(u8, text, "git")) .git else .other,
            // Skip "git -C folder commit", it runs in another folder.
            .git => state = if (std.mem.eql(u8, text, "commit")) .commit else .other,
            .done, .other => {},
            .commit => {
                const long = "--message=";
                // Where the message starts, if this word has one.
                var at: ?usize = null;
                if (message_next) {
                    at = word.start;
                } else if (std.mem.eql(u8, text, "--amend")) {
                    // --amend changes the old commit, so the staged changes aren't everything.
                    state = .other;
                } else if (std.mem.eql(u8, text, "--all")) {
                    all = true;
                } else if (std.mem.eql(u8, text, "--message")) {
                    message_next = true;
                } else if (std.mem.startsWith(u8, text, long)) {
                    at = word.start + long.len;
                } else if (isShortFlags(text)) {
                    // "-am" is "-a" and "-m". After a flag that takes a value, the rest is
                    // that value: "-unormal" has no "-a".
                    for (text[1..], 2..) |c, n| {
                        if (c == 'a') all = true;
                        if (std.mem.indexOfScalar(u8, "mFCctuS", c) == null) continue;
                        if (c == 'm' and n == text.len) message_next = true;
                        break;
                    }
                }
                if (at) |message_at| {
                    state = .done;
                    message_next = false;
                    // Skip a message without quotes.
                    if (message_at >= word.end or (line[message_at] != '"' and line[message_at] != '\'')) continue;
                    if (message_at + 1 <= after) continue;
                    return .{
                        .start = message_at + 1,
                        .quote = line[message_at],
                        .all = all,
                        // Open when this quote isn't closed at the end of the line.
                        .open = word.end == line.len and word.open == line[message_at] and word.open_at == message_at,
                    };
                }
            },
        }
    }
    // The line ends with "-m ", so the message starts here without a quote yet.
    if (state == .commit and message_next and words.isBlank(line[line.len - 1]) and line.len > after)
        return .{ .start = line.len, .quote = 0, .all = all, .open = true };
    return null;
}

/// "-m", "-am": one dash, then letters only.
fn isShortFlags(text: []const u8) bool {
    if (text.len < 2 or text[0] != '-') return false;
    for (text[1..]) |c| {
        if (!std.ascii.isAlphabetic(c)) return false;
    }
    return true;
}

fn expectSpot(line: []const u8, typed: []const u8, quote: u8, all: bool) !void {
    const spot = find(line) orelse return error.NoSpot;
    try testing.expectEqualStrings(typed, line[line.len - spot.typed_len ..]);
    try testing.expectEqual(quote, spot.quote);
    try testing.expectEqual(all, spot.all);
}

test "the message of a commit is found while it is open" {
    try expectSpot("git commit -m \"", "", '"', false);
    try expectSpot("git commit -m \"fix the lo", "fix the lo", '"', false);
    try expectSpot("git commit -m 'fix", "fix", '\'', false);
    try expectSpot("git commit --message \"", "", '"', false);
    try expectSpot("git commit --message=\"add", "add", '"', false);
    // The quote isn't typed yet.
    try expectSpot("git commit -m ", "", 0, false);
    // "-a" in any form also commits files that aren't staged.
    try expectSpot("git commit -am \"", "", '"', true);
    try expectSpot("git commit -unormal -m \"", "", '"', false);
    // "am" is the value of "-u" here, so there's no "-m".
    try testing.expect(find("git commit -uam \"") == null);
    try expectSpot("git commit -a -m \"", "", '"', true);
    try expectSpot("git commit --all --no-verify -m \"up", "up", '"', true);
    // Only the last command of the line counts.
    try expectSpot("git add . && git commit -m \"", "", '"', false);
    try expectSpot("npm test; git commit -m \"a b", "a b", '"', false);
    // An escaped quote inside the message.
    try expectSpot("git commit -m \"say \\\"hi", "say \\\"hi", '"', false);
    // Two commits in one line: the second one is being typed.
    try expectSpot("git commit -m \"one\" && git commit -am \"tw", "tw", '"', true);
}

test "other lines are not a commit message" {
    for ([_][]const u8{
        "",
        "git commit",
        // No space after "-m" yet.
        "git commit -m",
        // The message is closed.
        "git commit -m \"done\"",
        "git commit -m \"done\" ",
        // The second "-m" is the body.
        "git commit -m \"subject\" -m \"",
        // No quote.
        "git commit -m fix",
        "git commit --amend -m \"",
        "git commit -F notes.txt ",
        "git push -m \"",
        "git -C other commit -m \"",
        "echo git commit -m \"",
        "git commit -m \"a\" && echo \"",
        // The shell expands this.
        "git commit -m \"$(date",
        "git commit -m \"one\ntwo",
        "git log --grep \"",
    }) |line| {
        testing.expect(find(line) == null) catch |err| {
            std.debug.print("found a spot in: {s}\n", .{line});
            return err;
        };
    }
}

test "the message is found with an alias too" {
    const line = "git commit -m \"";
    try testing.expect(spotFor(line, line) != null);

    // With an alias the typed line is shorter, but the message is the same.
    const typed = spotFor("gcmsg \"fix", "git commit --message \"fix").?;
    try testing.expectEqual(@as(usize, 3), typed.typed_len);
    try testing.expectEqual(@as(u8, '"'), typed.quote);
    const empty = spotFor("gcmsg ", "git commit --message ").?;
    try testing.expectEqual(@as(usize, 0), empty.typed_len);
    try testing.expectEqual(@as(u8, 0), empty.quote);
    // The two lines end differently, so something is wrong.
    try testing.expect(spotFor("gcmsg \"abc", "git commit --message \"fix") == null);
}

fn cut(arena: Allocator, line: []const u8, ghost: []const u8) ![]const u8 {
    return (try cutOldMessage(arena, line, ghost)).ghost;
}

test "grey text from the history stops where an old message starts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The model writes a new message, so cut the old one after its quote.
    try testing.expectEqualStrings("it -m \"", try cut(arena, "git comm", "it -m \"old words\""));
    try testing.expectEqualStrings("git commit -am '", try cut(arena, "", "git commit -am 'old words'"));
    try testing.expectEqualStrings(" && git commit -m \"", try cut(arena, "git add .", " && git commit -m \"old\" && git push"));
    try testing.expectEqualStrings("-message=\"", try cut(arena, "git commit -", "-message=\"old\""));

    // Nothing to cut.
    try testing.expectEqualStrings("tus", try cut(arena, "git sta", "tus"));
    try testing.expectEqualStrings("it -m ", try cut(arena, "git comm", "it -m "));
    try testing.expectEqualStrings("it --amend -m \"old\"", try cut(arena, "git comm", "it --amend -m \"old\""));
    try testing.expectEqualStrings(" -m \"body\"", try cut(arena, "git commit -m \"subject\"", " -m \"body\""));
    try testing.expectEqualStrings("", try cut(arena, "git comm", ""));

    // This also tells us that a commit message comes next.
    try testing.expectEqual(false, (try cutOldMessage(arena, "git comm", "it -m \"old words\"")).all);
    try testing.expectEqual(true, (try cutOldMessage(arena, "", "git commit -am 'old words'")).all);
    try testing.expectEqual(false, (try cutOldMessage(arena, "git comm", "it -m ")).all);
    try testing.expectEqual(null, (try cutOldMessage(arena, "git sta", "tus")).all);
    try testing.expectEqual(null, (try cutOldMessage(arena, "git comm", "it --amend -m \"old\"")).all);
}

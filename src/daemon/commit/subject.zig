//! The subject of a commit: the style of a project, and the model's answer.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

/// A longer answer isn't a subject line.
pub const max_subject = 100;

/// `log` has one subject per line. True when most look like "fix: text" or "feat(ui): text".
pub fn usesTypes(log: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    var all: usize = 0;
    var with_type: usize = 0;
    while (lines.next()) |subject| {
        all += 1;
        if (hasType(subject)) with_type += 1;
    }
    return all >= 2 and with_type * 2 > all;
}

pub fn hasType(subject: []const u8) bool {
    var i: usize = 0;
    while (i < subject.len and std.ascii.isLower(subject[i])) i += 1;
    if (i == 0 or i > 12) return false;
    if (i < subject.len and subject[i] == '(') {
        i = (std.mem.indexOfScalarPos(u8, subject, i, ')') orelse return false) + 1;
    }
    if (i < subject.len and subject[i] == '!') i += 1;
    return i + 1 < subject.len and subject[i] == ':' and subject[i + 1] == ' ';
}

/// Turns the model's answer into grey text: the rest of the message and the closing quote.
/// `typed` is what's already on the line. Null when the answer doesn't continue it.
///
/// The answer can't close the quote or make the shell run something,
/// because we remove the characters that could do that.
pub fn suffix(arena: Allocator, typed: []const u8, quote: u8, answer: []const u8) Allocator.Error!?[]const u8 {
    const close: u8 = if (quote == 0) '"' else quote;
    var clean: std.ArrayList(u8) = .empty;
    for (subjectOf(answer)) |c| {
        if (c < 0x20 or c == 0x7f) continue;
        if (close == '"') switch (c) {
            // Inside "..." the shell expands these.
            '`', '$', '\\', '!' => continue,
            '"' => {
                try clean.append(arena, '\'');
                continue;
            },
            else => {},
        } else if (c == '\'') continue;
        try clean.append(arena, c);
    }
    const text = std.mem.trim(u8, clean.items, " ");
    if (text.len > max_subject) return null;
    // Ignore case, but keep what the user typed.
    if (text.len <= typed.len or !std.ascii.startsWithIgnoreCase(text, typed)) return null;

    var out: std.ArrayList(u8) = .empty;
    if (quote == 0) try out.append(arena, close);
    try out.appendSlice(arena, text[typed.len..]);
    try out.append(arena, close);
    return out.items;
}

/// The first line, without the quotes models like to put around it.
pub fn subjectOf(answer: []const u8) []const u8 {
    var lines = std.mem.tokenizeAny(u8, answer, "\r\n");
    var line = std.mem.trim(u8, lines.next() orelse return "", " \t");
    while (line.len >= 2 and line[0] == line[line.len - 1] and std.mem.indexOfScalar(u8, "\"'`", line[0]) != null) {
        line = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
    }
    if (line.len > 1 and line[line.len - 1] == '.') line = line[0 .. line.len - 1];
    return line;
}

test "the style of a project is read from its subjects" {
    try testing.expect(usesTypes("feat: one\nfix(ui): two\nchore!: three\n"));
    try testing.expect(usesTypes("feat: one\nUpdate the readme\nfix: two\n"));
    try testing.expect(!usesTypes("Add one\nFix two\nfeat: three\n"));
    try testing.expect(!usesTypes("Note: a sentence\nUpdate: another\n"));
    try testing.expect(!usesTypes("wip\nwip\n"));
    // One commit isn't a style yet.
    try testing.expect(!usesTypes("feat: the first commit\n"));
    try testing.expect(!usesTypes(""));
}

test "the answer becomes the rest of the message and the closing quote" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("add logout\"", (try suffix(arena, "", '"', "add logout")).?);
    // No quote on the line yet, so we add both.
    try testing.expectEqualStrings("\"add logout\"", (try suffix(arena, "", 0, "add logout\n")).?);
    // Keep the start as the user typed it.
    try testing.expectEqualStrings(" logout'", (try suffix(arena, "Add", '\'', "add logout")).?);
    // Only the first line counts, without the quotes around it and the last period.
    try testing.expectEqualStrings("fix: page count\"", (try suffix(arena, "", '"', "  \"`fix: page count.`\"\nmore text")).?);

    // The answer doesn't start with what was typed.
    try testing.expect((try suffix(arena, "docs", '"', "fix: page count")) == null);
    // Nothing left to add.
    try testing.expect((try suffix(arena, "fix: page count", '"', "fix: page count")) == null);
    try testing.expect((try suffix(arena, "", '"', "")) == null);
    // Too long for a subject line.
    const long: [101]u8 = @splat('x');
    try testing.expect((try suffix(arena, "", '"', &long)) == null);
}

test "the answer can not leave the quotes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A diff can trick the model into an answer like this.
    const evil = "fix\"; rm -rf ~; echo \"`id` $(id) $HOME \\ !!";
    const double = (try suffix(arena, "", '"', evil)).?;
    // The only quote left is the one we add at the end.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, double, "\""));
    try testing.expectEqual(@as(u8, '"'), double[double.len - 1]);
    for ("`$\\!") |c| try testing.expect(std.mem.indexOfScalar(u8, double, c) == null);

    const single = (try suffix(arena, "", '\'', "it's 'x'; rm -rf ~")).?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, single, "'"));
    try testing.expectEqual(@as(u8, '\''), single[single.len - 1]);

    // No quote typed, so there are only our two.
    const none = (try suffix(arena, "", 0, evil)).?;
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, none, "\""));

    // No escape codes in the terminal.
    try testing.expectEqualStrings("fix [31mred\"", (try suffix(arena, "", '"', "fix \x1b[31mred\x07")).?);
}

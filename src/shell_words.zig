//! Shell words: how to read them, what we have to escape, and what is safe to insert.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const sanitize = @import("sanitize.zig");

fn needsEscape(c: u8) bool {
    if (platform.is_windows) return std.mem.indexOfScalar(u8, " \t\"#$&'()*,;<>?@`{|}", c) != null;
    return switch (c) {
        ' ', '\t', '!', '"', '#', '$', '&', '\'', '(', ')', '*', ';', '<', '>', '?', '[', '\\', ']', '^', '`', '{', '|', '}', '~' => true,
        else => false,
    };
}

pub fn escape(arena: Allocator, out: *std.ArrayList(u8), name: []const u8) Allocator.Error!void {
    for (name, 0..) |c, i| {
        // zsh turns "=ls" into "/bin/ls".
        if (needsEscape(c) or (i == 0 and c == '=')) try out.append(arena, platform.escape);
        try out.append(arena, c);
    }
}

/// Adds a file name from the current folder as one word.
/// "-rf" or "+cmd" would be an option, so it becomes "./-rf".
pub fn escapeHere(arena: Allocator, out: *std.ArrayList(u8), name: []const u8) Allocator.Error!void {
    if (looksLikeOption(name)) try out.appendSlice(arena, "./");
    try escape(arena, out, name);
}

/// True for a name that a tool would take for an option: "-rf", "--hard", "+cmd".
pub fn looksLikeOption(name: []const u8) bool {
    return name.len > 0 and (name[0] == '-' or name[0] == '+');
}

/// "my\ file" as typed => "my file" on disk.
pub fn unescape(arena: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == platform.escape and i + 1 < text.len) i += 1;
        try out.append(arena, text[i]);
    }
    return out.items;
}

/// True when the byte at `i` is escaped, like the space in "my\ file".
pub fn escaped(text: []const u8, i: usize) bool {
    var n: usize = 0;
    while (n < i and text[i - 1 - n] == platform.escape) n += 1;
    return n % 2 == 1;
}

pub const Word = struct {
    start: usize,
    end: usize,
    /// The quote that's still open at the end of the line, or 0.
    open: u8 = 0,
    open_at: usize = 0,
    /// ";", "&&", "|": a new command starts after it.
    separator: bool = false,
};

/// The words of a line, one after the other. A separator like "&&" is a word too.
pub const WordIter = struct {
    line: []const u8,
    at: usize = 0,

    pub fn next(self: *WordIter) ?Word {
        while (self.at < self.line.len and isBlank(self.line[self.at])) self.at += 1;
        if (self.at == self.line.len) return null;
        const word = nextWord(self.line, self.at);
        self.at = word.end;
        return word;
    }
};

/// True when `buffer` ends like `expanded`: with the last `typed_len` bytes and the one before them.
/// `expanded` is the line with the alias replaced, so only the ends are the same.
pub fn sameEnd(buffer: []const u8, expanded: []const u8, typed_len: usize) bool {
    return std.mem.endsWith(u8, buffer, expanded[expanded.len - typed_len - 1 ..]);
}

/// Reads the word at `start`. Quotes keep a word together, like in the shell.
fn nextWord(line: []const u8, start: usize) Word {
    var i = start;
    if (isSeparator(line[i])) {
        while (i < line.len and isSeparator(line[i])) i += 1;
        return .{ .start = start, .end = i, .separator = true };
    }
    var quote: u8 = 0;
    var quote_at: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote == 0) {
            if (isBlank(c) or isSeparator(c)) break;
            if (c == platform.escape) {
                i += 1;
            } else if (c == '"' or c == '\'') {
                quote = c;
                quote_at = i;
            }
        } else if (c == quote) {
            quote = 0;
        } else if (c == platform.escape and quote == '"') {
            i += 1;
        }
    }
    return .{ .start = start, .end = @min(i, line.len), .open = quote, .open_at = quote_at };
}

pub fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

pub fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isSeparator(c: u8) bool {
    return c == ';' or c == '|' or c == '&' or c == '\n';
}

/// True when a name has control characters, letters that nobody sees, or broken UTF-8.
/// We remove those on the way to the shell, so the name we insert would be another one.
pub fn hasControl(name: []const u8) bool {
    if (platform.is_windows and isOddForPowerShell(name)) return true;
    // A tab or a newline is fine in a text, but not in a name.
    if (std.mem.indexOfAny(u8, name, "\t\n") != null) return true;
    return !sanitize.isClean(name);
}

/// True when a name is safe on the command line without escaping.
pub fn isSafe(name: []const u8) bool {
    if (name.len == 0 or name[0] == '=') return false;
    if (platform.is_windows and isOddForPowerShell(name)) return false;
    for (name) |c| {
        if (c <= ' ' or c == 0x7f or needsEscape(c)) return false;
    }
    return sanitize.isClean(name);
}

/// PowerShell reads a long dash like "-" and a curly quote like a quote, so a file name
/// with one could become an option. And "[1]" is a pattern there: "rm a[1].txt" removes "a1.txt".
fn isOddForPowerShell(name: []const u8) bool {
    if (std.mem.indexOfAny(u8, name, "[]") != null) return true;
    var letters = (std.unicode.Utf8View.init(name) catch return true).iterator();
    while (letters.nextCodepoint()) |c| {
        switch (c) {
            // All the spaces, dashes and quotes that aren't ASCII.
            0x80...0xA0, 0x1680, 0x2000...0x206F, 0x3000, 0xFEFF => return true,
            else => {},
        }
    }
    return false;
}

test "a word ends at a space, but not inside quotes or after the escape byte" {
    const esc = [_]u8{platform.escape};
    const line = "cp my" ++ esc ++ " file \"a b\" 'c;d' x; ls";
    var words: [8][]const u8 = undefined;
    var n: usize = 0;
    var it: WordIter = .{ .line = line };
    while (it.next()) |w| : (n += 1) words[n] = line[w.start..w.end];
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "cp", "my" ++ esc ++ " file", "\"a b\"", "'c;d'", "x", ";", "ls" }), words[0..n]);
    try testing.expectEqual(@as(u8, '"'), nextWord("git commit -m \"fix", 14).open);

    try testing.expect(escaped("my" ++ esc ++ " file", 3));
    try testing.expect(!escaped("my file", 2));
    // Two escape bytes are one real one, so the space after them is a real space.
    try testing.expect(!escaped("my" ++ esc ++ esc ++ " file", 4));
}

test "a name with a hidden letter is never safe" {
    // A right-to-left override, and a byte that isn't UTF-8.
    for ([_][]const u8{ "a\xe2\x80\xaeb.txt", "caf\xe9", "a\xe2\x80\x8bb" }) |name| {
        try testing.expect(hasControl(name));
        try testing.expect(!isSafe(name));
    }
    try testing.expect(hasControl("a\tb"));
    try testing.expect(!hasControl("gr\xc3\xb6\xc3\x9fe.txt"));
    if (!platform.is_windows) try testing.expect(isSafe("gr\xc3\xb6\xc3\x9fe.txt"));
}

test "words are escaped the PowerShell way" {
    if (!platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    try escape(arena, &out, "my $(notes);.md");
    try testing.expectEqualStrings("my` `$`(notes`)`;.md", out.items);
    try testing.expectEqualStrings("my $(notes);.md", try unescape(arena, out.items));
    try testing.expectEqualStrings("src\\a b", try unescape(arena, "src\\a` b"));

    try testing.expect(isSafe("feature/login"));
    try testing.expect(isSafe("größe"));
    // PowerShell reads a long dash as "-" and a curly quote as a quote, and "[1]" is a pattern.
    for ([_][]const u8{ "–Recurse", "a”b", "a[1].txt", "a\u{a0}b", "a,b", "@x", "a;b", "*.corp" }) |name| {
        try testing.expect(!isSafe(name));
    }
    for ([_][]const u8{ "–Recurse", "a”b", "a[1].txt", "a\u{a0}b" }) |name| try testing.expect(hasControl(name));
}

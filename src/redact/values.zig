//! The value after a name like DB_PASSWORD, "Authorization" or --token.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Name = @import("names.zig").Name;
const Output = @import("output.zig").Output;
const scan = @import("scan.zig");
const inList = scan.inList;
const isQuote = scan.isQuote;
const isSpace = scan.isSpace;
const isVarRef = scan.isVarRef;
const lineEnd = scan.lineEnd;
const lineStart = scan.lineStart;
const quoteEnd = scan.quoteEnd;
const secretEnd = scan.secretEnd;

/// Values that are never the secret itself.
const plain_values = [_][]const u8{ "true", "false", "null", "none", "nil", "undefined", "required", "optional" };

/// What is between a name and its value.
const Sep = enum { equals, colon, space };

const Value = struct {
    /// Where the name starts.
    start: usize,
    /// Where the value starts.
    at: usize,
    /// The end of its line.
    limit: usize,
    /// The quote around both name and value, or 0.
    outer: u8,
    word: []const u8,
    name: Name,
    sep: Sep,
    /// There is a space before or after the "=" or ":".
    spaced: bool,
    space_before: bool,
    /// The name is in quotes: "password": "x".
    json_key: bool,
    /// PHP, Ruby and Perl write settings with "=>". Only text in quotes counts there.
    arrow: bool,
};

/// input[start..w] is a secret name, so hide the value after it.
/// Returns where to continue, or null when there's no value.
pub fn hide(out: *Output, start: usize, w: usize, name: Name) Allocator.Error!?usize {
    const input = out.input;
    if (xmlValue(input, start, w)) |from| return hideXml(out, start, from);
    const v = findValue(input, start, w, name) orelse return null;
    if (v.at + 1 < input.len and input[v.at] == '\\' and isQuote(input[v.at + 1])) return hideEscaped(out, v);
    if (name.kind == .line and v.sep != .space) return hideHeader(out, v);
    if (isQuote(input[v.at])) return hideQuoted(out, v);
    if (v.arrow) return null;
    return hideWord(out, v);
}

/// Finds where the value after the name input[start..w] starts.
fn findValue(input: []const u8, start: usize, w: usize, name: Name) ?Value {
    const word = input[start..w];
    var j = w;
    // A closing quote right after the name: "password": "x". Also as \"password\".
    if (j < input.len and isQuote(input[j])) {
        j += 1;
    } else if (j + 1 < input.len and input[j] == '\\' and isQuote(input[j + 1])) {
        j += 2;
    }
    const json_key = j > w;
    const gap_start = j;
    j = skipSpaces(input, j);
    if (j >= input.len) return null;
    const space_before = j > gap_start;

    var sep: Sep = .equals;
    var arrow = false;
    const rest = input[j..];
    if (startsWithAny(rest, &.{"=>"})) {
        arrow = true;
        j += 2;
    } else if (startsWithAny(rest, &.{ "==", "::" })) {
        // "==" is code, "::" is a namespace.
        return null;
    } else if (startsWithAny(rest, &.{"||="})) {
        j += 3;
    } else if (startsWithAny(rest, &.{ "?=", "+=", ":=" })) {
        j += 2;
    } else if (rest[0] == '=' or rest[0] == ':') {
        if (rest[0] == ':') sep = .colon;
        j += 1;
    } else if (space_before and !json_key) {
        // In "tool fix-token-refresh origin/main" the name is just a word.
        if (!name.last) return null;
        // netrc: "login bob password hunter2"
        const netrc = std.ascii.eqlIgnoreCase(word, "password") and lineHas(input, start, "login ");
        if (word[0] != '-' and !name.multi and !netrc) return null;
        sep = .space;
    } else {
        return null;
    }
    const sep_end = j;
    j = skipSpaces(input, j);
    if (j >= input.len or input[j] == '\n' or input[j] == '\r') return null;
    return .{
        .start = start,
        .at = j,
        .limit = lineEnd(input, j),
        .outer = scan.openQuote(input, j),
        .word = word,
        .name = name,
        .sep = sep,
        .spaced = space_before or j > sep_end,
        .space_before = space_before,
        .json_key = json_key,
        .arrow = arrow,
    };
}

/// For "<password>hunter2</password>": where the value starts.
fn xmlValue(input: []const u8, start: usize, w: usize) ?usize {
    const is_tag = start > 0 and input[start - 1] == '<' and w < input.len and input[w] == '>';
    return if (is_tag) w + 1 else null;
}

fn hideXml(out: *Output, start: usize, from: usize) Allocator.Error!?usize {
    const input = out.input;
    const to = std.mem.indexOfAnyPos(u8, input, from, "<\n") orelse input.len;
    const value = std.mem.trim(u8, input[from..to], " \t\r");
    if (value.len == 0 or isVarRef(value)) return null;
    try out.keepThenMask(start, from);
    return to;
}

/// A value in \"...\": JSON inside a shell string.
fn hideEscaped(out: *Output, v: Value) Allocator.Error!?usize {
    const input = out.input;
    const from = v.at + 2;
    const q = input[v.at + 1];
    var close = from;
    while (close + 1 < v.limit and !(input[close] == '\\' and input[close + 1] == q)) close += 1;
    if (close + 1 >= v.limit) close = v.limit;
    if (close == from) return null;
    try out.keepThenMask(v.start, from);
    return close;
}

/// An HTTP header, where the whole line is the secret.
fn hideHeader(out: *Output, v: Value) Allocator.Error!?usize {
    const input = out.input;
    if (isQuote(input[v.at])) {
        // "Authorization": "Bearer abc"
        const close = quoteEnd(input, v.at, v.limit) orelse v.limit;
        try out.keepThenMask(v.start, v.at + 1);
        return close;
    }
    var end = v.at;
    while (end < v.limit) : (end += 1) {
        const c = input[end];
        if (c == '\r') break;
        if (if (v.outer != 0) c == v.outer else isQuote(c)) break;
    }
    try out.keepThenMask(v.start, v.at);
    return end;
}

fn hideQuoted(out: *Output, v: Value) Allocator.Error!?usize {
    const input = out.input;
    // A quoted value can have more lines. If it never closes, stop at the end of its line.
    const close = quoteEnd(input, v.at, input.len) orelse {
        try out.keepThenMask(v.start, v.at + 1);
        return v.limit;
    };
    const value = input[v.at + 1 .. close];
    if (value.len == 0) return null;
    // The word can have more parts: 'ab'\''cd', "ab"'cd'. JSON doesn't have that.
    var end = close + 1;
    if (!v.json_key and end < input.len and (isQuote(input[end]) or input[end] == '\\' or std.ascii.isAlphanumeric(input[end]))) {
        end = secretEnd(input, end, v.outer, "");
    }
    if (end > close + 1) {
        try out.keepThenMask(v.start, v.at);
        return end;
    }
    // The shell expands "$NAME" in double quotes: PASSWORD="$DB_PASS".
    // In '...', in JSON and in a config line the text is the secret itself.
    const braces = value.len > 1 and (value[1] == '{' or value[1] == '(');
    const shell = v.sep != .colon and !v.spaced;
    if (input[v.at] == '"' and isVarRef(value) and !v.json_key and (shell or braces or v.sep == .space)) {
        try out.keep(v.start, close);
        return close;
    }
    try out.keepThenMask(v.start, v.at + 1);
    return close;
}

/// A value without quotes.
fn hideWord(out: *Output, v: Value) Allocator.Error!?usize {
    const input = out.input;
    // In a URL the next "&" ends the value: "?token=abc&page=2".
    const in_query = v.start > 0 and (input[v.start - 1] == '?' or input[v.start - 1] == '&');
    const end = secretEnd(input, v.at, v.outer, if (in_query) "&#" else "");
    if (!isSecret(input, v, end)) return null;
    try out.keepThenMask(v.start, v.at);
    return end;
}

/// False when the value input[v.at..end] is code, normal text or only points to a secret.
fn isSecret(input: []const u8, v: Value, end: usize) bool {
    const value = input[v.at..end];
    if (value.len == 0) return false;
    switch (value[0]) {
        // "--with-token < file": no value here.
        ';', '&', '|', '<', '>', ')' => return false,
        else => {},
    }
    // After a colon only "${NAME}" is a reference. YAML doesn't expand "$name".
    if (isVarRef(value) and !(v.sep == .colon and value[1] != '{' and value[1] != '(')) return false;
    // The next flag isn't a value.
    if (v.sep == .space and value[0] == '-') return false;
    var lower_buf: [16]u8 = undefined;
    const bare = std.mem.trimEnd(u8, value, ",");
    if (bare.len <= lower_buf.len and inList(&plain_values, std.ascii.lowerString(&lower_buf, bare))) return false;
    // Skip code and lists: getToken(), os.environ[...], "tokens: [".
    // "NAME=value" without spaces and flag values are always text.
    if (v.sep == .colon or (v.sep == .equals and v.spaced)) {
        if (value[0] == '[' or value[0] == '{' or value[0] == '(') return false;
        if (looksLikeCode(input, v.at, end)) return false;
    }
    switch (v.sep) {
        .colon => {
            // Skip normal text like "Unexpected token: punc (})". A real value ends the line, or the
            // quotes around it: -H "X-Token: abc". Normal text never has a name with more parts.
            const whole = lastOnLine(input, end) or (v.outer != 0 and end < input.len and input[end] == v.outer);
            return whole or (v.name.multi and v.name.last);
        },
        // "token = await getToken();" is code. "password = hunter2" is a config line.
        .equals => return !v.space_before or lastOnLine(input, end),
        // "api_key is missing" is prose. A pasted key is long.
        .space => return v.word[0] == '-' or std.ascii.eqlIgnoreCase(v.word, "password") or value.len >= 8,
    }
}

fn lineHas(s: []const u8, pos: usize, needle: []const u8) bool {
    return std.mem.indexOf(u8, s[lineStart(s, pos)..lineEnd(s, pos)], needle) != null;
}

/// True when only punctuation is left on this line after `pos`.
fn lastOnLine(s: []const u8, pos: usize) bool {
    const rest = std.mem.trim(u8, s[pos..lineEnd(s, pos)], " \t\r,;\"')}]");
    return rest.len == 0;
}

/// "getToken()" and "os.environ[...]" are code, a call or a lookup.
fn looksLikeCode(s: []const u8, start: usize, end: usize) bool {
    const value = s[start..end];
    const open = std.mem.indexOfAny(u8, value, "([") orelse return false;
    if (open == 0 or std.ascii.isDigit(value[0])) return false;
    for (value[0..open]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.')) return false;
    }
    const closer: u8 = if (value[open] == '(') ')' else ']';
    return std.mem.indexOfScalarPos(u8, s[0..lineEnd(s, start)], start + open, closer) != null;
}

fn skipSpaces(input: []const u8, from: usize) usize {
    var i = from;
    while (i < input.len and isSpace(input[i])) i += 1;
    return i;
}

fn startsWithAny(text: []const u8, list: []const []const u8) bool {
    for (list) |start| {
        if (std.mem.startsWith(u8, text, start)) return true;
    }
    return false;
}

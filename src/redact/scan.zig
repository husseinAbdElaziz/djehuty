//! Small helpers to read a command line: quotes, brackets, words and lines.

const std = @import("std");

pub fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

pub fn isQuote(c: u8) bool {
    return c == '"' or c == '\'';
}

pub const inList = @import("../shell_words.zig").inList;

pub fn lineStart(s: []const u8, pos: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, s[0..pos], '\n')) |nl| nl + 1 else 0;
}

pub fn lineEnd(s: []const u8, start: usize) usize {
    return std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len;
}

pub const key_start = "-----BEGIN ";

/// True when a private key starts at `i`.
pub fn isKeyStart(s: []const u8, i: usize) bool {
    if (!std.mem.startsWith(u8, s[i..], key_start)) return false;
    return std.mem.indexOf(u8, s[i..lineEnd(s, i)], "PRIVATE KEY") != null;
}

/// "$NAME", "${NAME}" and "$(command)" only point to a secret.
pub fn isVarRef(v: []const u8) bool {
    if (v.len < 2 or v[0] != '$') return false;
    if (v[1] == '(') return v[v.len - 1] == ')';
    var name = v[1..];
    if (name[0] == '{') {
        if (name[name.len - 1] != '}') return false;
        name = name[1 .. name.len - 1];
    }
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

/// True when a backslash at `i` escapes the next byte inside a quote `q`.
/// In the shell '...' has no escapes, but Python and JavaScript use "\'" there.
/// So "\'" counts when there's one more quote later on the line.
fn hides(s: []const u8, i: usize, q: u8, line_end: usize) bool {
    if (q != '\'') return true;
    if (i + 1 >= line_end or s[i + 1] != '\'') return false;
    return std.mem.indexOfScalarPos(u8, s[0..line_end], i + 2, '\'') != null;
}

/// The closing quote for the one at `open`, before `limit`. Null when it never closes.
pub fn quoteEnd(s: []const u8, open: usize, limit: usize) ?usize {
    const q = s[open];
    var i = open + 1;
    while (i < limit) : (i += 1) {
        if (s[i] == '\\' and hides(s, i, q, lineEnd(s, i))) {
            i += 1;
        } else if (s[i] == q) {
            return i;
        }
    }
    return null;
}

/// The closing bracket for "$(" or "${". `open` is at the bracket.
fn groupEnd(s: []const u8, open: usize, limit: usize) ?usize {
    const a = s[open];
    const b: u8 = if (a == '(') ')' else '}';
    var depth: usize = 0;
    var i = open;
    while (i < limit) : (i += 1) {
        if (s[i] == a) depth += 1;
        if (s[i] == b) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// The quote that's open at `pos`, counting from the start of the line, or 0.
pub fn openQuote(s: []const u8, pos: usize) u8 {
    var q: u8 = 0;
    var i = lineStart(s, pos);
    while (i < pos) : (i += 1) {
        const c = s[i];
        if (c == '\\' and q != '\'') {
            i += 1;
        } else if (q == 0) {
            if (isQuote(c) or c == '`') q = c;
        } else if (c == q) {
            q = 0;
        }
    }
    return q;
}

/// The end of the secret that starts at `start`. It's one word, like the shell reads it,
/// so quoted and escaped parts belong to it: abc"d e"'f', ab\ cd, $'x', $(cmd).
/// The secret can have ";" or "&" in it. It ends at a space, at the end of the line,
/// at the quote around it (`outer`), or at a byte of `stop`.
pub fn secretEnd(s: []const u8, start: usize, outer: u8, stop: []const u8) usize {
    const limit = lineEnd(s, start);
    var i = start;
    while (i < limit) {
        const c = s[i];
        if (isSpace(c) or c == '\r') break;
        if (outer != 0 and c == outer) break;
        if (std.mem.indexOfScalar(u8, stop, c) != null) break;
        if (c == '\\') {
            i = if (outer == 0 or hides(s, i, outer, limit)) @min(i + 2, limit) else i + 1;
            continue;
        }
        if (isQuote(c) or c == '`') {
            if (quoteEnd(s, i, limit)) |close| {
                i = close + 1;
                continue;
            }
        }
        if (c == '$' and i + 1 < limit and (s[i + 1] == '(' or s[i + 1] == '{')) {
            if (groupEnd(s, i + 1, limit)) |close| {
                i = close + 1;
                continue;
            }
        }
        i += 1;
    }
    return i;
}

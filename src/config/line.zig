//! One line of the config file: "key: value".

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Line = struct {
    indent: usize,
    key: []const u8,
    /// As written, without the comment. Empty when the line opens a section.
    value: []const u8,
};

pub const LineError = error{ BadIndent, BadLine };

/// Null for empty lines and comments.
pub fn splitLine(raw: []const u8) LineError!?Line {
    const line = std.mem.trimEnd(u8, raw, " \t\r");
    var indent: usize = 0;
    while (indent < line.len and line[indent] == ' ') indent += 1;
    const body = line[indent..];
    if (body.len == 0 or body[0] == '#') return null;
    if (body[0] == '\t') return error.BadIndent;
    // YAML's "start of document" line.
    if (indent == 0 and std.mem.eql(u8, body, "---")) return null;

    const colon = std.mem.indexOfScalar(u8, body, ':') orelse return error.BadLine;
    const key = body[0..colon];
    if (!validName(key)) return error.BadLine;
    const rest = body[colon + 1 ..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t') return error.BadLine;
    const value = cutComment(std.mem.trimStart(u8, rest, " \t")) orelse return error.BadLine;
    return .{ .indent = indent, .key = key, .value = value };
}

/// Cut the comment after a value. Null when a quote isn't closed.
fn cutComment(v: []const u8) ?[]const u8 {
    if (v.len == 0) return v;
    if (v[0] == '#') return v[0..0];
    if (v[0] == '"' or v[0] == '\'') {
        const quote = v[0];
        var i: usize = 1;
        while (i < v.len) : (i += 1) {
            if (quote == '"' and v[i] == '\\') {
                i += 1;
            } else if (v[i] == quote) {
                // '' inside single quotes means one quote.
                if (quote == '\'' and i + 1 < v.len and v[i + 1] == '\'') {
                    i += 1;
                    continue;
                }
                const tail = std.mem.trimStart(u8, v[i + 1 ..], " \t");
                if (tail.len > 0 and tail[0] != '#') return null;
                return v[0 .. i + 1];
            }
        }
        return null;
    }
    // Without quotes, a '#' starts a comment only after a space.
    var i: usize = 1;
    while (i < v.len) : (i += 1) {
        if (v[i] == '#' and (v[i - 1] == ' ' or v[i - 1] == '\t')) {
            return std.mem.trimEnd(u8, v[0..i], " \t");
        }
    }
    return v;
}

pub const Scalar = struct {
    text: []const u8,
    /// Quoted text is never a number or true/false.
    quoted: bool = false,
};

/// Read a value from `splitLine`: "text", 'text' or plain text.
pub fn parseScalar(arena: Allocator, raw: []const u8) error{ BadValue, OutOfMemory }!Scalar {
    if (raw.len == 0) return error.BadValue;
    if (raw[0] == '"' or raw[0] == '\'') {
        const quote = raw[0];
        if (raw.len < 2 or raw[raw.len - 1] != quote) return error.BadValue;
        const inner = raw[1 .. raw.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            const c = inner[i];
            if (c == quote) {
                // Only '' is allowed, and only inside single quotes.
                i += 1;
                if (quote == '"' or i >= inner.len or inner[i] != quote) return error.BadValue;
                try out.append(arena, quote);
            } else if (c == '\\' and quote == '"') {
                i += 1;
                if (i >= inner.len) return error.BadValue;
                switch (inner[i]) {
                    'n' => try out.append(arena, '\n'),
                    't' => try out.append(arena, '\t'),
                    '"' => try out.append(arena, '"'),
                    '\\' => try out.append(arena, '\\'),
                    else => return error.BadValue,
                }
            } else {
                try out.append(arena, c);
            }
        }
        return .{ .text = out.items, .quoted = true };
    }
    // No lists, inline maps or other YAML features.
    if (std.mem.indexOfScalar(u8, "[]{}&*!|>%@`", raw[0]) != null) return error.BadValue;
    // "a: b" inside a plain value isn't valid YAML.
    if (std.mem.indexOf(u8, raw, ": ") != null or raw[raw.len - 1] == ':') return error.BadValue;
    return .{ .text = try arena.dupe(u8, raw) };
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or s.len > 48) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

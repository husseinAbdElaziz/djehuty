//! Shell words: what we have to escape, and what is safe to insert.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn needsEscape(c: u8) bool {
    return switch (c) {
        ' ', '\t', '!', '"', '#', '$', '&', '\'', '(', ')', '*', ';', '<', '>', '?', '[', '\\', ']', '^', '`', '{', '|', '}', '~' => true,
        else => false,
    };
}

pub fn escape(arena: Allocator, out: *std.ArrayList(u8), name: []const u8) Allocator.Error!void {
    for (name, 0..) |c, i| {
        // zsh turns "=ls" into "/bin/ls".
        if (needsEscape(c) or (i == 0 and c == '=')) try out.append(arena, '\\');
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

/// "my\ file" as typed -> "my file" on disk.
pub fn unescape(arena: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) i += 1;
        try out.append(arena, text[i]);
    }
    return out.items;
}

/// True when a name has control characters or broken UTF-8.
/// The shell wouldn't read it back as one word, so we never suggest it.
pub fn hasControl(name: []const u8) bool {
    for (name) |c| {
        if (c < ' ' or c == 0x7f) return true;
    }
    return !std.unicode.utf8ValidateSlice(name);
}

/// True when a name is safe on the command line without escaping.
pub fn isSafe(name: []const u8) bool {
    if (name.len == 0 or name[0] == '=') return false;
    for (name) |c| {
        if (c <= ' ' or c == 0x7f or needsEscape(c)) return false;
    }
    return true;
}

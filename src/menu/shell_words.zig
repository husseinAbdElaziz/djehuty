//! Words as the shell reads them: what must be escaped and what is safe to insert.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Characters the shell would read as something else.
pub fn needsEscape(c: u8) bool {
    return switch (c) {
        ' ', '\t', '!', '"', '#', '$', '&', '\'', '(', ')', '*', ';', '<', '>', '?', '[', '\\', ']', '^', '`', '{', '|', '}', '~' => true,
        else => false,
    };
}

pub fn escape(arena: Allocator, out: *std.ArrayList(u8), name: []const u8) Allocator.Error!void {
    for (name, 0..) |c, i| {
        // zsh turns a word that starts with "=" into the path of a program: "=ls" is "/bin/ls".
        if (needsEscape(c) or (i == 0 and c == '=')) try out.append(arena, '\\');
        try out.append(arena, c);
    }
}

/// Add a file name that is in the folder of the shell, as a whole word.
/// A name like "-rf" or "+cmd" would be read as an option. "./-rf" is a file again.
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

/// True when a name has a control character, like a newline, or bytes that are no text.
/// The shell would not read such a name back as one word, so we never offer it.
pub fn hasControl(name: []const u8) bool {
    for (name) |c| {
        if (c < ' ' or c == 0x7f) return true;
    }
    return !std.unicode.utf8ValidateSlice(name);
}

/// True for a name that can go on the command line as it is.
/// A name with odd characters could change the command.
pub fn isSafe(name: []const u8) bool {
    if (name.len == 0 or name[0] == '=') return false;
    for (name) |c| {
        if (c <= ' ' or c == 0x7f or needsEscape(c)) return false;
    }
    return true;
}

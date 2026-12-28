//! What Tab adds to the line with "suggest.tab: word": the rest of the current word.

const std = @import("std");
const menu = @import("../menu.zig");
const platform = @import("../platform.zig");

const spaces = " \t\n";

/// Empty when we can't tell. Then the plugin picks the first row, or asks the shell.
/// `from_rows`: the grey text is what all the rows have in common.
pub fn text(arena: std.mem.Allocator, buffer: []const u8, ghost: []const u8, from_rows: bool, list: menu.Menu) error{OutOfMemory}![]const u8 {
    // "git" is a command, so don't turn it into "git-shell".
    if (list.whole and (ghost.len == 0 or from_rows)) return " ";
    const typed = buffer[buffer.len - @min(list.token_len, buffer.len) ..];
    if (ghost.len > 0) {
        if (from_rows) for (list.items) |item| {
            // More than one row fits, so the word isn't done yet.
            if (item.text.len > typed.len + ghost.len and std.mem.startsWith(u8, item.text, typed)) return ghost;
        };
        return word(arena, ghost);
    }
    if (typed.len == 0) return "";
    for (list.items) |item| {
        if (item.text.len > typed.len and std.mem.startsWith(u8, item.text, typed)) return word(arena, item.text[typed.len..]);
    }
    return "";
}

/// The first word, with the space after it.
fn word(arena: std.mem.Allocator, all: []const u8) error{OutOfMemory}![]const u8 {
    var i: usize = 0;
    while (i < all.len) : (i += 1) {
        // "my\ file" is one word. PowerShell writes it with a backtick.
        if (all[i] == platform.escape) {
            i += 1;
        } else if (std.mem.indexOfScalar(u8, spaces, all[i]) != null) return all[0 .. i + 1];
    }
    // No space after a folder or "--flag=", because more text comes right after it.
    const last = all[all.len - 1];
    if (last == '/' or last == '=' or (platform.is_windows and last == '\\')) return all;
    return std.mem.concat(arena, u8, &.{ all, " " });
}

//! What Tab adds to the line with "suggest.tab: word": the rest of the current word.

const std = @import("std");
const testing = std.testing;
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

fn expect(want: []const u8, buffer: []const u8, ghost: []const u8, from_rows: bool, list: menu.Menu) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(want, try text(arena_state.allocator(), buffer, ghost, from_rows, list));
}

test "Tab takes one word of the grey text" {
    try expect("ude ", "cla", "ude --resume", false, .{});
    try expect("ude ", "cla", "ude", false, .{});
    // The word is done, so only the space.
    try expect(" ", "git", " status", false, .{});
    try expect("status ", "git ", "status", false, .{});
    try expect("c/", "cd sr", "c/", false, .{});
    const name = "y" ++ [_]u8{platform.escape} ++ " file ";
    try expect(name, "cat m", name ++ "x", false, .{});
}

test "Tab finishes the word with the first row that fits" {
    var items = [_]menu.Item{
        .{ .kind = .jump, .text = "~/work/claw/" },
        .{ .kind = .history, .text = "claude init" },
        .{ .kind = .command, .text = "clang" },
    };
    try expect("ude ", "cla", "", false, .{ .items = &items, .token_len = 3 });
    // No word yet, so the plugin picks a row.
    try expect("", "x ", "", false, .{ .items = &items });
    // Only a folder in another place.
    try expect("", "cd law", "", false, .{ .items = items[0..1], .token_len = 3 });
    try expect("", "zzz", "", false, .{ .token_len = 3 });
}

test "a word that is already whole only gets a space" {
    var items = [_]menu.Item{ .{ .kind = .command, .text = "git-shell" }, .{ .kind = .command, .text = "git-receive-pack" } };
    const list: menu.Menu = .{ .items = &items, .token_len = 3, .whole = true };
    try expect(" ", "git", "", false, list);
    try expect(" ", "git", "-", true, list);
    // This grey text comes from the history, so it's what the user wants.
    try expect("-shell ", "git", "-shell", false, list);
}

test "no space while more than one row fits" {
    var items = [_]menu.Item{ .{ .kind = .folder, .text = "src/menu/" }, .{ .kind = .file, .text = "src/menu.zig" } };
    try expect("nu", "cat src/me", "nu", true, .{ .items = &items, .token_len = 6 });
    try expect("nu.zig ", "cat src/me", "nu.zig", true, .{ .items = items[1..], .token_len = 6 });
}

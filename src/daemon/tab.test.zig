const std = @import("std");
const testing = std.testing;
const menu = @import("../menu.zig");
const tab = @import("tab.zig");
const platform = @import("../platform.zig");

fn expect(want: []const u8, buffer: []const u8, ghost: []const u8, from_rows: bool, list: menu.Menu) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(want, try tab.text(arena_state.allocator(), buffer, ghost, from_rows, list));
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

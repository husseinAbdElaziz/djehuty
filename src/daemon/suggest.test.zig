const std = @import("std");
const testing = std.testing;
const menu = @import("../menu.zig");
const suggest = @import("suggest.zig");

test "the answer line, for a plugin of today and one from before" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var items = [_]menu.Item{
        .{ .kind = .file, .text = "my\\ file", .display = "my file" },
        // A control character in a name must not split the row.
        .{ .kind = .folder, .text = "src/", .desc = "fol\x02der" },
    };
    const list: menu.Menu = .{ .items = &items, .token_len = 2 };
    const ghost: suggest.Ghost = .{ .text = " file", .source = "menu" };

    // The old format: four fields per row.
    try testing.expectEqualStrings(
        "s\t7\t file\tmenu\t\t2\tF\tmy\\\\ file\tmy file\t\td\tsrc/\t\tfolder",
        try suggest.reply(arena, 7, ghost, list, .old),
    );
    // The new format: one field per row.
    try testing.expectEqualStrings(
        "s\t7\t file\tmenu\tp\t2\tF\x02my\\\\ file\x02my file\x02\td\x02src/\x02\x02folder",
        try suggest.reply(arena, 7, ghost, list, .rows),
    );
    // Tab takes a suggestion. An answer without rows says it too.
    try testing.expectEqualStrings("s\t7\t file\tmenu\tpt", try suggest.reply(arena, 7, ghost, .{}, .rows_tab));
    // What Tab adds comes right after the letters.
    try testing.expectEqualStrings("s\t7\t file\tmenu\tpw ", try suggest.reply(arena, 7, ghost, .{}, .{ .rows_word = " " }));
    // No rows: the line ends after the format.
    try testing.expectEqualStrings("s\t7\t file\tmenu\tp", try suggest.reply(arena, 7, ghost, .{}, .rows));
    try testing.expectEqualStrings("s\t7\t\t\t", try suggest.reply(arena, 7, .{}, .{}, .old));
}

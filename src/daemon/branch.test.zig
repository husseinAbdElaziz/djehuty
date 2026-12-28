const std = @import("std");
const testing = std.testing;
const branch = @import("branch.zig");
const config = @import("../config.zig");

const apple: config.Provider = .{ .name = "apple", .kind = .apple };
const cloud: config.Provider = .{ .name = "anthropic", .kind = .anthropic, .base_url = config.anthropic_url };

test "the name of a new branch is found" {
    const lines = [_]struct { []const u8, []const u8 }{
        .{ "git checkout -b ", "" },
        .{ "git checkout -b fix/lo", "fix/lo" },
        .{ "git checkout --track -B x", "x" },
        .{ "git switch -c ", "" },
        .{ "git switch --create feat/", "feat/" },
        .{ "git stash && git checkout -b a", "a" },
    };
    for (lines) |line| {
        const spot = branch.find(line[0]) orelse return error.NoSpot;
        try testing.expectEqualStrings(line[1], line[0][line[0].len - spot.typed_len ..]);
    }
    for ([_][]const u8{
        "",
        "git checkout ",
        // No space after "-b" yet.
        "git checkout -b",
        "git checkout main",
        // The name is done.
        "git checkout -b new ",
        "git checkout -b new origin/main",
        // "-c" and "-b" mean something else here.
        "git checkout -c ",
        "git switch -b ",
        "git commit -b ",
        "git -C other checkout -b ",
        "echo git checkout -b ",
        "git checkout -b $(date",
        "git checkout -b \"a",
        "git checkout -b x; ls ",
    }) |line| {
        testing.expect(branch.find(line) == null) catch |err| {
            std.debug.print("found a name in: {s}\n", .{line});
            return err;
        };
    }
}

test "only a model on this machine gets the changes for a name" {
    const line = "git checkout -b ";
    try testing.expect(branch.spotFor(&apple, line, line) != null);
    try testing.expect(branch.spotFor(&apple, "gcb fix", "git checkout -b fix") != null);
    try testing.expect(branch.spotFor(&cloud, line, line) == null);
}

test "an old branch name is cut off the grey text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("eckout -b ", try branch.cutOldName(&apple, arena, "git ch", "eckout -b feat/old"));
    try testing.expectEqualStrings("eckout main", try branch.cutOldName(&apple, arena, "git ch", "eckout main"));
    // Nobody writes a new name here, so the old one is better than nothing.
    try testing.expectEqualStrings("eckout -b feat/old", try branch.cutOldName(&cloud, arena, "git ch", "eckout -b feat/old"));
}

fn expectSuffix(want: ?[]const u8, typed: []const u8, answer: []const u8, taken: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const got = try branch.suffix(arena_state.allocator(), typed, answer, taken);
    if (want) |w| try testing.expectEqualStrings(w, got orelse return error.NoName) else try testing.expect(got == null);
}

test "a commit subject becomes a branch name" {
    const folders = &.{ "main", "feat/old" };
    try expectSuffix("fix/check-powershell-version", "", "fix: check PowerShell version before installing", folders);
    try expectSuffix("feat/add-logout-menu", "", "\"feat(ui): Add a logout to the menu.\"", folders);
    // The first branch of a project.
    try expectSuffix("fix/check-version", "", "fix: check version", &.{"main"});
    // This project has no "/" in its names.
    try expectSuffix("check-version", "", "fix: check version", &.{ "main", "login" });
    try expectSuffix("add-logout", "", "Add logout", folders);
    // Goes on from what is typed.
    try expectSuffix("eck-version", "fix/ch", "fix: check version", folders);
    try expectSuffix("eck-version", "ch", "fix: check version", folders);
    try expectSuffix("check-version", "feature/", "fix: check version", folders);
    try expectSuffix(null, "fix/other", "fix: check version", folders);
    // It exists already.
    try expectSuffix(null, "", "feat: old", folders);
    // Only five words, and nothing that means something to the shell.
    try expectSuffix("one-two-three-four-five", "", "one two three four five six", folders);
    try expectSuffix("rm-rf-home", "", "$(rm -rf ~/home); `", folders);
    try expectSuffix(null, "", "", folders);
    try expectSuffix(null, "", "!!!", folders);
}

test "the typed name becomes the start of a subject" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("fix: tab ui", try branch.subjectStart(arena, "fix/tab-ui"));
    try testing.expectEqualStrings("fix: ", try branch.subjectStart(arena, "fix/"));
    try testing.expectEqualStrings("", try branch.subjectStart(arena, "feature/"));
    try testing.expectEqualStrings("tab", try branch.subjectStart(arena, "tab-"));
}

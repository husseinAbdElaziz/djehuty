const std = @import("std");
const platform = @import("platform.zig");
const testing = std.testing;
const specs = @import("specs.zig");
const Where = specs.Where;
const contextIn = specs.contextIn;
const completeIn = specs.completeIn;
const commands = specs.commands;
const Cmd = specs.Cmd;

const test_cmds = [_]Cmd{
    .{
        .name = "git",
        .subs = &.{
            .{ .name = "status", .desc = "Show the working tree status" },
            .{ .name = "stash", .desc = "Stash changes", .subs = &.{
                .{ .name = "pop", .desc = "Apply and drop the top stash" },
                .{ .name = "push", .desc = "Save changes to a new stash" },
            } },
            .{
                .name = "commit",
                .desc = "Record changes",
                .opts = &.{
                    .{ .names = &.{ "-m", "--message" }, .desc = "Commit message", .takes_arg = true },
                    .{ .names = &.{"--amend"}, .desc = "Change the last commit" },
                    .{ .names = &.{ "-a", "--all" }, .desc = "Stage all changed files" },
                },
            },
            .{ .name = "checkout", .desc = "Switch branches" },
        },
    },
};

test "sub-command ghost and hints" {
    const r = completeIn(&test_cmds, "git st");
    try std.testing.expectEqualStrings("atus", r.ghost);
    try std.testing.expectEqual(@as(usize, 2), r.hint_count);
    try std.testing.expectEqualStrings("status", r.hints[0].name);
    try std.testing.expectEqualStrings("stash", r.hints[1].name);
}

test "space after the command lists sub-commands without a ghost" {
    const r = completeIn(&test_cmds, "git ");
    try std.testing.expectEqualStrings("", r.ghost);
    try std.testing.expectEqual(@as(usize, 4), r.hint_count);
}

test "nested sub-command" {
    const r = completeIn(&test_cmds, "git stash p");
    try std.testing.expectEqualStrings("op", r.ghost);
    try std.testing.expectEqual(@as(usize, 2), r.hint_count);
}

test "flags" {
    var r = completeIn(&test_cmds, "git commit --a");
    try std.testing.expectEqualStrings("mend", r.ghost);
    try std.testing.expectEqual(@as(usize, 2), r.hint_count);
    // One dash isn't enough for grey text, but the menu shows up.
    r = completeIn(&test_cmds, "git commit -");
    try std.testing.expectEqualStrings("", r.ghost);
    try std.testing.expectEqual(@as(usize, 3), r.hint_count);
}

test "nothing while typing a flag value" {
    var r = completeIn(&test_cmds, "git commit -m ");
    try std.testing.expectEqual(@as(usize, 0), r.hint_count);
    r = completeIn(&test_cmds, "git commit -m fi");
    try std.testing.expectEqualStrings("", r.ghost);
}

test "works after a pipe, sudo and env vars" {
    var r = completeIn(&test_cmds, "ls | git che");
    try std.testing.expectEqualStrings("ckout", r.ghost);
    r = completeIn(&test_cmds, "sudo FOO=1 git che");
    try std.testing.expectEqualStrings("ckout", r.ghost);
    r = completeIn(&test_cmds, "echo 'git st");
    try std.testing.expectEqualStrings("", r.ghost);
}

test "a redirect is not an argument and does not split the command" {
    // The "&" in "2>&1" doesn't start a new command.
    var c = contextIn(&test_cmds, "git checkout 2>&1 ");
    try testing.expectEqualStrings("git", c.root);
    try testing.expectEqualStrings("checkout", c.cmd.?.name);
    try testing.expectEqual(@as(usize, 0), c.args);
    try testing.expectEqual(@as(usize, 1), contextIn(&test_cmds, "git checkout >/dev/null main ").args);
    try testing.expectEqual(@as(usize, 1), contextIn(&test_cmds, "git checkout 2> err.log main ").args);

    // The file after a lone ">" is a value, not a sub-command.
    c = contextIn(&test_cmds, "git > st");
    try testing.expectEqual(Where.flag_value, c.where);
    try testing.expectEqualStrings("st", c.partial);
    try testing.expectEqualStrings("", completeIn(&test_cmds, "git > st").ghost);

    // "&&" and a lone "&" still start a new command.
    try testing.expectEqualStrings("atus", completeIn(&test_cmds, "make &>log && git st").ghost);
    try testing.expectEqualStrings("ckout", completeIn(&test_cmds, "sleep 5 & git che").ghost);
}

test "words in front of the command are skipped" {
    for ([_][]const u8{ "time git che", "command git che", "env FOO=1 git che", "nohup git che", "doas git che" }) |line| {
        try testing.expectEqualStrings("ckout", completeIn(&test_cmds, line).ghost);
    }
    // While you type it, it's a command name like any other.
    const c = contextIn(&test_cmds, "time");
    try testing.expectEqual(Where.command, c.where);
    try testing.expectEqualStrings("time", c.partial);
    try testing.expectEqual(Where.nothing, contextIn(&test_cmds, "time ").where);
}

test "unknown command and complete words give nothing" {
    var r = completeIn(&test_cmds, "foo ba");
    try std.testing.expectEqual(@as(usize, 0), r.hint_count);
    r = completeIn(&test_cmds, "git status");
    try std.testing.expectEqualStrings("", r.ghost);
    try std.testing.expectEqual(@as(usize, 0), r.hint_count);
    r = completeIn(&test_cmds, "gi");
    try std.testing.expectEqual(@as(usize, 0), r.hint_count);
}

test "context" {
    // The paths in this test are Unix ones. See windows.test.zig.
    if (platform.is_windows) return error.SkipZigTest;
    var c = contextIn(&test_cmds, "gi");
    try std.testing.expectEqual(Where.command, c.where);
    try std.testing.expectEqualStrings("gi", c.partial);

    // A word with an escaped space is one word, even as the command.
    c = contextIn(&test_cmds, "./My\\ ");
    try std.testing.expectEqual(Where.command, c.where);
    try std.testing.expectEqualStrings("./My\\ ", c.partial);

    c = contextIn(&test_cmds, "unknown-tool src/ma");
    try std.testing.expectEqual(Where.argument, c.where);
    try std.testing.expect(c.cmd == null);
    try std.testing.expectEqualStrings("unknown-tool", c.root);
    try std.testing.expectEqualStrings("src/ma", c.partial);

    c = contextIn(&test_cmds, "echo hi | sudo git ");
    try std.testing.expectEqual(Where.argument, c.where);
    try std.testing.expectEqualStrings("git", c.cmd.?.name);

    try std.testing.expectEqual(@as(usize, 0), contextIn(&test_cmds, "git checkout ").args);
    try std.testing.expectEqual(@as(usize, 1), contextIn(&test_cmds, "git checkout -q origin ma").args);
    try std.testing.expectEqual(@as(usize, 2), contextIn(&test_cmds, "git checkout a b ").args);

    try std.testing.expectEqual(Where.nothing, contextIn(&test_cmds, "").where);
    try std.testing.expectEqual(Where.nothing, contextIn(&test_cmds, "echo 'open").where);
}

test "shipped data is well formed" {
    try checkList(commands);
}

fn checkList(list: []const Cmd) !void {
    for (list, 0..) |c, i| {
        try std.testing.expect(c.name.len > 0);
        try std.testing.expect(std.mem.indexOfAny(u8, c.name, " \t\n") == null);
        try std.testing.expect(std.mem.indexOfAny(u8, c.desc, "\t\n") == null);
        for (list[0..i]) |other| {
            try std.testing.expect(!std.mem.eql(u8, other.name, c.name));
        }
        for (c.opts) |o| {
            try std.testing.expect(o.names.len > 0);
            for (o.names) |n| try std.testing.expect(n.len >= 2 and n[0] == '-');
            try std.testing.expect(std.mem.indexOfAny(u8, o.desc, "\t\n") == null);
        }
        try checkList(c.subs);
    }
}

test "fuzz complete" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    var buf: [200]u8 = undefined;
    const n = smith.valueRangeAtMost(u8, 0, buf.len);
    smith.bytes(buf[0..n]);
    _ = completeIn(&test_cmds, buf[0..n]);
    _ = contextIn(&test_cmds, buf[0..n]);
}

test "a sub-command only comes first" {
    // After another word it's free text, like "claude fix the lo".
    const r = completeIn(&test_cmds, "git notaword st");
    try testing.expectEqualStrings("", r.ghost);
    try testing.expectEqual(@as(usize, 0), r.hint_count);
}

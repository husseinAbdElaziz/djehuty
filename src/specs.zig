//! Completion specs: the sub-commands and flags of each tool.
//! The data is in src/specs/, and this file does the lookup.
//! It runs on every key press, so no allocation and no I/O.

const std = @import("std");
const testing = std.testing;
const platform = @import("platform.zig");
const inList = @import("shell_words.zig").inList;

pub const Opt = struct {
    /// All spellings, for example "-m" and "--message".
    names: []const []const u8,
    desc: []const u8 = "",
    /// True when the next word belongs to this flag.
    takes_arg: bool = false,
};

pub const Cmd = struct {
    name: []const u8,
    desc: []const u8 = "",
    /// Most used first. The first match becomes the grey text.
    subs: []const Cmd = &.{},
    opts: []const Opt = &.{},
};

pub const commands: []const Cmd = @import("specs/all.zig").commands;

pub const Result = struct {
    /// Text to add after the cursor, or empty.
    ghost: []const u8 = "",
    /// How many names of the spec start with the typed word.
    matches: usize = 0,
};

fn findCmd(list: []const Cmd, name: []const u8) ?*const Cmd {
    for (list) |*c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
}

fn findOpt(list: []const Opt, name: []const u8) ?*const Opt {
    for (list) |*o| {
        for (o.names) |n| {
            if (std.mem.eql(u8, n, name)) return o;
        }
    }
    return null;
}

/// Start of the command the cursor is in: after the last | ; & or newline.
fn lastSegment(buffer: []const u8) ?[]const u8 {
    var start: usize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < buffer.len) : (i += 1) {
        const c = buffer[i];
        if (quote != 0) {
            if (c == platform.escape and quote == '"') {
                i += 1;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        switch (c) {
            '\'', '"' => quote = c,
            platform.escape => i += 1,
            '|', ';', '\n', '(' => start = i + 1,
            // "foreach { git st" in PowerShell.
            '{' => if (platform.is_windows) {
                start = i + 1;
            },
            // The "&" in "2>&1" and "&>file" is a redirect, so the command goes on.
            '&' => {
                const after_arrow = i > 0 and (buffer[i - 1] == '>' or buffer[i - 1] == '<');
                const before_arrow = i + 1 < buffer.len and buffer[i + 1] == '>';
                if (!after_arrow and !before_arrow) start = i + 1;
            },
            else => {},
        }
    }
    // We can't suggest anything inside an open quote.
    if (quote != 0) return null;
    if (start > buffer.len) return null;
    return buffer[start..];
}

pub const Where = enum {
    /// An empty line or an open quote.
    nothing,
    /// The command name itself is being typed.
    command,
    /// A sub-command, a flag or a plain argument comes next.
    argument,
    /// The value of a flag comes next.
    flag_value,
};

/// Where the cursor is, in terms of the command being typed.
pub const Context = struct {
    where: Where = .nothing,
    /// First word of the command, for example "git".
    root: []const u8 = "",
    /// Deepest sub-command we know. Null when the tool has no spec.
    cmd: ?*const Cmd = null,
    /// The word under the cursor. Empty right after a space.
    partial: []const u8 = "",
    /// How many plain words came after the deepest sub-command.
    /// "git push origin " has one: "origin".
    args: usize = 0,
};

/// The last word of `segment`. A space after a backslash doesn't end a word.
fn trailingWord(segment: []const u8) []const u8 {
    var start = segment.len;
    while (start > 0) : (start -= 1) {
        const c = segment[start - 1];
        if ((c == ' ' or c == '\t') and !(start >= 2 and segment[start - 2] == platform.escape)) break;
    }
    return segment[start..];
}

/// Words that go before the real command, like "sudo".
pub const wrappers = [_][]const u8{ "sudo", "doas", "env", "time", "nohup", "exec", "command", "builtin", "noglob", "nocorrect" };

/// Redirects like ">out.txt", "2>&1", "<in" and "&>log". Null for a normal word.
/// True when the file name is the next word, like after a lone ">".
fn redirect(word: []const u8) ?bool {
    var i: usize = 0;
    while (i < word.len and std.ascii.isDigit(word[i])) i += 1;
    if (i + 1 < word.len and word[i] == '&' and word[i + 1] == '>') i += 1;
    if (i == word.len or (word[i] != '>' and word[i] != '<')) return null;
    while (i < word.len and std.mem.indexOfScalar(u8, "<>&|", word[i]) != null) i += 1;
    return i == word.len;
}

pub fn context(buffer: []const u8) Context {
    return contextIn(commands, buffer);
}

pub fn contextIn(list: []const Cmd, buffer: []const u8) Context {
    var ctx: Context = .{};
    const segment = lastSegment(buffer) orelse return ctx;
    // The word under the cursor. "my\ file" is one word.
    const tail = trailingWord(segment);
    const ends_with_space = segment.len > 0 and tail.len == 0;

    var words = std.mem.tokenizeAny(u8, segment, " \t");
    var first = words.next() orelse return ctx;
    // Skip what comes before the command: "sudo", "time", "VAR=value".
    // While you type one of these, it's a command name like any other.
    while (std.mem.indexOfScalar(u8, first, '=') != null or
        (inList(&wrappers, first) and (words.peek() != null or ends_with_space)))
    {
        first = words.next() orelse return ctx;
    }
    ctx.root = first;
    if (words.peek() == null and !ends_with_space) {
        ctx.where = .command;
        // Not `first`, because "./My\ " is one word that continues after the space.
        ctx.partial = tail;
        return ctx;
    }

    ctx.cmd = findCmd(list, first);
    ctx.where = .argument;
    var skip_next = false;
    // The word before was a flag we don't know, so this one can be its value.
    var after_flag = false;
    while (words.next()) |word| {
        const is_last = words.peek() == null and !ends_with_space;
        if (is_last) {
            ctx.partial = tail;
            if (skip_next) ctx.where = .flag_value;
            return ctx;
        }
        if (skip_next) {
            skip_next = false;
            continue;
        }
        // A redirect isn't an argument. After a lone ">" the next word is its file.
        if (redirect(word)) |file_is_next| {
            skip_next = file_is_next;
            continue;
        }
        const cmd = ctx.cmd orelse {
            if (word.len > 0 and word[0] != '-') ctx.args += 1;
            continue;
        };
        const maybe_value = after_flag;
        after_flag = false;
        if (word.len > 0 and word[0] == '-') {
            // "--flag=value" has its value inside.
            if (std.mem.indexOfScalar(u8, word, '=') != null) continue;
            if (findOpt(cmd.opts, word)) |o| skip_next = o.takes_arg else after_flag = true;
            continue;
        }
        // A sub-command comes first. After another word it's free text: "claude explain the auth".
        if (ctx.args == 0) {
            if (findCmd(cmd.subs, word)) |sub| {
                ctx.cmd = sub;
                continue;
            }
            // Still before the sub-command: the value of a flag, or "+nightly" for cargo.
            if (cmd.subs.len > 0 and (maybe_value or word[0] == '+')) continue;
        }
        ctx.args += 1;
    }
    if (skip_next) ctx.where = .flag_value;
    return ctx;
}

pub fn complete(buffer: []const u8) Result {
    return completeIn(commands, buffer);
}

fn completeIn(list: []const Cmd, buffer: []const u8) Result {
    var result: Result = .{};
    const ctx = contextIn(list, buffer);
    if (ctx.where != .argument) return result;
    const cmd = ctx.cmd orelse return result;
    const partial = ctx.partial;

    if (partial.len > 0 and partial[0] == '-') {
        for (cmd.opts) |*o| {
            for (o.names) |n| {
                if (n.len > partial.len and std.mem.startsWith(u8, n, partial)) {
                    if (result.ghost.len == 0 and partial.len >= 2) result.ghost = n[partial.len..];
                    result.matches += 1;
                    break;
                }
            }
        }
        return result;
    }

    // A sub-command comes first. After another word it's free text: "claude fix the lo".
    if (ctx.args > 0) return result;
    for (cmd.subs) |*s| {
        if (!std.mem.startsWith(u8, s.name, partial)) continue;
        if (s.name.len == partial.len) {
            // Already complete.
            return .{};
        }
        if (result.ghost.len == 0 and partial.len >= 1) result.ghost = s.name[partial.len..];
        result.matches += 1;
    }
    return result;
}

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

test "the start of a sub-command gets the rest as ghost" {
    const r = completeIn(&test_cmds, "git st");
    try std.testing.expectEqualStrings("atus", r.ghost);
    try std.testing.expectEqual(@as(usize, 2), r.matches);
}

test "space after the command lists sub-commands without a ghost" {
    const r = completeIn(&test_cmds, "git ");
    try std.testing.expectEqualStrings("", r.ghost);
    try std.testing.expectEqual(@as(usize, 4), r.matches);
}

test "nested sub-command" {
    const r = completeIn(&test_cmds, "git stash p");
    try std.testing.expectEqualStrings("op", r.ghost);
    try std.testing.expectEqual(@as(usize, 2), r.matches);
}

test "flags" {
    var r = completeIn(&test_cmds, "git commit --a");
    try std.testing.expectEqualStrings("mend", r.ghost);
    try std.testing.expectEqual(@as(usize, 2), r.matches);
    // One dash isn't enough for grey text, but the menu shows up.
    r = completeIn(&test_cmds, "git commit -");
    try std.testing.expectEqualStrings("", r.ghost);
    try std.testing.expectEqual(@as(usize, 3), r.matches);
}

test "nothing while typing a flag value" {
    var r = completeIn(&test_cmds, "git commit -m ");
    try std.testing.expectEqual(@as(usize, 0), r.matches);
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
    try std.testing.expectEqual(@as(usize, 0), r.matches);
    r = completeIn(&test_cmds, "git status");
    try std.testing.expectEqualStrings("", r.ghost);
    try std.testing.expectEqual(@as(usize, 0), r.matches);
    r = completeIn(&test_cmds, "gi");
    try std.testing.expectEqual(@as(usize, 0), r.matches);
}

test "context" {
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

    // After a plain word the rest is free text, so "stash" is no sub-command here.
    const free = contextIn(&test_cmds, "git fix the stash ");
    try std.testing.expectEqualStrings("git", free.cmd.?.name);
    try std.testing.expectEqual(@as(usize, 3), free.args);
    // A flag we don't know, with or without a value, and "+nightly" don't count as a word.
    for ([_][]const u8{ "git --no-pager stash ", "git --work-tree /x stash ", "git +nightly stash " }) |line| {
        const found = contextIn(&test_cmds, line);
        try std.testing.expectEqualStrings("stash", found.cmd.?.name);
        try std.testing.expectEqual(@as(usize, 0), found.args);
    }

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
    try testing.expectEqual(@as(usize, 0), r.matches);
}

test "a backslash is part of a path, and a backtick escapes" {
    if (!platform.is_windows) return error.SkipZigTest;
    var c = context("cat C:\\my` notes\\");
    try testing.expectEqualStrings("cat", c.root);
    try testing.expectEqualStrings("C:\\my` notes\\", c.partial);
    c = context("cd \"C:\\a b\\\"; git st");
    try testing.expectEqualStrings("git", c.root);
    c = context("1..3 | foreach { git checkout ");
    try testing.expectEqualStrings("git", c.root);
    try testing.expectEqualStrings("checkout", c.cmd.?.name);
}

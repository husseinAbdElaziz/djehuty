//! Loads the commands from the history file of the shell.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const History = @import("../history.zig").History;
const readers = @import("readers.zig");
const redact = @import("../redact.zig");
const helpers = @import("test_helpers.zig");
const guess = helpers.guess;

/// Reads the plain and the extended format.
/// `known` is how often each command is in our own file. We skip that many of its
/// newest runs, so they don't count twice.
pub fn importZsh(self: *History, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
    return importFile(self, readers.ZshReader, text, known);
}

/// `known` works like in `importZsh`.
pub fn importBash(self: *History, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
    return importFile(self, readers.BashReader, text, known);
}

pub fn importPowerShell(self: *History, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
    return importFile(self, readers.PowerShellReader, text, known);
}

fn importFile(self: *History, comptime Reader: type, text: []const u8, known: ?*std.StringHashMapUnmanaged(u32)) Allocator.Error!void {
    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cmds: std.ArrayList([]const u8) = .empty;
    var reader = Reader.init(text);
    defer reader.deinit(self.gpa);
    while (try reader.next(self.gpa)) |cmd| {
        if (!History.wanted(cmd)) continue;
        // Skip commands with a secret, same as for live ones.
        const clean = try redact.redact(self.gpa, cmd);
        defer self.gpa.free(clean);
        if (std.mem.eql(u8, clean, cmd)) try cmds.append(arena, try arena.dupe(u8, std.mem.trimEnd(u8, cmd, " \t\r\n")));
    }
    if (known) |counts| {
        var i = cmds.items.len;
        while (i > 0) {
            i -= 1;
            const left = counts.getPtr(cmds.items[i]) orelse continue;
            if (left.* == 0) continue;
            left.* -= 1;
            cmds.items[i] = "";
        }
    }

    const started_here = self.sorted;
    self.beginLoad();
    defer if (started_here) self.endLoad();
    // The file doesn't say which shell ran what, so use the line before.
    var prev: ?u32 = null;
    for (cmds.items) |cmd| {
        prev = if (cmd.len > 0) try self.record(.{ .cmd = cmd, .prev = prev }) else null;
    }
}

test "import skips commands with a secret" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try h.importZsh(": 1:0;docker login -u bob -p hunter2 reg.io\n: 2:0;docker ps -a\nexport DB_PASSWORD=hunter2\n", null);
    try testing.expectEqual(@as(usize, 1), h.entries.items.len);
    try testing.expectEqualStrings(" ps -a", guess(&h, "docker", .{}));
}

test "import zsh history" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try h.importZsh(": 1700000000:0;git status\n" ++
        ": 1700000001:2;echo one \\\n" ++
        "two\n" ++
        "plain command\n" ++
        ": > old.log; date\n" ++
        ": 1700000002:0;caf\x83\xe3\x83\x89\n", null);
    try testing.expectEqualStrings(" status", guess(&h, "git", .{}));
    // Only show the first line of a command with many lines.
    try testing.expectEqualStrings(" one", guess(&h, "echo", .{}));
    try testing.expectEqualStrings(" command", guess(&h, "plain", .{}));
    // A plain line that looks like a timestamp stays whole.
    try testing.expectEqualStrings(" old.log; date", guess(&h, ": >", .{}));
    try testing.expectEqualStrings("é", guess(&h, "caf", .{}));
}

test "import bash history" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try h.importBash("git status\nmake test\ngit status\n", null);
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    try testing.expectEqualStrings("tus", guess(&h, "git sta", .{}));
}

test "import bash history with times" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    // A command with a secret isn't kept.
    try h.importBash("#1700000000\ndocker login -u bob -p hunter2 reg.io\n#1700000001\ndocker ps -a\n", null);
    try testing.expectEqual(@as(usize, 1), h.entries.items.len);
    try testing.expectEqualStrings(" ps -a", guess(&h, "docker", .{}));
}

test "fuzz import" {
    try testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *testing.Smith) !void {
    var h = History.init(testing.allocator);
    defer h.deinit();
    var buf: [512]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    try h.importZsh(buf[0..n], null);
    const prefix = buf[0..@min(n, 3)];
    if (h.predict(prefix, .{ .cwd = "/x" })) |text| try testing.expect(text.len > 0);
    var it = h.words(prefix, 0, .{});
    while (it.next()) |word| try testing.expect(word.text.len > 0);
}

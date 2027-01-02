//! Loads the commands from the history file of the shell.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const History = @import("../history.zig").History;
const Lines = @import("lines.zig").Lines;
const readers = @import("readers.zig");
const redact = @import("../redact.zig");
const helpers = @import("test_helpers.zig");
const guess = helpers.guess;

/// Which shell wrote the file.
pub const Format = enum { zsh, bash, powershell };

/// How often each command is in our own file. It only holds the hashes.
pub const Known = struct {
    counts: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    pub fn deinit(self: *Known, gpa: Allocator) void {
        self.counts.deinit(gpa);
    }

    pub fn add(self: *Known, gpa: Allocator, cmd: []const u8) Allocator.Error!void {
        const slot = try self.counts.getOrPutValue(gpa, hashOf(cmd), 0);
        slot.value_ptr.* += 1;
    }

    fn take(self: *Known, hash: u64) bool {
        const left = self.counts.getPtr(hash) orelse return false;
        if (left.* == 0) return false;
        left.* -= 1;
        return true;
    }
};

/// A command we skip: it has a secret, or our own file has it.
const has_secret: u64 = 0;
const is_known: u64 = std.math.maxInt(u64);

fn hashOf(cmd: []const u8) u64 {
    return std.math.clamp(std.hash.Wyhash.hash(0, std.mem.trimEnd(u8, cmd, " \t\r\n")), 1, is_known - 1);
}

/// Loads a history file. We skip as many of the newest runs of a command as `known` has,
/// so they don't count twice.
pub fn import(self: *History, lines: *Lines, format: Format, known: ?*Known) Allocator.Error!void {
    return switch (format) {
        .zsh => importFile(self, readers.ZshReader, lines, known),
        .bash => importFile(self, readers.BashReader, lines, known),
        .powershell => importFile(self, readers.PowerShellReader, lines, known),
    };
}

/// Reads the file two times, so its commands don't have to be in memory.
fn importFile(self: *History, comptime Reader: type, lines: *Lines, known: ?*Known) Allocator.Error!void {
    const gpa = self.gpa;
    // The hash of each command, or why we skip it.
    var runs: std.ArrayList(u64) = .empty;
    defer runs.deinit(gpa);
    {
        var reader = Reader.init(lines);
        defer reader.deinit(gpa);
        while (try reader.next(gpa)) |cmd| {
            if (!History.wanted(cmd)) continue;
            // Skip commands with a secret, same as for live ones.
            try runs.append(gpa, if (try redact.hasSecret(gpa, cmd)) has_secret else hashOf(cmd));
        }
    }
    if (known) |counts| {
        var i = runs.items.len;
        while (i > 0) {
            i -= 1;
            if (runs.items[i] != has_secret and counts.take(runs.items[i])) runs.items[i] = is_known;
        }
    }
    try lines.rewind();

    const started_here = self.sorted;
    self.beginLoad();
    defer if (started_here) self.endLoad();
    var reader = Reader.init(lines);
    defer reader.deinit(gpa);
    // The file doesn't say which shell ran what, so use the line before.
    var prev: ?u32 = null;
    for (runs.items) |run| {
        // A shell can change the file between the rounds. What we didn't see before is skipped.
        const cmd = while (try reader.next(gpa)) |cmd| {
            if (History.wanted(cmd)) break cmd;
        } else return;
        // We don't load this one, so we don't know what came before the next one.
        if (run == has_secret or run == is_known or run != hashOf(cmd)) {
            prev = null;
            continue;
        }
        prev = try self.record(.{ .cmd = cmd, .prev = prev });
    }
}

fn load(h: *History, format: Format, text: []const u8) !void {
    var lines = Lines.ofText(text);
    try h.import(&lines, format, null);
}

test "runs that are in our own file don't count twice" {
    const gpa = testing.allocator;
    var h = History.init(gpa);
    defer h.deinit();
    var known: Known = .{};
    defer known.deinit(gpa);
    for (0..4) |_| try known.add(gpa, "ls");
    try known.add(gpa, "make test");
    var lines = Lines.ofText("ls\ngit status\nls \nls\nmake test\nls\nls\n");
    try h.import(&lines, .zsh, &known);
    // Five times "ls", and our file has four of them.
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    try testing.expectEqual(@as(u32, 1), h.entries.items[0].count);
    try testing.expectEqualStrings("git status", h.texts().of(1));
}

test "import skips commands with a secret" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try load(&h, .zsh, ": 1:0;docker login -u bob -p hunter2 reg.io\n: 2:0;docker ps -a\nexport DB_PASSWORD=hunter2\n");
    try testing.expectEqual(@as(usize, 1), h.entries.items.len);
    try testing.expectEqualStrings(" ps -a", guess(&h, "docker", .{}));
}

test "a skipped command breaks the chain of what ran after what" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try load(&h, .bash, "make build\nexport DB_PASSWORD=hunter2\nmake deploy\n");
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    // "make deploy" ran after the export, not after "make build".
    var after = h.follows.after(0);
    try testing.expect(after.next() == null);
}

test "import zsh history" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    try load(&h, .zsh, ": 1700000000:0;git status\n" ++
        ": 1700000001:2;echo one \\\n" ++
        "two\n" ++
        "plain command\n" ++
        ": > old.log; date\n" ++
        ": 1700000002:0;caf\x83\xe3\x83\x89\n");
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
    try load(&h, .bash, "git status\nmake test\ngit status\n");
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    try testing.expectEqualStrings("tus", guess(&h, "git sta", .{}));
}

test "import bash history with times" {
    var h = History.init(testing.allocator);
    defer h.deinit();
    // A command with a secret isn't kept.
    try load(&h, .bash, "#1700000000\ndocker login -u bob -p hunter2 reg.io\n#1700000001\ndocker ps -a\n");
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
    try load(&h, .zsh, buf[0..n]);
    const prefix = buf[0..@min(n, 3)];
    if (h.predict(prefix, .{ .cwd = "/x" })) |text| try testing.expect(text.len > 0);
    var it = h.words(prefix, 0, .{});
    while (it.next()) |word| try testing.expect(word.text.len > 0);
}

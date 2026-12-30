//! Read the history files of zsh, bash and PowerShell, one command at a time.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

pub const ZshReader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    cmd: std.ArrayList(u8) = .empty,

    pub fn init(text: []const u8) ZshReader {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn deinit(self: *ZshReader, gpa: Allocator) void {
        self.cmd.deinit(gpa);
    }

    /// Null at the end. The text is valid until the next call.
    pub fn next(self: *ZshReader, gpa: Allocator) Allocator.Error!?[]const u8 {
        self.cmd.clearRetainingCapacity();
        while (self.lines.next()) |raw| {
            var line = raw;
            if (self.cmd.items.len == 0) line = afterTimestamp(line) orelse line;
            // A backslash at the end means the command continues on the next line.
            if (line.len > 0 and line[line.len - 1] == '\\') {
                try appendUnmeta(gpa, &self.cmd, line[0 .. line.len - 1]);
                try self.cmd.append(gpa, '\n');
                continue;
            }
            try appendUnmeta(gpa, &self.cmd, line);
            return self.cmd.items;
        }
        return null;
    }
};

/// With HISTTIMEFORMAT there's a line like "#1700000000" before each command,
/// and a command can have many lines. Without it, each line is one command.
pub const BashReader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    cmd: std.ArrayList(u8) = .empty,
    /// True when the file has timestamps.
    timed: bool = false,

    pub fn init(text: []const u8) BashReader {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn deinit(self: *BashReader, gpa: Allocator) void {
        self.cmd.deinit(gpa);
    }

    /// Null at the end. The text is valid until the next call.
    pub fn next(self: *BashReader, gpa: Allocator) Allocator.Error!?[]const u8 {
        self.cmd.clearRetainingCapacity();
        while (self.lines.next()) |line| {
            if (isTimeLine(line)) {
                self.timed = true;
                if (self.cmd.items.len > 0) return self.cmd.items;
                continue;
            }
            if (!self.timed) return line;
            if (self.cmd.items.len > 0) try self.cmd.append(gpa, '\n');
            try self.cmd.appendSlice(gpa, line);
        }
        // Drop the newline at the end of the file.
        const last = std.mem.trimEnd(u8, self.cmd.items, "\n");
        return if (last.len > 0) last else null;
    }

    /// Like "#1700000000".
    fn isTimeLine(line: []const u8) bool {
        if (line.len < 2 or line[0] != '#') return false;
        for (line[1..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
};

/// In a command with many lines, each line except the last one ends with a "`".
pub const PowerShellReader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    cmd: std.ArrayList(u8) = .empty,

    pub fn init(text: []const u8) PowerShellReader {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn deinit(self: *PowerShellReader, gpa: Allocator) void {
        self.cmd.deinit(gpa);
    }

    /// Null at the end. The text is valid until the next call.
    pub fn next(self: *PowerShellReader, gpa: Allocator) Allocator.Error!?[]const u8 {
        self.cmd.clearRetainingCapacity();
        while (self.lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (!std.mem.endsWith(u8, line, "`")) {
                try self.cmd.appendSlice(gpa, line);
                return self.cmd.items;
            }
            try self.cmd.appendSlice(gpa, line[0 .. line.len - 1]);
            try self.cmd.append(gpa, '\n');
        }
        return if (self.cmd.items.len > 0) self.cmd.items else null;
    }
};

/// The command in an extended line like ": 1700000000:0;command".
/// Null for a plain line, and ": > file; ls" is a plain line too.
fn afterTimestamp(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, ": ")) return null;
    var i: usize = 2;
    // Start time, then how long it ran.
    for ([_]u8{ ':', ';' }) |end| {
        const from = i;
        while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
        if (i == from or i == line.len or line[i] != end) return null;
        i += 1;
    }
    return line[i..];
}

/// zsh stores some bytes as 0x83 followed by the byte xor 32.
fn appendUnmeta(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == 0x83 and i + 1 < s.len) {
            i += 1;
            try out.append(gpa, s[i] ^ 32);
        } else {
            try out.append(gpa, s[i]);
        }
    }
}

test "bash history with times: a time is no command, and many lines stay one command" {
    const gpa = testing.allocator;
    var reader = BashReader.init("#1700000000\nls -la\n#1700000001\nfor i in 1 2; do\n\necho $i\ndone\n#1700000002\nmake\n");
    defer reader.deinit(gpa);
    try testing.expectEqualStrings("ls -la", (try reader.next(gpa)).?);
    try testing.expectEqualStrings("for i in 1 2; do\n\necho $i\ndone", (try reader.next(gpa)).?);
    try testing.expectEqualStrings("make", (try reader.next(gpa)).?);
    try testing.expect(try reader.next(gpa) == null);
}

test "a PowerShell history file keeps commands with many lines together" {
    const gpa = testing.allocator;
    var reader = PowerShellReader.init("git status\r\nforeach ($i in 1..2) {`\r\n  $i`\r\n}\r\nls");
    defer reader.deinit(gpa);
    try testing.expectEqualStrings("git status", (try reader.next(gpa)).?);
    try testing.expectEqualStrings("foreach ($i in 1..2) {\n  $i\n}", (try reader.next(gpa)).?);
    try testing.expectEqualStrings("ls", (try reader.next(gpa)).?);
    try testing.expect(try reader.next(gpa) == null);
}

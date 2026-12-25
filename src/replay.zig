//! Measures how good the grey text is, on a real shell history.
//!
//!   zig build replay -- ~/.zsh_history [how many commands to test]
//!
//! It plays the history back. For each of the last commands it "types" the command
//! letter by letter and counts the key presses a user needs who takes the grey text
//! whenever it is right. Less keys is better.
//! "before" is the old rule: show the newest command that starts with the line.
//! Only numbers are printed, never a command.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const history = @import("history.zig");
const History = history.History;
const redact = @import("redact.zig");

const Keys = struct {
    /// Keys with Right arrow only: the grey text is taken when all of it is right.
    all: u64 = 0,
    /// Keys with Right arrow and Alt-F: one right word can be taken too.
    words: u64 = 0,
};

/// The old rule, kept here only to compare.
fn newestMatch(h: *const History, prefix: []const u8) []const u8 {
    var best: ?*const history.Entry = null;
    for (h.entries.items) |*e| {
        if (e.cmd.len <= prefix.len or !std.mem.startsWith(u8, e.cmd, prefix)) continue;
        if (best == null or e.last_seq > best.?.last_seq) best = e;
    }
    const rest = (best orelse return "").cmd[prefix.len..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
}

/// The first word of the grey text, with the blanks in front of it. This is what Alt-F takes.
fn firstWord(ghost: []const u8) []const u8 {
    var i: usize = 0;
    while (i < ghost.len and (ghost[i] == ' ' or ghost[i] == '\t')) i += 1;
    while (i < ghost.len and ghost[i] != ' ' and ghost[i] != '\t') i += 1;
    return ghost[0..i];
}

const Typist = struct {
    h: *History,
    arena: Allocator,
    prev: ?u32,
    old_rule: bool,
    asked: u64 = 0,

    fn ghost(self: *Typist, typed: []const u8) []const u8 {
        self.asked += 1;
        if (self.old_rule) return if (typed.len == 0) "" else newestMatch(self.h, typed);
        const q: history.Query = .{ .prev = self.prev };
        if (typed.len == 0) return self.h.next(q) orelse "";
        if (self.h.predict(typed, q)) |rest| return rest;
        return (self.h.reuse(self.arena, typed, q) catch null) orelse "";
    }

    /// How many keys it takes to get `target` on the line.
    fn keys(self: *Typist, target: []const u8, alt_f: bool) u64 {
        var pos: usize = 0;
        var count: u64 = 0;
        while (pos < target.len) {
            const g = self.ghost(target[0..pos]);
            const rest = target[pos..];
            count += 1;
            if (g.len >= 2 and std.mem.startsWith(u8, rest, g)) {
                pos += g.len;
            } else if (alt_f and firstWord(g).len >= 2 and std.mem.startsWith(u8, rest, firstWord(g))) {
                pos += firstWord(g).len;
            } else {
                pos += 1;
            }
        }
        return @min(count, target.len);
    }
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: zig build replay -- <zsh history file> [commands to test]\n", .{});
        return 2;
    }
    const want: usize = if (args.len > 2) std.fmt.parseInt(usize, args[2], 10) catch 2500 else 2500;
    const text = try Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(64 << 20));

    // The commands in the order they were run. Ones with a secret are left out, like in the daemon.
    var cmds: std.ArrayList([]const u8) = .empty;
    var reader = history.ZshReader.init(text);
    defer reader.deinit(gpa);
    while (try reader.next(gpa)) |cmd| {
        if (!History.wanted(cmd)) continue;
        const clean = try redact.redact(gpa, cmd);
        defer gpa.free(clean);
        if (std.mem.eql(u8, clean, cmd)) try cmds.append(arena, try arena.dupe(u8, cmd));
    }
    const n = cmds.items.len;
    if (n < 100) {
        std.debug.print("that history is too short to say anything ({d} commands)\n", .{n});
        return 1;
    }
    // The first part only fills the history. A guess needs something to go on.
    const start = @max(n - @min(want, n), n / 4);

    var h = History.init(gpa);
    defer h.deinit();
    var typed: u64 = 0;
    var tested: u64 = 0;
    var before: Keys = .{};
    var now: Keys = .{};
    var empty_shown: u64 = 0;
    var empty_right: u64 = 0;
    var asked: u64 = 0;
    var spent_ns: u64 = 0;
    var prev: ?u32 = null;
    for (cmds.items, 0..) |cmd, i| {
        if (i >= start and std.mem.indexOfScalar(u8, cmd, '\n') == null) {
            tested += 1;
            typed += cmd.len;
            var old: Typist = .{ .h = &h, .arena = arena, .prev = prev, .old_rule = true };
            before.all += old.keys(cmd, false);
            before.words += old.keys(cmd, true);

            var new: Typist = .{ .h = &h, .arena = arena, .prev = prev, .old_rule = false };
            const t0 = Io.Clock.awake.now(io);
            now.all += new.keys(cmd, false);
            spent_ns += @intCast(@max(t0.untilNow(io, .awake).toNanoseconds(), 0));
            asked += new.asked;
            now.words += new.keys(cmd, true);
            if (h.next(.{ .prev = prev })) |guess| {
                empty_shown += 1;
                if (std.mem.eql(u8, guess, cmd)) empty_right += 1;
            }
        }
        prev = try h.record(.{ .cmd = cmd, .prev = prev });
    }

    const saved = struct {
        fn percent(keys: u64, letters: u64) f64 {
            return 100.0 * (1.0 - @as(f64, @floatFromInt(keys)) / @as(f64, @floatFromInt(letters)));
        }
    }.percent;
    var out_buf: [1024]u8 = undefined;
    var out: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const w = &out.interface;
    try w.print("commands: {d} ({d} different), tested the last {d}\n", .{ n, h.entries.items.len, tested });
    try w.print("keys saved with Right arrow only:       before {d:.1}%   now {d:.1}%\n", .{ saved(before.all, typed), saved(now.all, typed) });
    try w.print("keys saved with Right arrow and Alt-F:  before {d:.1}%   now {d:.1}%\n", .{ saved(before.words, typed), saved(now.words, typed) });
    try w.print("empty line: a next command was shown {d} times, {d} of them right\n", .{ empty_shown, empty_right });
    try w.print("one guess takes {d:.1} us on average\n", .{@as(f64, @floatFromInt(spent_ns)) / @as(f64, @floatFromInt(@max(asked, 1))) / 1000.0});
    try w.flush();
    return 0;
}

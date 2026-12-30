//! Counts of what the user accepted. Only numbers, never a command.
//! The shell counts for each line, and the daemon adds them up per day.
//! The numbers come from a socket and a file, so they can be anything.
//! Sums stop at the biggest number and don't fail.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Where a suggestion came from. The messages and the file use the same names.
pub const Source = enum { history, reuse, next, spec, smart, menu, list, ai };
pub const sources = [_]Source{ .history, .reuse, .next, .spec, .smart, .menu, .list, .ai };

pub const Count = struct {
    /// Commands where grey text from this source was on screen.
    shown: u32 = 0,
    /// Commands where the user took some of it.
    took: u32 = 0,
    /// Letters the user didn't have to type.
    letters: u64 = 0,
};

pub const Day = struct {
    /// Days since 1970, UTC.
    day: u32 = 0,
    /// Commands that were run.
    lines: u32 = 0,
    /// Letters in those commands.
    letters: u64 = 0,
    by: [sources.len]Count = @splat(.{}),

    pub fn taken(self: *const Day) u64 {
        var sum: u64 = 0;
        for (self.by) |count| sum +|= count.letters;
        return sum;
    }
};

/// Older days are dropped.
pub const keep_days = 90;
/// Max letters for one command, in case the socket sends a wrong number.
const max_letters = 10_000;

pub fn today(io: Io) u32 {
    const day = @divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_day);
    return std.math.cast(u32, day) orelse 0;
}

pub const Stats = struct {
    /// Oldest day first.
    days: std.ArrayList(Day) = .empty,

    pub fn deinit(self: *Stats, gpa: Allocator) void {
        self.days.deinit(gpa);
    }

    /// Adds one command. `letters_text` is its length, and `counts_text` has one
    /// "name:shown:letters" per source, separated by commas.
    pub fn add(self: *Stats, gpa: Allocator, day_now: u32, letters_text: []const u8, counts_text: []const u8) Allocator.Error!void {
        const letters = @min(std.fmt.parseInt(u32, letters_text, 10) catch return, max_letters);
        if (letters == 0) return;
        const day = try self.dayFor(gpa, day_now);
        day.lines +|= 1;
        day.letters +|= letters;
        // You can accept letters and delete them again, so never count more than the line has.
        var room: u64 = letters;
        var items = std.mem.tokenizeScalar(u8, counts_text, ',');
        while (items.next()) |item| {
            var parts = std.mem.splitScalar(u8, item, ':');
            const source = std.meta.stringToEnum(Source, parts.first()) orelse continue;
            const shown = std.mem.eql(u8, parts.next() orelse "", "1");
            const took = @min(std.fmt.parseInt(u64, parts.next() orelse "", 10) catch 0, room);
            room -= took;
            const count = &day.by[@backingInt(source)];
            if (shown) count.shown +|= 1;
            if (took > 0) {
                count.took +|= 1;
                count.letters +|= took;
            }
        }
    }

    fn dayFor(self: *Stats, gpa: Allocator, day_now: u32) Allocator.Error!*Day {
        const days = &self.days;
        // When the clock goes back, count into the newest day.
        if (days.items.len > 0 and days.items[days.items.len - 1].day >= day_now) return &days.items[days.items.len - 1];
        var old: usize = 0;
        while (old < days.items.len and days.items[old].day +| keep_days <= day_now) old += 1;
        days.replaceRangeAssumeCapacity(0, old, &.{});
        try days.append(gpa, .{ .day = day_now });
        return &days.items[days.items.len - 1];
    }

    /// The sum of the last `span` days.
    pub fn total(self: *const Stats, day_now: u32, span: u32) Day {
        var all: Day = .{ .day = day_now };
        for (self.days.items) |day| {
            if (day.day +| span <= day_now) continue;
            all.lines +|= day.lines;
            all.letters +|= day.letters;
            for (&all.by, day.by) |*sum, count| {
                sum.shown +|= count.shown;
                sum.took +|= count.took;
                sum.letters +|= count.letters;
            }
        }
        return all;
    }

    /// The text of the file: one day per line. Caller frees.
    pub fn write(self: *const Stats, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (self.days.items) |day| {
            try out.print(gpa, "{d}\t{d}\t{d}", .{ day.day, day.lines, day.letters });
            for (sources, day.by) |source, count| {
                try out.print(gpa, "\t{s}:{d}:{d}:{d}", .{ @tagName(source), count.shown, count.took, count.letters });
            }
            try out.append(gpa, '\n');
        }
        return out.toOwnedSlice(gpa);
    }

    /// Skips lines that make no sense.
    pub fn parse(gpa: Allocator, text: []const u8) Allocator.Error!Stats {
        var self: Stats = .{};
        errdefer self.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, '\t');
            var day: Day = .{};
            day.day = std.fmt.parseInt(u32, fields.first(), 10) catch continue;
            day.lines = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch continue;
            day.letters = std.fmt.parseInt(u64, fields.next() orelse "", 10) catch continue;
            while (fields.next()) |item| {
                var parts = std.mem.splitScalar(u8, item, ':');
                const source = std.meta.stringToEnum(Source, parts.first()) orelse continue;
                const count = &day.by[@backingInt(source)];
                count.shown = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch 0;
                count.took = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch 0;
                count.letters = std.fmt.parseInt(u64, parts.next() orelse "", 10) catch 0;
            }
            try self.days.append(gpa, day);
        }
        return self;
    }
};

test "what the user took is counted per day" {
    const gpa = testing.allocator;
    var s: Stats = .{};
    defer s.deinit(gpa);

    // A line of 20 letters: 12 came from the history, the model was shown and not taken.
    try s.add(gpa, 100, "20", "history:1:12,ai:1:0");
    // The next line: a menu row gave 5 letters.
    try s.add(gpa, 100, "10", "list:0:5");
    // A line without any help still counts.
    try s.add(gpa, 100, "7", "");

    const day = s.total(100, 1);
    try testing.expectEqual(3, day.lines);
    try testing.expectEqual(37, day.letters);
    try testing.expectEqual(17, day.taken());
    const history = day.by[@backingInt(Source.history)];
    try testing.expectEqual(Count{ .shown = 1, .took = 1, .letters = 12 }, history);
    const ai = day.by[@backingInt(Source.ai)];
    try testing.expectEqual(Count{ .shown = 1, .took = 0, .letters = 0 }, ai);
    const list = day.by[@backingInt(Source.list)];
    try testing.expectEqual(Count{ .shown = 0, .took = 1, .letters = 5 }, list);
}

test "odd numbers from the shell do no harm" {
    const gpa = testing.allocator;
    var s: Stats = .{};
    defer s.deinit(gpa);

    // More letters taken than the line has: the user deleted some again.
    try s.add(gpa, 100, "10", "history:1:8,next:1:8");
    try testing.expectEqual(10, s.total(100, 1).taken());
    // Not a number, an empty line, a source we don't know.
    try s.add(gpa, 100, "many", "history:1:3");
    try s.add(gpa, 100, "0", "history:1:3");
    try s.add(gpa, 100, "5", "magic:1:3,history:x:y,:::,ai");
    try testing.expectEqual(2, s.total(100, 1).lines);
    try testing.expectEqual(10, s.total(100, 1).taken());
    // A huge length is cut.
    try s.add(gpa, 100, "4000000000", "");
    try testing.expect(s.total(100, 1).letters < 20_000);
}

test "the counts go to a file and come back" {
    const gpa = testing.allocator;
    var s: Stats = .{};
    defer s.deinit(gpa);
    try s.add(gpa, 100, "20", "history:1:12,ai:1:0");
    try s.add(gpa, 103, "9", "next:1:9");

    const text = try s.write(gpa);
    defer gpa.free(text);
    try testing.expectEqualStrings(
        "100\t1\t20\thistory:1:1:12\treuse:0:0:0\tnext:0:0:0\tspec:0:0:0\tsmart:0:0:0\tmenu:0:0:0\tlist:0:0:0\tai:1:0:0\n" ++
            "103\t1\t9\thistory:0:0:0\treuse:0:0:0\tnext:1:1:9\tspec:0:0:0\tsmart:0:0:0\tmenu:0:0:0\tlist:0:0:0\tai:0:0:0\n",
        text,
    );

    var back = try Stats.parse(gpa, text);
    defer back.deinit(gpa);
    const again = try back.write(gpa);
    defer gpa.free(again);
    try testing.expectEqualStrings(text, again);

    // Read what we can from a broken file.
    var broken = try Stats.parse(gpa, "not a day\n\n105\t2\t30\thistory:1:1:4\tfuture:9:9:9\n106\n");
    defer broken.deinit(gpa);
    try testing.expectEqual(1, broken.days.items.len);
    try testing.expectEqual(4, broken.total(105, 1).taken());
}

test "a file with huge numbers does no harm" {
    const gpa = testing.allocator;
    const huge = "\t4294967295\t18446744073709551615\thistory:4294967295:4294967295:18446744073709551615\n";
    var s = try Stats.parse(gpa, "100" ++ huge ++ "101" ++ huge ++ "4294967295" ++ huge);
    defer s.deinit(gpa);
    // Sums stop at the biggest number and don't fail.
    const all = s.total(101, 90);
    try testing.expectEqual(std.math.maxInt(u32), all.lines);
    try testing.expectEqual(std.math.maxInt(u64), all.letters);
    try testing.expectEqual(std.math.maxInt(u64), all.taken());
    // The last day in the file is in the future, so we keep counting in it.
    try s.add(gpa, 102, "10", "history:1:5");
    try testing.expectEqual(3, s.days.items.len);
    _ = s.total(4294967295, 90);
}

test "a span of days, and old days go" {
    const gpa = testing.allocator;
    var s: Stats = .{};
    defer s.deinit(gpa);
    try s.add(gpa, 99, "10", "");
    try s.add(gpa, 104, "10", "");
    try s.add(gpa, 106, "10", "");

    // 7 days back from day 106 are the days 100 to 106.
    try testing.expectEqual(1, s.total(106, 1).lines);
    try testing.expectEqual(2, s.total(106, 7).lines);
    try testing.expectEqual(3, s.total(106, 8).lines);
    try s.add(gpa, 50, "10", "");
    try testing.expectEqual(2, s.total(106, 1).lines);

    // Days older than 90 days are dropped.
    try s.add(gpa, 99 + keep_days, "10", "");
    try testing.expectEqual(104, s.days.items[0].day);
    try s.add(gpa, 500, "10", "");
    try testing.expectEqual(1, s.days.items.len);
}

//! Counts of what the user took from djehuty. Numbers only, never a command.
//! The shell counts for each line it runs. The daemon adds them up per day.
//! The numbers come from a socket and from a file, so they can be anything:
//! all sums stop at the biggest number instead of failing.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Where a suggestion came from. The names are the ones in the messages and in the file.
pub const Source = enum { history, reuse, next, spec, smart, menu, list, ai };
pub const sources = [_]Source{ .history, .reuse, .next, .spec, .smart, .menu, .list, .ai };

pub const Count = struct {
    /// Commands where grey text from this source was on screen.
    shown: u32 = 0,
    /// Commands where the user took some of it.
    took: u32 = 0,
    /// Letters the user took, so did not type.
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

    /// Letters the user did not type.
    pub fn taken(self: *const Day) u64 {
        var sum: u64 = 0;
        for (self.by) |count| sum +|= count.letters;
        return sum;
    }
};

/// Older days are dropped.
pub const keep_days = 90;
/// A longer command counts as this long. It keeps a wrong number from the socket small.
const max_letters = 10_000;

/// Today as a day number.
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

    /// One command was run. `letters_text` is how long it was.
    /// `counts_text` has one "name:shown:letters" per source, with commas between.
    pub fn add(self: *Stats, gpa: Allocator, day_now: u32, letters_text: []const u8, counts_text: []const u8) Allocator.Error!void {
        const letters = @min(std.fmt.parseInt(u32, letters_text, 10) catch return, max_letters);
        if (letters == 0) return;
        const day = try self.dayFor(gpa, day_now);
        day.lines +|= 1;
        day.letters +|= letters;
        // Letters that were taken and deleted again: never count more than the line has.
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
        // A clock that went back still counts into the newest day.
        if (days.items.len > 0 and days.items[days.items.len - 1].day >= day_now) return &days.items[days.items.len - 1];
        var old: usize = 0;
        while (old < days.items.len and days.items[old].day +| keep_days <= day_now) old += 1;
        days.replaceRangeAssumeCapacity(0, old, &.{});
        try days.append(gpa, .{ .day = day_now });
        return &days.items[days.items.len - 1];
    }

    /// All days of the last `span` days as one.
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

    /// Read the text of the file. A line that makes no sense is left out.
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

const std = @import("std");
const testing = std.testing;
const stats = @import("stats.zig");

test "what the user took is counted per day" {
    const gpa = testing.allocator;
    var s: stats.Stats = .{};
    defer s.deinit(gpa);

    // A line of 20 letters: 12 came from the history, the model was shown and not taken.
    try s.add(gpa, 100, "20", "history:1:12,ai:1:0");
    // The next line: a row of the list gave 5 letters.
    try s.add(gpa, 100, "10", "list:0:5");
    // A line with no help at all still counts as a line.
    try s.add(gpa, 100, "7", "");

    const day = s.total(100, 1);
    try testing.expectEqual(3, day.lines);
    try testing.expectEqual(37, day.letters);
    try testing.expectEqual(17, day.taken());
    const history = day.by[@backingInt(stats.Source.history)];
    try testing.expectEqual(stats.Count{ .shown = 1, .took = 1, .letters = 12 }, history);
    const ai = day.by[@backingInt(stats.Source.ai)];
    try testing.expectEqual(stats.Count{ .shown = 1, .took = 0, .letters = 0 }, ai);
    const list = day.by[@backingInt(stats.Source.list)];
    try testing.expectEqual(stats.Count{ .shown = 0, .took = 1, .letters = 5 }, list);
}

test "odd numbers from the shell do no harm" {
    const gpa = testing.allocator;
    var s: stats.Stats = .{};
    defer s.deinit(gpa);

    // More letters taken than the line has: the user deleted some again.
    try s.add(gpa, 100, "10", "history:1:8,next:1:8");
    try testing.expectEqual(10, s.total(100, 1).taken());
    // Not a number, an empty line, a source we do not know.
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
    var s: stats.Stats = .{};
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

    var back = try stats.Stats.parse(gpa, text);
    defer back.deinit(gpa);
    const again = try back.write(gpa);
    defer gpa.free(again);
    try testing.expectEqualStrings(text, again);

    // A broken file gives what can be read.
    var broken = try stats.Stats.parse(gpa, "not a day\n\n105\t2\t30\thistory:1:1:4\tfuture:9:9:9\n106\n");
    defer broken.deinit(gpa);
    try testing.expectEqual(1, broken.days.items.len);
    try testing.expectEqual(4, broken.total(105, 1).taken());
}

test "a file with huge numbers does no harm" {
    const gpa = testing.allocator;
    const huge = "\t4294967295\t18446744073709551615\thistory:4294967295:4294967295:18446744073709551615\n";
    var s = try stats.Stats.parse(gpa, "100" ++ huge ++ "101" ++ huge ++ "4294967295" ++ huge);
    defer s.deinit(gpa);
    // The sums stop at the biggest number. Nothing fails.
    const all = s.total(101, 90);
    try testing.expectEqual(std.math.maxInt(u32), all.lines);
    try testing.expectEqual(std.math.maxInt(u64), all.letters);
    try testing.expectEqual(std.math.maxInt(u64), all.taken());
    // The last day in the file is far away. Counting goes on in it.
    try s.add(gpa, 102, "10", "history:1:5");
    try testing.expectEqual(3, s.days.items.len);
    _ = s.total(4294967295, 90);
}

test "a span of days, and old days go" {
    const gpa = testing.allocator;
    var s: stats.Stats = .{};
    defer s.deinit(gpa);
    try s.add(gpa, 99, "10", "");
    try s.add(gpa, 104, "10", "");
    try s.add(gpa, 106, "10", "");

    // 7 days back from day 106 are the days 100 to 106.
    try testing.expectEqual(1, s.total(106, 1).lines);
    try testing.expectEqual(2, s.total(106, 7).lines);
    try testing.expectEqual(3, s.total(106, 8).lines);
    // A clock that went back counts into the newest day.
    try s.add(gpa, 50, "10", "");
    try testing.expectEqual(2, s.total(106, 1).lines);

    // After 90 days a day is dropped.
    try s.add(gpa, 99 + stats.keep_days, "10", "");
    try testing.expectEqual(104, s.days.items[0].day);
    try s.add(gpa, 500, "10", "");
    try testing.expectEqual(1, s.days.items.len);
}

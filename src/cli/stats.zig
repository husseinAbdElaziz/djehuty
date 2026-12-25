//! `djehuty stats`: how much djehuty typed for you. Numbers only.

const std = @import("std");
const Io = std.Io;

const stats = @import("../stats.zig");
const Ctx = @import("ctx.zig").Ctx;

/// How a source is called on screen.
fn label(source: stats.Source) []const u8 {
    return switch (source) {
        .history => "your history",
        .reuse => "old line, new word",
        .next => "next command",
        .spec => "sub-commands, flags",
        .smart => "sure guess",
        .menu => "only one fits",
        .list => "row of the list",
        .ai => "model",
    };
}

pub fn run(ctx: *const Ctx) !void {
    const span_text = ctx.action("7");
    const span = std.fmt.parseInt(u32, span_text, 10) catch 0;
    if (span == 0 or span > stats.keep_days) {
        return ctx.fail("'{s}' is not a number of days from 1 to {d}. Try: djehuty stats 30", .{ span_text, stats.keep_days });
    }

    const text = Io.Dir.cwd().readFileAlloc(ctx.io, ctx.paths.stats_file, ctx.arena, .limited(1 << 20)) catch "";
    var all = try stats.Stats.parse(ctx.arena, text);
    const sum = all.total(stats.today(ctx.io), span);
    if (sum.lines == 0) {
        try ctx.print("No numbers for the last {d} day{s} yet.\n", .{ span, if (span == 1) "" else "s" });
        try ctx.print("Commands are counted in terminals opened after the update.\n", .{});
        return;
    }

    const taken = sum.taken();
    try ctx.print("Last {d} day{s}\n\n", .{ span, if (span == 1) "" else "s" });
    try ctx.print("  commands you ran  {d:>8}\n", .{sum.lines});
    try ctx.print("  letters in them   {d:>8}\n", .{sum.letters});
    try ctx.print("  typed for you     {d:>8}  ({d}%)\n\n", .{ taken, @as(u128, taken) * 100 / @max(sum.letters, 1) });

    try ctx.print("  {s:<20} {s:>7} {s:>7} {s:>8}\n", .{ "from", "shown", "taken", "letters" });
    for (stats.sources, sum.by) |source, count| {
        if (count.shown == 0 and count.took == 0) continue;
        // The list is on screen for nearly every line. Only picked rows are counted.
        if (source == .list) {
            try ctx.print("  {s:<20} {s:>7} {d:>7} {d:>8}\n", .{ label(source), "-", count.took, count.letters });
        } else {
            try ctx.print("  {s:<20} {d:>7} {d:>7} {d:>8}\n", .{ label(source), count.shown, count.took, count.letters });
        }
    }
    try ctx.print("\n\"shown\" and \"taken\" count commands. Only numbers are stored: {s}\n", .{ctx.paths.stats_file});
}

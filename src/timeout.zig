//! Runs something with a time limit.

const std = @import("std");
const Io = std.Io;

pub const Error = error{ Timeout, Canceled, NotStarted };

/// Calls `func(args)` in its own task, and stops it after `ms`.
pub fn run(io: Io, ms: i64, comptime func: anytype, args: anytype) Error!@typeInfo(@TypeOf(func)).@"fn".return_type.? {
    const Outcome = union(enum) {
        done: @typeInfo(@TypeOf(func)).@"fn".return_type.?,
        timeout: Io.Cancelable!void,
    };
    var queue: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &queue);
    defer select.cancelDiscard();
    select.concurrent(.done, func, args) catch return error.NotStarted;
    // The timer needs its own task, because async can run it right here and block.
    select.concurrent(.timeout, Io.sleep, .{ io, .fromMilliseconds(ms), .awake }) catch return error.NotStarted;
    return switch (select.await() catch return error.Canceled) {
        .done => |result| result,
        .timeout => error.Timeout,
    };
}

fn quick() u8 {
    return 7;
}

test "a fast call does not wait for the timer on a busy machine" {
    // No spare threads, like a small CI machine under load.
    var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();

    const t0 = Io.Clock.awake.now(io);
    try std.testing.expectEqual(@as(u8, 7), try run(io, 3_000, quick, .{}));
    const ms = @divTrunc(t0.untilNow(io, .awake).toNanoseconds(), std.time.ns_per_ms);
    try std.testing.expect(ms < 1_000);
}

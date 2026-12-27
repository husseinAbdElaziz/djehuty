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

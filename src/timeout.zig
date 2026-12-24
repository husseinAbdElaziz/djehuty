//! Run something, but do not wait for it longer than a set time.

const std = @import("std");
const Io = std.Io;

pub const Error = error{ Timeout, Canceled, NotStarted };

/// Call `func(args)` in a second task and wait at most `ms` for the result.
/// When the time is up the task is stopped.
pub fn run(io: Io, ms: i64, comptime func: anytype, args: anytype) Error!@typeInfo(@TypeOf(func)).@"fn".return_type.? {
    const Outcome = union(enum) {
        done: @typeInfo(@TypeOf(func)).@"fn".return_type.?,
        timeout: Io.Cancelable!void,
    };
    var queue: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &queue);
    defer select.cancelDiscard();
    select.concurrent(.done, func, args) catch return error.NotStarted;
    select.async(.timeout, Io.sleep, .{ io, .fromMilliseconds(ms), .awake });
    return switch (select.await() catch return error.Canceled) {
        .done => |result| result,
        .timeout => error.Timeout,
    };
}

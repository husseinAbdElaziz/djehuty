const std = @import("std");
const Io = std.Io;
const timeout = @import("timeout.zig");

fn quick() u8 {
    return 7;
}

test "a fast call does not wait for the timer on a busy machine" {
    // No spare threads, like a small CI machine under load.
    var threaded: Io.Threaded = .init(std.testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();

    const t0 = Io.Clock.awake.now(io);
    try std.testing.expectEqual(@as(u8, 7), try timeout.run(io, 3_000, quick, .{}));
    const ms = @divTrunc(t0.untilNow(io, .awake).toNanoseconds(), std.time.ns_per_ms);
    try std.testing.expect(ms < 1_000);
}

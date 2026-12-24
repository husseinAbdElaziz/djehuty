const std = @import("std");
const testing = std.testing;
const sse = @import("sse.zig");
const Parser = sse.Parser;

test "one event split over many chunks" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);

    try p.feed(gpa, "event: content_block_delta\nda");
    try std.testing.expect(try p.next(gpa) == null);
    try p.feed(gpa, "ta: {\"a\":1}\n");
    try std.testing.expect(try p.next(gpa) == null);
    try p.feed(gpa, "\n");
    const ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("content_block_delta", ev.name);
    try std.testing.expectEqualStrings("{\"a\":1}", ev.data);
    try std.testing.expect(try p.next(gpa) == null);
}

test "many events, crlf, comments, multi-line data" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);

    try p.feed(gpa, ": ping\r\n\r\ndata: one\r\n\r\ndata: a\ndata: b\n\ndata:[DONE]\n\n");
    var ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("", ev.name);
    try std.testing.expectEqualStrings("one", ev.data);
    ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("a\nb", ev.data);
    ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("[DONE]", ev.data);
    try std.testing.expect(try p.next(gpa) == null);
}

test "event name does not leak into the next event" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);
    try p.feed(gpa, "event: error\ndata: x\n\ndata: y\n\n");
    var ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("error", ev.name);
    ev = (try p.next(gpa)).?;
    try std.testing.expectEqualStrings("", ev.name);
    try std.testing.expectEqualStrings("y", ev.data);
}

test "too large event is refused" {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);
    const chunk = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(chunk);
    @memset(chunk, 'x');
    var failed = false;
    for (0..8) |_| {
        p.feed(gpa, chunk) catch {
            failed = true;
            break;
        };
    }
    try std.testing.expect(failed);
}

test "fuzz sse" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var p: Parser = .{};
    defer p.deinit(gpa);
    var buf: [128]u8 = undefined;
    var rounds: usize = 0;
    while (!smith.eos() and rounds < 32) : (rounds += 1) {
        const n = smith.valueRangeAtMost(u8, 0, buf.len);
        smith.bytes(buf[0..n]);
        try p.feed(gpa, buf[0..n]);
        while (try p.next(gpa)) |_| {}
    }
}

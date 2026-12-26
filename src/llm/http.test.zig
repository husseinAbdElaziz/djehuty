const std = @import("std");
const errorText = @import("http.zig").errorText;

test "errorText" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "authentication_error: invalid x-api-key",
        errorText(arena, "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}"),
    );
    try std.testing.expectEqualStrings("nope", errorText(arena, "{\"error\":\"nope\"}"));
    try std.testing.expectEqualStrings("bad gateway", errorText(arena, " bad gateway\n"));
    try std.testing.expectEqualStrings("{\"x\":1}", errorText(arena, "{\"x\":1}"));
}

const Io = std.Io;
const http = @import("http.zig");

/// A small server for one test. Counts connections, and hangs up after `per_conn` answers.
const Server = struct {
    listener: Io.net.Server,
    per_conn: usize,
    conns: usize = 0,

    fn serve(self: *Server, io: Io) void {
        while (true) {
            const stream = self.listener.accept(io) catch return;
            defer stream.close(io);
            self.conns += 1;
            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var r = stream.reader(io, &rbuf);
            var w = stream.writer(io, &wbuf);
            for (0..self.per_conn) |_| answer(&r.interface, &w.interface) catch break;
        }
    }

    fn answer(r: *Io.Reader, w: *Io.Writer) !void {
        while (true) {
            const line = try r.takeDelimiterInclusive('\n');
            if (line.len == 2) break;
        }
        try r.discardAll("{}".len);
        const event = "data: [DONE]\n\n";
        try w.print("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ event.len, event });
        try w.flush();
    }
};

fn stopAtDone(_: void, event: @import("../sse.zig").Event) anyerror!bool {
    return std.mem.eql(u8, event.data, "[DONE]");
}

fn countConnections(per_conn: usize, requests: usize) !usize {
    const io = std.testing.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server: Server = .{ .listener = try addr.listen(io, .{}), .per_conn = per_conn };
    defer server.listener.deinit(io);
    var task = try io.concurrent(Server.serve, .{ &server, io });
    defer task.cancel(io);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/x", .{server.listener.socket.address.getPort()});
    var client: http.Client = .init(std.testing.allocator, io);
    defer client.inner.deinit();
    for (0..requests) |_| {
        var diag: @import("../llm.zig").Diag = .{};
        try http.postSse(&client, arena, "test", url, &.{}, "{}", &diag, {}, stopAtDone);
    }
    // Dropping a connection must not turn keep-alive off.
    try std.testing.expectEqual(@as(usize, 1), client.inner.connection_pool.free_size);
    return server.conns;
}

test "only one connection waits for the next request" {
    const io = std.testing.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/x", .{listener.socket.address.getPort()});
    var client: http.Client = .init(std.testing.allocator, io);
    defer client.inner.deinit();

    // Two requests at the same time, so two connections.
    var a = try client.inner.request(.POST, try std.Uri.parse(url), .{});
    var b = try client.inner.request(.POST, try std.Uri.parse(url), .{});
    a.deinit();
    b.deinit();
    try std.testing.expectEqual(@as(usize, 1), client.inner.connection_pool.free_len);
}

test "a connection is used again" {
    try std.testing.expectEqual(@as(usize, 1), try countConnections(100, 5));
}

test "a kept connection that the server closed is replaced" {
    try std.testing.expectEqual(@as(usize, 5), try countConnections(1, 5));
}

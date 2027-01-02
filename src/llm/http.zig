//! HTTP for the cloud providers: send a JSON body, read the answer as a stream of events.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const llm = @import("../llm.zig");
const sanitize = @import("../sanitize.zig");
const sse = @import("../sse.zig");

/// What a provider needs while it reads its stream.
pub const Stream = struct {
    gpa: Allocator,
    sink: llm.Sink,
    diag: *llm.Diag,
    /// Provider name, for error messages.
    name: []const u8,
    /// The server said the answer is complete. A lost connection never does.
    complete: bool = false,
    /// The token limit cut the answer.
    cut: bool = false,

    /// Half a command must never look like a whole one.
    pub fn checkEnd(self: *const Stream, whole: bool) error{ProviderFailed}!void {
        if (!self.complete) {
            self.diag.set("{s}: the answer stopped before its end. Try again.", .{self.name});
            return error.ProviderFailed;
        }
        if (self.cut and whole) {
            self.diag.set("{s}: the answer was too long and got cut. Ask for something smaller.", .{self.name});
            return error.ProviderFailed;
        }
    }
};

/// Build a JSON text. `write` gets the JSON writer first, then `args`.
pub fn jsonBody(arena: Allocator, comptime write: anytype, args: anytype) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    @call(.auto, write, .{&js} ++ args) catch return error.OutOfMemory;
    return out.written();
}

/// One chat message: {"role": ..., "content": ...}
pub fn writeMessage(js: *std.json.Stringify, role: []const u8, content: []const u8) !void {
    try js.beginObject();
    try js.objectField("role");
    try js.write(role);
    try js.objectField("content");
    try js.write(content);
    try js.endObject();
}

/// Read one stream event as JSON. Null for an event we don't know.
/// Free the result with deinit().
pub fn parseEvent(comptime T: type, gpa: Allocator, data: []const u8) Allocator.Error!?std.json.Parsed(T) {
    return std.json.parseFromSlice(T, gpa, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        // Without this a piece of the answer would go missing, and nobody would know.
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Pull a readable message out of a JSON error body.
fn errorText(arena: Allocator, body: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const short = sanitize.cut(trimmed, 300);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch return short;
    if (value != .object) return short;
    const err_value = value.object.get("error") orelse {
        if (value.object.get("message")) |m| if (m == .string) return m.string;
        return short;
    };
    switch (err_value) {
        .string => |s| return s,
        .object => |obj| {
            const msg = if (obj.get("message")) |m| (if (m == .string) m.string else "") else "";
            const kind = if (obj.get("type")) |t| (if (t == .string) t.string else "") else "";
            if (kind.len > 0 and msg.len > 0) {
                return std.fmt.allocPrint(arena, "{s}: {s}", .{ kind, msg }) catch msg;
            }
            if (msg.len > 0) return msg;
            return short;
        },
        else => return short,
    }
}

pub const Header = std.http.Header;

/// Keeps a connection open for the next request, to save a TLS handshake.
pub const Client = struct {
    inner: std.http.Client,
    /// When the last request ended, in seconds.
    used_at: std.atomic.Value(i64) = .init(0),

    /// Don't reuse a connection that was idle for longer than this.
    /// After sleep or a network change it can be dead, and nothing tells us.
    const keep_s = 20;

    /// We only keep the newest connection, because `used_at` is for one.
    pub fn init(gpa: Allocator, io: Io) Client {
        return .{ .inner = .{ .allocator = gpa, .io = io, .connection_pool = .{ .free_size = 1 } } };
    }

    fn now(self: *const Client) i64 {
        return Io.Clock.boot.now(self.inner.io).toSeconds();
    }

    /// Closes the idle connection. A cancel can't stop this half way.
    fn dropIdle(self: *Client) void {
        const io = self.inner.io;
        const pool = &self.inner.connection_pool;
        pool.mutex.lockUncancelable(io);
        defer pool.mutex.unlock(io);
        while (pool.free.popFirst()) |node| {
            const conn: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
            pool.free_len -= 1;
            conn.destroy(io);
        }
    }

    fn hasIdle(self: *Client) Io.Cancelable!bool {
        const pool = &self.inner.connection_pool;
        try pool.mutex.lock(self.inner.io);
        defer pool.mutex.unlock(self.inner.io);
        return pool.free_len > 0;
    }
};

/// Sends the request and waits for the start of the answer.
fn send(req: *std.http.Client.Request, body: []const u8) !std.http.Client.Response {
    // Don't reuse a connection that failed half way, the next request would get this answer.
    errdefer if (req.connection) |c| {
        c.closing = true;
    };
    req.transfer_encoding = .{ .content_length = body.len };
    var bw = try req.sendBodyUnflushed(&.{});
    try bw.writer.writeAll(body);
    try bw.end();
    try req.connection.?.flush();
    return req.receiveHead(&.{});
}

/// What went wrong on the connection. Zig only says WriteFailed or ReadFailed,
/// and WriteFailed would look like "the terminal closed our output".
fn realError(req: *const std.http.Client.Request, err: anyerror) anyerror {
    const conn = req.connection orelse return if (err == error.WriteFailed) error.SendFailed else err;
    return switch (err) {
        error.WriteFailed => conn.stream_writer.err orelse error.SendFailed,
        error.ReadFailed => conn.getReadError() orelse err,
        else => err,
    };
}

/// True when the server hung up before it answered.
/// Servers do that with idle connections.
fn hungUp(err: anyerror) bool {
    return switch (err) {
        error.HttpConnectionClosing,
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.SocketUnconnected,
        error.TlsConnectionTruncated,
        => true,
        else => false,
    };
}

/// Reads the rest of the stream, so we can use the connection again.
/// Doesn't wait forever for a server that never ends it.
fn readRest(io: Io, r: *Io.Reader) void {
    const Outcome = union(enum) {
        read: Io.Reader.ShortError!usize,
        timeout: Io.Cancelable!void,
    };
    var queue: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &queue);
    defer select.cancelDiscard();
    select.concurrent(.timeout, Io.sleep, .{ io, .fromMilliseconds(100), .awake }) catch return;
    select.concurrent(.read, Io.Reader.discardShort, .{ r, 4096 }) catch return;
    // Cancel is only reported once, so put it back.
    _ = select.await() catch io.recancel();
}

/// Sends a JSON body and reads the answer as an SSE stream.
/// `on_event` returns true to stop early.
pub fn postSse(
    client: *Client,
    arena: Allocator,
    label: []const u8,
    url: []const u8,
    headers: []const Header,
    body: []const u8,
    diag: *llm.Diag,
    ctx: anytype,
    comptime on_event: fn (@TypeOf(ctx), sse.Event) anyerror!bool,
) anyerror!void {
    const uri = std.Uri.parse(url) catch {
        diag.set("{s}: bad URL: {s}", .{ label, url });
        return error.ProviderFailed;
    };
    const options: std.http.Client.RequestOptions = .{
        .keep_alive = true,
        .redirect_behavior = .unhandled,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
            .user_agent = .{ .override = "djehuty" },
        },
        .extra_headers = headers,
    };
    if (client.now() - client.used_at.load(.monotonic) > Client.keep_s) client.dropIdle();
    const kept = try client.hasIdle();
    var req = try client.inner.request(.POST, uri, options);
    // Leaving early closes the connection, and that stops the request.
    defer req.deinit();

    var resp = send(&req, body) catch |err| again: {
        const real = realError(&req, err);
        if (!kept or !hungUp(real)) return real;
        // That was an old connection. Try once more on a new one.
        client.dropIdle();
        const fresh = try client.inner.request(.POST, uri, options);
        req.deinit();
        req = fresh;
        break :again send(&req, body) catch |again_err| return realError(&req, again_err);
    };
    const status = resp.head.status;
    diag.beat();

    const tbuf = try arena.alloc(u8, 256 * 1024);
    const r = resp.reader(tbuf);

    if (status.class() != .success) {
        var ebuf: [8192]u8 = undefined;
        const n = r.readSliceShort(&ebuf) catch 0;
        const text = errorText(arena, ebuf[0..n]);
        const code = @backingInt(status);
        const hint: []const u8 = switch (code) {
            401, 403 => " (check the API key)",
            404 => " (check the model name and base_url)",
            429 => " (rate limit or no credit)",
            else => "",
        };
        diag.set("{s}: HTTP {d}: {s}{s}", .{ label, code, text, hint });
        return error.ProviderFailed;
    }

    const gpa = client.inner.allocator;
    var parser: sse.Parser = .{};
    defer parser.deinit(gpa);
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return resp.bodyErr() orelse realError(&req, err),
            error.StreamTooLong => {
                diag.set("{s}: the server sent a line that is too long", .{label});
                return error.ProviderFailed;
            },
        };
        diag.beat();
        try parser.feed(gpa, line);
        while (try parser.next(gpa)) |event| {
            if (try on_event(ctx, event)) {
                readRest(client.inner.io, r);
                client.used_at.store(client.now(), .monotonic);
                return;
            }
        }
    }
}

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

fn stopAtDone(_: void, event: sse.Event) anyerror!bool {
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
    var client: Client = .init(std.testing.allocator, io);
    defer client.inner.deinit();
    for (0..requests) |_| {
        var diag: @import("../llm.zig").Diag = .{};
        try postSse(&client, arena, "test", url, &.{}, "{}", &diag, {}, stopAtDone);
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
    var client: Client = .init(std.testing.allocator, io);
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

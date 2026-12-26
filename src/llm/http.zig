//! The HTTP side shared by the cloud providers:
//! send a JSON body, read the answer as a stream of events.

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
    /// The server said that the answer ended. A lost connection does not say so.
    complete: bool = false,
    /// The answer ended at the token limit, not where the model wanted.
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

/// Read one stream event as JSON. Null for an event we do not know.
/// Free the result with deinit().
pub fn parseEvent(comptime T: type, gpa: Allocator, data: []const u8) ?std.json.Parsed(T) {
    return std.json.parseFromSlice(T, gpa, data, .{ .ignore_unknown_fields = true }) catch null;
}

/// Pull a readable message out of a JSON error body.
pub fn errorText(arena: Allocator, body: []const u8) []const u8 {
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

/// The HTTP client. It keeps a connection open for the next request: a new one costs a TLS handshake.
pub const Client = struct {
    inner: std.http.Client,
    /// When the last request ended, in seconds.
    used_at: std.atomic.Value(i64) = .init(0),

    /// A connection that was not used for this long is not used again.
    /// The laptop slept or the network changed: it can be dead, and nothing says so.
    const keep_s = 20;

    /// Only the newest connection waits for the next request.
    /// `used_at` is one time, so it can speak for one connection only.
    pub fn init(gpa: Allocator, io: Io) Client {
        return .{ .inner = .{ .allocator = gpa, .io = io, .connection_pool = .{ .free_size = 1 } } };
    }

    fn now(self: *const Client) i64 {
        return Io.Clock.boot.now(self.inner.io).toSeconds();
    }

    /// Close the connection that waits for the next request.
    /// A stop request cannot end this half way.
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

/// Send the request and wait for the start of the answer.
fn send(req: *std.http.Client.Request, body: []const u8) !std.http.Client.Response {
    // After a request that failed half way, the next one would get its answer.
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

/// True when the server hung up before it answered anything.
/// It does that with a connection that nobody used for some time.
fn hungUp(req: *const std.http.Client.Request, err: anyerror) bool {
    const conn = req.connection orelse return false;
    const real: anyerror = switch (err) {
        error.HttpConnectionClosing => return true,
        error.WriteFailed => conn.stream_writer.err orelse return false,
        error.ReadFailed => conn.getReadError() orelse return false,
        else => return false,
    };
    return real == error.ConnectionResetByPeer or real == error.BrokenPipe or real == error.SocketUnconnected;
}

/// Read what comes after the last event, so the connection can be used again.
/// A server that sends no end does not hold us up.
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
    // A stop request is given only once. Hand it back.
    _ = select.await() catch io.recancel();
}

/// POST a JSON body and read the answer as an SSE stream.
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
    // Leaving early closes the connection. That is how a request is stopped.
    defer req.deinit();

    var resp = send(&req, body) catch |err| again: {
        if (!kept or !hungUp(&req, err)) return err;
        // It was a connection from before. Try once more, on a new one.
        client.dropIdle();
        const fresh = try client.inner.request(.POST, uri, options);
        req.deinit();
        req = fresh;
        break :again try send(&req, body);
    };
    const status = resp.head.status;
    diag.alive.store(true, .release);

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
            error.ReadFailed => return resp.bodyErr() orelse err,
            error.StreamTooLong => {
                diag.set("{s}: the server sent a line that is too long", .{label});
                return error.ProviderFailed;
            },
        };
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

//! The HTTP side shared by the cloud providers:
//! send a JSON body, read the answer as a stream of events.

const std = @import("std");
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

/// POST a JSON body and read the answer as an SSE stream.
/// `on_event` returns true to stop early.
pub fn postSse(
    client: *std.http.Client,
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
    var req = try client.request(.POST, uri, .{
        .keep_alive = true,
        .redirect_behavior = .unhandled,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
            .user_agent = .{ .override = "djehuty" },
        },
        .extra_headers = headers,
    });
    // Leaving early closes the connection. That is how a request is stopped.
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = body.len };
    var bw = try req.sendBodyUnflushed(&.{});
    try bw.writer.writeAll(body);
    try bw.end();
    try req.connection.?.flush();

    var resp = try req.receiveHead(&.{});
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

    var parser: sse.Parser = .{};
    defer parser.deinit(client.allocator);
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return resp.bodyErr() orelse err,
            error.StreamTooLong => {
                diag.set("{s}: the server sent a line that is too long", .{label});
                return error.ProviderFailed;
            },
        };
        try parser.feed(client.allocator, line);
        while (try parser.next(client.allocator)) |event| {
            if (try on_event(ctx, event)) return;
        }
    }
}

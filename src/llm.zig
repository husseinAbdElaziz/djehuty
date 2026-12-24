//! One door to every model: Apple on-device, Anthropic, OpenAI and OpenAI-compatible servers.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

const config = @import("config.zig");
const redact = @import("redact.zig");
const keychain = @import("keychain.zig");
const sse = @import("sse.zig");
const sanitize = @import("sanitize.zig");
const apple = @import("apple.zig");
const anthropic = @import("anthropic.zig");
const openai = @import("openai.zig");

pub const Role = enum { user, assistant };

pub const Message = struct {
    role: Role,
    content: []const u8,
};

pub const Request = struct {
    system: []const u8 = "",
    messages: []const Message,
    /// Upper limit for the answer on local models.
    /// Cloud models that think before they answer get more room.
    max_tokens: u32 = 1024,
    /// Inline suggestion: use the fast model.
    fast: bool = false,
    /// Give up when the model has sent nothing after this long.
    start_timeout_ms: i64 = 60_000,
};

/// Receives the answer piece by piece.
pub const Sink = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, text: []const u8) anyerror!void,

    pub fn write(self: Sink, text: []const u8) anyerror!void {
        return self.func(self.ctx, text);
    }
};

/// A sink that keeps the whole answer in memory.
pub const Collector = struct {
    gpa: Allocator,
    list: std.ArrayList(u8) = .empty,
    limit: usize = 64 * 1024,

    pub fn deinit(self: *Collector) void {
        self.list.deinit(self.gpa);
    }

    pub fn sink(self: *Collector) Sink {
        return .{ .ctx = self, .func = write };
    }

    fn write(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        if (self.list.items.len + text.len > self.limit) return error.AnswerTooLong;
        try self.list.appendSlice(self.gpa, text);
    }
};

/// Human readable reason for a failure.
pub const Diag = struct {
    buf: [700]u8 = undefined,
    len: usize = 0,
    /// Set as soon as the model or the server answers anything.
    alive: std.atomic.Value(bool) = .init(false),

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&self.buf);
        w.print(fmt, args) catch {};
        // Server text ends up on the terminal. Take the escape codes out.
        const clean = sanitize.inPlace(self.buf[0..w.buffered().len]);
        for (clean) |*c| {
            if (c.* == '\n' or c.* == '\t') c.* = ' ';
        }
        self.len = clean.len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return if (self.len > 0) self.buf[0..self.len] else "unknown error";
    }
};

/// WriteFailed: the place where the answer goes was closed (`djehuty ask ... | head`).
pub const Error = error{ ProviderFailed, Canceled, OutOfMemory, WriteFailed };

pub const KeySource = enum { env, keychain, none };

/// Where the key for a provider comes from, without reading the Keychain item.
pub fn keySourceEnv(env: *const EnvMap, p: *const config.Provider) bool {
    if (p.api_key_env.len == 0) return false;
    const v = env.get(p.api_key_env) orelse return false;
    return v.len > 0;
}

/// A key goes into an HTTP header. A space or a line break inside it is never right.
pub fn keyLooksValid(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        if (c < 0x21 or c == 0x7f) return false;
    }
    return true;
}

/// Find the API key: environment first, then the Keychain. Caller frees.
/// A broken key (with a line break in it) counts as no key.
pub fn resolveKey(gpa: Allocator, env: *const EnvMap, p: *const config.Provider) Allocator.Error!?[]u8 {
    if (p.api_key_env.len > 0) {
        if (env.get(p.api_key_env)) |v| {
            const t = std.mem.trim(u8, v, " \t\r\n");
            if (t.len > 0) return if (keyLooksValid(t)) try gpa.dupe(u8, t) else null;
        }
    }
    const from_keychain = keychain.get(gpa, p.name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.KeychainFailed => return null,
    };
    if (from_keychain) |k| {
        defer gpa.free(k);
        const t = std.mem.trim(u8, k, " \t\r\n");
        if (!keyLooksValid(t)) return null;
        return try gpa.dupe(u8, t);
    }
    return null;
}

pub const Engine = struct {
    gpa: Allocator,
    io: Io,
    env: *const EnvMap,
    cfg: *const config.Config,
    http: std.http.Client,
    apple_helper: apple.Helper,

    /// The engine must stay at one address after `init`.
    pub fn init(gpa: Allocator, io: Io, env: *const EnvMap, cfg: *const config.Config) Engine {
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .cfg = cfg,
            .http = .{ .allocator = gpa, .io = io },
            .apple_helper = .{ .gpa = gpa, .io = io, .env = env },
        };
    }

    pub fn deinit(self: *Engine) void {
        self.apple_helper.deinit();
        self.http.deinit();
    }

    /// Ask the model. The answer goes to `sink` as it arrives.
    /// On error.ProviderFailed, `diag` says why.
    pub fn generate(
        self: *Engine,
        p: *const config.Provider,
        req_in: Request,
        sink: Sink,
        diag: *Diag,
    ) Error!void {
        const Outcome = union(enum) {
            done: Error!void,
            timeout: Io.Cancelable!void,
        };
        var queue: [2]Outcome = undefined;
        var select: Io.Select(Outcome) = .init(self.io, &queue);
        defer select.cancelDiscard();

        var live: LiveSink = .{ .inner = sink, .diag = diag };
        select.concurrent(.done, run, .{ self, p, req_in, live.sink(), diag }) catch {
            // No second task possible: run it here, without a time limit.
            return run(self, p, req_in, live.sink(), diag);
        };
        select.async(.timeout, Io.sleep, .{ self.io, .fromMilliseconds(req_in.start_timeout_ms), .awake });

        while (true) {
            const first = select.await() catch return error.Canceled;
            switch (first) {
                .done => |res| return res,
                .timeout => {
                    // It started to answer in time. Let it finish.
                    if (diag.alive.load(.acquire)) continue;
                    diag.set("{s}: {s}", .{ p.name, explain(error.Timeout, p) });
                    return error.ProviderFailed;
                },
            }
        }
    }

    fn run(
        self: *Engine,
        p: *const config.Provider,
        req_in: Request,
        sink: Sink,
        diag: *Diag,
    ) Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const req = try prepare(arena, self.cfg, p, req_in);

        const result = switch (p.kind) {
            .apple => self.apple_helper.generate(arena, req, sink, diag),
            .anthropic => anthropic.generate(self, arena, p, req, sink, diag),
            .openai => openai.generate(self, arena, p, req, sink, diag),
        };
        result catch |err| switch (err) {
            error.ProviderFailed => return error.ProviderFailed,
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => return error.WriteFailed,
            else => {
                diag.set("{s}: {s}", .{ p.name, explain(err, p) });
                return error.ProviderFailed;
            },
        };
    }
};

/// Notes that the model is answering, then passes the text on.
const LiveSink = struct {
    inner: Sink,
    diag: *Diag,

    fn sink(self: *LiveSink) Sink {
        return .{ .ctx = self, .func = write };
    }

    fn write(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *LiveSink = @ptrCast(@alignCast(ctx));
        self.diag.alive.store(true, .release);
        return self.inner.write(text);
    }
};

/// The request as it will be sent. For a cloud provider, secrets are hidden first.
pub fn prepare(
    arena: Allocator,
    cfg: *const config.Config,
    p: *const config.Provider,
    req_in: Request,
) Allocator.Error!Request {
    if (p.isLocal() or !cfg.redact) return req_in;
    var req = req_in;
    req.system = try redact.redact(arena, req_in.system);
    const msgs = try arena.alloc(Message, req_in.messages.len);
    for (req_in.messages, msgs) |m, *out| {
        out.* = .{ .role = m.role, .content = try redact.redact(arena, m.content) };
    }
    req.messages = msgs;
    return req;
}

fn explain(err: anyerror, p: *const config.Provider) []const u8 {
    return switch (err) {
        error.ConnectionRefused => if (p.isLocal())
            "can not connect. Is the local model server running?"
        else
            "connection refused",
        error.UnknownHostName, error.NameServerFailure, error.TemporaryNameServerFailure => "can not find the server. Check your network.",
        error.NetworkUnreachable, error.HostUnreachable => "network is not reachable",
        error.ConnectionResetByPeer, error.EndOfStream, error.HttpConnectionClosing => "the server closed the connection",
        error.Timeout, error.ConnectionTimedOut => "the server did not answer in time",
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => "secure connection (TLS) failed",
        error.AnswerTooLong => "the answer was too long",
        error.BrokenPipe => "output was closed",
        else => @errorName(err),
    };
}

/// Pull a readable message out of a JSON error body.
pub fn errorText(arena: Allocator, body: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const short = trimmed[0..@min(trimmed.len, 300)];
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
    engine: *Engine,
    arena: Allocator,
    label: []const u8,
    url: []const u8,
    headers: []const Header,
    body: []const u8,
    diag: *Diag,
    ctx: anytype,
    comptime on_event: fn (@TypeOf(ctx), sse.Event) anyerror!bool,
) anyerror!void {
    const uri = std.Uri.parse(url) catch {
        diag.set("{s}: bad URL: {s}", .{ label, url });
        return error.ProviderFailed;
    };
    var req = try engine.http.request(.POST, uri, .{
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
    defer parser.deinit(engine.gpa);
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return resp.bodyErr() orelse err,
            error.StreamTooLong => {
                diag.set("{s}: the server sent a line that is too long", .{label});
                return error.ProviderFailed;
            },
        };
        try parser.feed(engine.gpa, line);
        while (try parser.next(engine.gpa)) |event| {
            if (try on_event(ctx, event)) return;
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

test "secrets are hidden for cloud providers only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const req: Request = .{
        .system = "sys",
        .messages = &.{
            .{ .role = .user, .content = "why does DB_PASSWORD=hunter2 ./run fail" },
            .{ .role = .assistant, .content = "ok" },
        },
    };
    const cloud: config.Provider = .{ .name = "anthropic", .kind = .anthropic, .base_url = config.anthropic_url };
    const local: config.Provider = .{ .name = "lm", .kind = .openai, .base_url = "http://localhost:1234/v1" };
    const on_device: config.Provider = .{ .name = "apple", .kind = .apple };
    var cfg: config.Config = .{};

    const sent = try prepare(arena, &cfg, &cloud, req);
    try std.testing.expectEqualStrings("why does DB_PASSWORD=[REDACTED] ./run fail", sent.messages[0].content);
    try std.testing.expectEqual(Role.assistant, sent.messages[1].role);

    try std.testing.expectEqualStrings(req.messages[0].content, (try prepare(arena, &cfg, &local, req)).messages[0].content);
    try std.testing.expectEqualStrings(req.messages[0].content, (try prepare(arena, &cfg, &on_device, req)).messages[0].content);

    cfg.redact = false;
    try std.testing.expectEqualStrings(req.messages[0].content, (try prepare(arena, &cfg, &cloud, req)).messages[0].content);
}

test "collector has a limit" {
    var c: Collector = .{ .gpa = std.testing.allocator, .limit = 8 };
    defer c.deinit();
    const s = c.sink();
    try s.write("12345");
    try std.testing.expectError(error.AnswerTooLong, s.write("6789"));
    try std.testing.expectEqualStrings("12345", c.list.items);
}

test "a key with a line break is not a key" {
    try std.testing.expect(keyLooksValid("sk-ant-abc123"));
    try std.testing.expect(!keyLooksValid("abc\nX-Injected: yes"));
    try std.testing.expect(!keyLooksValid("abc\r\nX: y"));
    try std.testing.expect(!keyLooksValid("two words"));
    try std.testing.expect(!keyLooksValid(""));
}

test "diag removes escape codes" {
    var d: Diag = .{};
    d.set("bad \x1b]0;x\x07\x1b[2A{s}", .{"end\nline"});
    try std.testing.expectEqualStrings("bad ]0;x[2Aend line", d.message());
}

test "diag truncates long text" {
    var d: Diag = .{};
    var long: [2000]u8 = undefined;
    @memset(&long, 'x');
    d.set("{s}", .{long[0..]});
    try std.testing.expect(d.message().len <= 700);
}

test {
    _ = apple;
    _ = anthropic;
    _ = openai;
}

//! Talks to every model: Apple on-device, Anthropic, OpenAI, OpenAI-compatible servers
//! and programs on this machine like `claude -p`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

const config = @import("config.zig");
const redact = @import("redact.zig");
const platform = @import("platform.zig");
const sanitize = @import("sanitize.zig");
const TestDir = @import("test_dir.zig").TestDir;
const apple = @import("llm/apple.zig");
const http = @import("llm/http.zig");
const anthropic = @import("llm/anthropic.zig");
const openai = @import("llm/openai.zig");
const cli = @import("llm/cli.zig");
const key = @import("llm/key.zig");

pub const keySourceEnv = key.keySourceEnv;
pub const keyLooksValid = key.keyLooksValid;
pub const plainHttpHint = key.plainHttpHint;
pub const keyHint = key.keyHint;
pub const resolveKey = key.resolveKey;
pub const passSignalsOn = cli.passSignalsOn;

/// Shown when a command needs AI and it's off.
pub const no_model = "no AI model is set up. Pick one with: djehuty init";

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
    /// True when half an answer is useless, like half a command.
    whole: bool = false,
    /// Use the fast model, for inline suggestions.
    fast: bool = false,
    /// Give up when the model has sent nothing after this long.
    start_timeout_ms: i64 = 60_000,
    /// Give up when an answer that started goes silent for this long.
    /// Long, because a model can think for a while without sending anything.
    idle_timeout_ms: i64 = 300_000,

    pub fn modelOf(self: Request, p: *const config.Provider) []const u8 {
        return if (self.fast) p.suggestModel() else p.model;
    }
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

/// Why a request failed, as text for the user.
pub const Diag = struct {
    buf: [700]u8 = undefined,
    len: usize = 0,
    /// Goes up each time the model or the server sends something.
    beats: std.atomic.Value(u32) = .init(0),

    pub fn beat(self: *Diag) void {
        _ = self.beats.fetchAdd(1, .monotonic);
    }

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&self.buf);
        w.print(fmt, args) catch {};
        // This ends up on the terminal, so remove escape codes.
        self.len = sanitize.oneLine(self.buf[0..w.buffered().len]).len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return if (self.len > 0) self.buf[0..self.len] else "unknown error";
    }
};

/// WriteFailed: the output was closed, like in `djehuty ask ... | head`.
/// A network error never has this name, see `http.realError`.
pub const Error = error{ ProviderFailed, Canceled, OutOfMemory, WriteFailed };

pub const Engine = struct {
    gpa: Allocator,
    io: Io,
    env: *const EnvMap,
    cfg: *const config.Config,
    http: http.Client,
    apple_helper: apple.Helper,

    /// Don't move the engine after `init`.
    pub fn init(gpa: Allocator, io: Io, env: *const EnvMap, cfg: *const config.Config) Engine {
        return .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .cfg = cfg,
            .http = .init(gpa, io),
            .apple_helper = .{ .gpa = gpa, .io = io, .env = env },
        };
    }

    pub fn deinit(self: *Engine) void {
        self.apple_helper.deinit();
        self.http.inner.deinit();
    }

    /// The answer goes to `sink` as it arrives.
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
            // We can't start a second task, so run it here without a time limit.
            return run(self, p, req_in, live.sink(), diag);
        };
        // The timer needs its own task, because async can run it right here and block.
        // Without a timer, go on without a time limit.
        select.concurrent(.timeout, Io.sleep, .{ self.io, .fromMilliseconds(req_in.start_timeout_ms), .awake }) catch {};

        var seen: u32 = 0;
        while (true) {
            const first = select.await() catch return error.Canceled;
            switch (first) {
                .done => |res| return res,
                .timeout => {
                    const beats = diag.beats.load(.monotonic);
                    if (beats != seen) {
                        // It's answering, so let it go on. Look again later, it can go silent half way.
                        seen = beats;
                        select.concurrent(.timeout, Io.sleep, .{ self.io, .fromMilliseconds(req_in.idle_timeout_ms), .awake }) catch {};
                        continue;
                    }
                    // Stop the request first, or it can write its own reason over ours.
                    select.cancelDiscard();
                    diag.set("{s}: {s}", .{ p.name, if (seen == 0) explain(error.Timeout, p) else "the answer stopped half way. Try again." });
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
            .cli => cli.generate(self, arena, p, req, sink, diag),
            .none => {
                diag.set("{s}", .{no_model});
                return error.ProviderFailed;
            },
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
        self.diag.beat();
        return self.inner.write(text);
    }
};

pub fn hidesSecrets(cfg: *const config.Config, p: *const config.Provider) bool {
    return cfg.redact and !p.seesSecrets();
}

/// The request as we send it. Hides secrets, but not for the Apple model.
fn prepare(
    arena: Allocator,
    cfg: *const config.Config,
    p: *const config.Provider,
    req_in: Request,
) Allocator.Error!Request {
    const hide = hidesSecrets(cfg, p);
    var req = req_in;
    req.system = try sendable(arena, req_in.system, hide);
    const msgs = try arena.alloc(Message, req_in.messages.len);
    for (req_in.messages, msgs) |m, *out| {
        out.* = .{ .role = m.role, .content = try sendable(arena, m.content, hide) };
    }
    req.messages = msgs;
    return req;
}

/// One text of the request. A byte that isn't UTF-8 would turn the JSON text
/// into a list of numbers, and the server refuses that.
fn sendable(arena: Allocator, text: []const u8, hide: bool) Allocator.Error![]const u8 {
    const t = if (hide) try redact.redact(arena, text) else text;
    if (std.unicode.utf8ValidateSlice(t)) return t;
    return sanitize.inPlace(try arena.dupe(u8, t));
}

fn explain(err: anyerror, p: *const config.Provider) []const u8 {
    return switch (err) {
        error.ConnectionRefused => if (p.isLocal())
            "can't connect. Is the local model server running?"
        else
            "connection refused",
        error.UnknownHostName, error.NameServerFailure, error.TemporaryNameServerFailure => "can't find the server. Check your network.",
        error.NetworkUnreachable, error.HostUnreachable => "the network isn't reachable",
        error.ConnectionResetByPeer,
        error.EndOfStream,
        error.HttpConnectionClosing,
        error.HttpChunkTruncated,
        error.TlsConnectionTruncated,
        error.SocketUnconnected,
        => "the server closed the connection",
        error.Timeout, error.ConnectionTimedOut => "the server didn't answer in time",
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => "secure connection (TLS) failed",
        error.AnswerTooLong => "the answer was too long",
        error.KeychainFailed => "can't read the API key from the Keychain. Unlock it and try again.",
        error.BrokenPipe => "output was closed",
        else => @errorName(err),
    };
}

test "secrets are hidden, but not for the Apple model" {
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
    const program: config.Provider = .{ .name = "claude", .kind = .cli, .command = "claude -p" };
    var cfg: config.Config = .{};

    const sent = try prepare(arena, &cfg, &cloud, req);
    try std.testing.expectEqualStrings("why does DB_PASSWORD=[REDACTED] ./run fail", sent.messages[0].content);
    try std.testing.expectEqual(Role.assistant, sent.messages[1].role);
    // A program can send the text anywhere, so treat it like a cloud.
    try std.testing.expectEqualStrings(sent.messages[0].content, (try prepare(arena, &cfg, &program, req)).messages[0].content);

    // A local server is just a port, and we don't know who listens there.
    try std.testing.expectEqualStrings(sent.messages[0].content, (try prepare(arena, &cfg, &local, req)).messages[0].content);
    try std.testing.expectEqualStrings(req.messages[0].content, (try prepare(arena, &cfg, &on_device, req)).messages[0].content);

    cfg.redact = false;
    try std.testing.expectEqualStrings(req.messages[0].content, (try prepare(arena, &cfg, &cloud, req)).messages[0].content);

    // Output of a program can have any bytes, like a file name in Latin-1.
    const odd: Request = .{ .system = "s\xff", .messages = &.{.{ .role = .user, .content = "caf\xe9 DB_PASSWORD=hunter2" }} };
    for ([_]bool{ true, false }) |hide| {
        cfg.redact = hide;
        const clean = try prepare(arena, &cfg, &cloud, odd);
        try std.testing.expectEqualStrings("s", clean.system);
        try std.testing.expectEqualStrings(if (hide) "caf DB_PASSWORD=[REDACTED]" else "caf DB_PASSWORD=hunter2", clean.messages[0].content);
    }
}

test "a model that goes silent half way is stopped" {
    if (platform.is_windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: EnvMap = .init(gpa);
    defer env.deinit();
    const cfg: config.Config = .{};
    var engine: Engine = .init(gpa, io, &env, &cfg);
    defer engine.deinit();
    var dir = try TestDir.init();
    defer dir.deinit();
    const pid_file = try dir.path("pid");
    // Two programs, so stopping only the shell would leave one running.
    const command = try std.fmt.allocPrint(dir.arena.allocator(), "echo hi; sleep 30 & echo $! > '{s}'; wait", .{pid_file});
    const p: config.Provider = .{ .name = "slow", .kind = .cli, .command = command };
    var answer: Collector = .{ .gpa = gpa };
    defer answer.deinit();
    var diag: Diag = .{};

    const t0 = Io.Clock.awake.now(io);
    const req: Request = .{ .messages = &.{.{ .role = .user, .content = "x" }}, .start_timeout_ms = 300, .idle_timeout_ms = 300 };
    try std.testing.expectError(error.ProviderFailed, engine.generate(&p, req, answer.sink(), &diag));
    try std.testing.expect(t0.untilNow(io, .awake).toSeconds() < 10);
    try std.testing.expectEqualStrings("hi\n", answer.list.items);
    try std.testing.expectEqualStrings("slow: the answer stopped half way. Try again.", diag.message());

    // The program that the shell started is gone too.
    const text = try Io.Dir.cwd().readFileAlloc(io, pid_file, dir.arena.allocator(), .limited(32));
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \n"), 10);
    var gone = false;
    for (0..60) |_| {
        // Signal 0 only asks if the process is there.
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch {
            gone = true;
            break;
        };
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try std.testing.expect(gone);
}

test "collector has a limit" {
    var c: Collector = .{ .gpa = std.testing.allocator, .limit = 8 };
    defer c.deinit();
    const s = c.sink();
    try s.write("12345");
    try std.testing.expectError(error.AnswerTooLong, s.write("6789"));
    try std.testing.expectEqualStrings("12345", c.list.items);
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

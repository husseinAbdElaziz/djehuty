//! Talks to every model: Apple on-device, Anthropic, OpenAI, OpenAI-compatible servers
//! and programs on this machine like `claude -p`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

const config = @import("config.zig");
const redact = @import("redact.zig");
const keychain = @import("keychain.zig");
const platform = @import("platform.zig");
const sanitize = @import("sanitize.zig");
const Shell = @import("shell.zig").Shell;
const apple = @import("llm/apple.zig");
const http = @import("llm/http.zig");
const anthropic = @import("llm/anthropic.zig");
const openai = @import("llm/openai.zig");
const cli = @import("llm/cli.zig");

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
    /// Set as soon as the model or the server answers anything.
    alive: std.atomic.Value(bool) = .init(false),

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&self.buf);
        w.print(fmt, args) catch {};
        // This ends up on the terminal, so remove escape codes.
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

/// WriteFailed: the output was closed, like in `djehuty ask ... | head`.
pub const Error = error{ ProviderFailed, Canceled, OutOfMemory, WriteFailed };

pub fn keySourceEnv(env: *const EnvMap, p: *const config.Provider) bool {
    if (p.api_key_env.len == 0 or !p.maySendKey()) return false;
    const v = env.get(p.api_key_env) orelse return false;
    return v.len > 0;
}

/// The key goes into an HTTP header, so no spaces or line breaks.
pub fn keyLooksValid(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        if (c < 0x21 or c == 0x7f) return false;
    }
    return true;
}

/// Shown when we don't send the key, because the provider uses plain http.
pub fn plainHttpHint(arena: Allocator, provider: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "a stored key isn't sent over plain http. To send one: djehuty config set providers.{s}.api_key_env MY_API_KEY",
        .{provider},
    );
}

/// Shown when there's no key for a provider. `shell` is for the name of the start file.
pub fn keyHint(arena: Allocator, shell: Shell, provider: []const u8, env_name: []const u8) Allocator.Error![]const u8 {
    if (platform.is_mac) return std.fmt.allocPrint(arena, "Run: djehuty key set {s}", .{provider});
    if (platform.is_windows) return std.fmt.allocPrint(
        arena,
        "Add this line to $PROFILE and open a new terminal: $env:{s} = '<your key>'",
        .{if (env_name.len > 0) env_name else "MY_API_KEY"},
    );
    if (env_name.len > 0) {
        return std.fmt.allocPrint(arena, "Set it in your shell: export {s}=<your key>   (put the line in {s} to keep it)", .{ env_name, shell.envFile() });
    }
    // There's no variable name in the config yet, so ask for that first.
    return std.fmt.allocPrint(
        arena,
        "Run: djehuty config set providers.{s}.api_key_env MY_API_KEY   then: export MY_API_KEY=<your key>",
        .{provider},
    );
}

/// Environment first, then the Keychain. Caller frees.
/// A broken key (with a line break in it) counts as no key.
pub fn resolveKey(gpa: Allocator, env: *const EnvMap, p: *const config.Provider) Allocator.Error!?[]u8 {
    if (!p.maySendKey()) return null;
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

        while (true) {
            const first = select.await() catch return error.Canceled;
            switch (first) {
                .done => |res| return res,
                .timeout => {
                    // It started to answer in time. Let it finish.
                    if (diag.alive.load(.acquire)) continue;
                    // Stop the request first, or it can write its own reason over ours.
                    select.cancelDiscard();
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
        self.diag.alive.store(true, .release);
        return self.inner.write(text);
    }
};

pub fn hidesSecrets(cfg: *const config.Config, p: *const config.Provider) bool {
    return cfg.redact and !p.seesSecrets();
}

/// The request as we send it. Hides secrets, but not for the Apple model.
pub fn prepare(
    arena: Allocator,
    cfg: *const config.Config,
    p: *const config.Provider,
    req_in: Request,
) Allocator.Error!Request {
    if (!hidesSecrets(cfg, p)) return req_in;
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
            "can't connect. Is the local model server running?"
        else
            "connection refused",
        error.UnknownHostName, error.NameServerFailure, error.TemporaryNameServerFailure => "can't find the server. Check your network.",
        error.NetworkUnreachable, error.HostUnreachable => "the network isn't reachable",
        error.ConnectionResetByPeer, error.EndOfStream, error.HttpConnectionClosing => "the server closed the connection",
        error.Timeout, error.ConnectionTimedOut => "the server didn't answer in time",
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => "secure connection (TLS) failed",
        error.AnswerTooLong => "the answer was too long",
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
}

test "a stored key is not sent over plain http" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("OPENAI_API_KEY", "sk-real-key");

    // The built-in openai entry, with only its base_url changed to a local port.
    var p: config.Provider = .{ .name = "djehuty-test-no-such-provider", .kind = .openai, .base_url = "http://localhost:1234/v1", .api_key_env = "OPENAI_API_KEY" };
    try std.testing.expect(try resolveKey(gpa, &env, &p) == null);
    try std.testing.expect(!keySourceEnv(&env, &p));

    // The config names the variable, so the user asked for it.
    p.key_env_in_file = true;
    const key = (try resolveKey(gpa, &env, &p)).?;
    defer gpa.free(key);
    try std.testing.expectEqualStrings("sk-real-key", key);

    // https is always fine.
    p.key_env_in_file = false;
    p.base_url = "https://api.openai.com/v1";
    const sent = (try resolveKey(gpa, &env, &p)).?;
    defer gpa.free(sent);
    try std.testing.expectEqualStrings("sk-real-key", sent);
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

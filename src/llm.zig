//! One door to every model: Apple on-device, Anthropic, OpenAI, OpenAI-compatible servers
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

/// What a user reads when AI is off and a command needs it.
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
    /// The answer is of no use when the token limit cuts it. A command is like that.
    whole: bool = false,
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

/// Where the key for a provider comes from, without reading the Keychain item.
pub fn keySourceEnv(env: *const EnvMap, p: *const config.Provider) bool {
    if (p.api_key_env.len == 0 or !p.maySendKey()) return false;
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

/// What to tell a user whose key is held back, because the provider is on plain http.
pub fn plainHttpHint(arena: Allocator, provider: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "a stored key is not sent over plain http. To send one: djehuty config set providers.{s}.api_key_env MY_API_KEY",
        .{provider},
    );
}

/// What to tell a user who has no key for a provider.
/// A Mac keeps the key in the Keychain. Linux has none: the key comes from the environment.
/// The hint names the start file of `shell`.
pub fn keyHint(arena: Allocator, shell: Shell, provider: []const u8, env_name: []const u8) Allocator.Error![]const u8 {
    if (platform.is_mac) return std.fmt.allocPrint(arena, "Run: djehuty key set {s}", .{provider});
    if (env_name.len > 0) {
        return std.fmt.allocPrint(arena, "Set it in your shell: export {s}=<your key>   (put the line in {s} to keep it)", .{ env_name, shell.envFile() });
    }
    // No variable name yet: the provider needs one first.
    return std.fmt.allocPrint(
        arena,
        "Run: djehuty config set providers.{s}.api_key_env MY_API_KEY   then: export MY_API_KEY=<your key>",
        .{provider},
    );
}

/// Find the API key: environment first, then the Keychain. Caller frees.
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

    /// The engine must stay at one address after `init`.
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
        // The timer needs its own task. With async it can run right here and block.
        // No timer possible: go on without a time limit.
        select.concurrent(.timeout, Io.sleep, .{ self.io, .fromMilliseconds(req_in.start_timeout_ms), .awake }) catch {};

        while (true) {
            const first = select.await() catch return error.Canceled;
            switch (first) {
                .done => |res| return res,
                .timeout => {
                    // It started to answer in time. Let it finish.
                    if (diag.alive.load(.acquire)) continue;
                    // Stop the request first, so it can not write its own reason over ours.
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

/// True when secrets are hidden in what this provider gets.
pub fn hidesSecrets(cfg: *const config.Config, p: *const config.Provider) bool {
    return cfg.redact and !p.seesSecrets();
}

/// The request as it will be sent. Secrets are hidden first, but not for the Apple model.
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

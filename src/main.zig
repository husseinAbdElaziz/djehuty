//! djehuty command line.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;

const build_options = @import("build_options");
const apple = @import("apple.zig");
const client = @import("client.zig");
const config = @import("config.zig");
const daemon = @import("daemon.zig");
const keychain = @import("keychain.zig");
const llm = @import("llm.zig");
const Paths = @import("paths.zig").Paths;
const prompt = @import("prompt.zig");
const sanitize = @import("sanitize.zig");
const wire = @import("wire.zig");

const zsh_script = @embedFile("djehuty.zsh");

const help_text =
    \\djehuty - AI help in your terminal. Private by default.
    \\
    \\Usage:
    \\  djehuty init               Set up djehuty (3 questions)
    \\  djehuty ask <question>     Ask a question
    \\  djehuty cmd <request>      Turn plain English into a command (in the shell: Ctrl-G)
    \\  djehuty explain            Explain why the last command failed
    \\  djehuty chat               Chat in the terminal
    \\  djehuty config <action>    show | get <key> | set <key> <value> | path
    \\  djehuty key <action>       set <provider> | delete <provider> | status
    \\  djehuty daemon <action>    start | stop | restart | status
    \\  djehuty doctor             Check the setup. Shows what leaves this machine.
    \\  djehuty version
    \\
    \\In the shell:
    \\  Right arrow or End   accept the grey suggestion
    \\  Alt-F                accept one word
    \\  Ctrl-G               turn the line you typed into a command
    \\
;

/// The error was already shown to the user.
const Reported = error{Reported};

const Ctx = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const EnvMap,
    paths: Paths,
    out: *Io.Writer,
    err: *Io.Writer,
    in: *Io.Reader,
    /// Arguments after the command name.
    args: []const []const u8,

    fn fail(self: *const Ctx, comptime fmt: []const u8, args: anytype) Reported {
        self.out.flush() catch {};
        // The text may come from a model or a server: no escape codes on the terminal.
        if (std.fmt.allocPrint(self.arena, "djehuty: " ++ fmt ++ "\n", args)) |text| {
            self.err.writeAll(sanitize.inPlace(text)) catch {};
        } else |_| {}
        self.err.flush() catch {};
        return error.Reported;
    }

    fn print(self: *const Ctx, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(fmt, args);
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    var out_buf: [8192]u8 = undefined;
    // Streaming, so ">> file" adds at the end and does not write over the start.
    var out_writer: Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    var err_buf: [2048]u8 = undefined;
    var err_writer: Io.File.Writer = .initStreaming(.stderr(), io, &err_buf);
    const in_buf = try arena.alloc(u8, 64 * 1024);
    var in_reader = Io.File.stdin().reader(io, in_buf);

    const raw_args = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, raw_args.len);
    for (raw_args, args) |a, *dst| dst.* = a;

    var ctx: Ctx = .{
        .gpa = init.gpa,
        .arena = arena,
        .io = io,
        .env = init.environ_map,
        .paths = try Paths.init(arena, init.environ_map),
        .out = &out_writer.interface,
        .err = &err_writer.interface,
        .in = &in_reader.interface,
        .args = if (args.len > 2) args[2..] else &.{},
    };

    const command = if (args.len > 1) args[1] else "help";
    const code: u8 = if (dispatch(&ctx, command)) 0 else |err| switch (err) {
        error.Reported => 1,
        // The reader went away (for example: `djehuty ask ... | head`).
        error.WriteFailed, error.BrokenPipe => 0,
        error.Canceled => 130,
        else => blk: {
            ctx.err.print("djehuty: {s}\n", .{@errorName(err)}) catch {};
            break :blk 1;
        },
    };
    ctx.out.flush() catch {};
    ctx.err.flush() catch {};
    return code;
}

fn dispatch(ctx: *Ctx, command: []const u8) anyerror!void {
    const eql = std.mem.eql;
    if (eql(u8, command, "help") or eql(u8, command, "--help") or eql(u8, command, "-h")) {
        try ctx.out.writeAll(help_text);
    } else if (eql(u8, command, "version") or eql(u8, command, "--version") or eql(u8, command, "-V")) {
        try ctx.print("djehuty {s}\n", .{build_options.version});
    } else if (eql(u8, command, "init")) {
        try cmdInit(ctx);
    } else if (eql(u8, command, "ask")) {
        try cmdAsk(ctx);
    } else if (eql(u8, command, "cmd")) {
        try cmdCmd(ctx);
    } else if (eql(u8, command, "explain")) {
        try cmdExplain(ctx);
    } else if (eql(u8, command, "chat")) {
        try cmdChat(ctx);
    } else if (eql(u8, command, "config")) {
        try cmdConfig(ctx);
    } else if (eql(u8, command, "key")) {
        try cmdKey(ctx);
    } else if (eql(u8, command, "daemon")) {
        try cmdDaemon(ctx);
    } else if (eql(u8, command, "doctor")) {
        try cmdDoctor(ctx);
    } else if (eql(u8, command, "suggest")) {
        try cmdSuggest(ctx);
    } else {
        return ctx.fail("unknown command '{s}'. Run: djehuty help", .{command});
    }
}

// ---------------------------------------------------------------- helpers

fn readConfigText(ctx: *const Ctx) !?[]u8 {
    return Io.Dir.cwd().readFileAlloc(ctx.io, ctx.paths.config_file, ctx.arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => ctx.fail("can not read {s}: {s}", .{ ctx.paths.config_file, @errorName(err) }),
    };
}

fn loadConfig(ctx: *const Ctx) !*const config.Config {
    const text = try readConfigText(ctx) orelse "";
    var diag: config.Diag = .{};
    const cfg = try ctx.arena.create(config.Config);
    cfg.* = config.parse(ctx.arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidConfig => {
            if (diag.line > 0) {
                return ctx.fail("{s}:{d}: {s}", .{ ctx.paths.config_file, diag.line, diag.message });
            }
            return ctx.fail("{s}: {s}", .{ ctx.paths.config_file, diag.message });
        },
    };
    return cfg;
}

fn joinArgs(ctx: *const Ctx, args: []const []const u8) ![]const u8 {
    var rest = args;
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
    return std.mem.join(ctx.arena, " ", rest);
}

fn stdinIsTty(ctx: *const Ctx) bool {
    return Io.File.stdin().isTty(ctx.io) catch false;
}

fn currentDir(ctx: *const Ctx) []const u8 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.process.currentPath(ctx.io, &buf) catch return "";
    return ctx.arena.dupe(u8, buf[0..n]) catch "";
}

/// Writes each piece to stdout right away.
const StreamSink = struct {
    out: *Io.Writer,
    filter: sanitize.Filter = .{},
    last: u8 = '\n',

    fn sink(self: *StreamSink) llm.Sink {
        return .{ .ctx = self, .func = write };
    }

    fn write(ptr: *anyopaque, text: []const u8) anyerror!void {
        const self: *StreamSink = @ptrCast(@alignCast(ptr));
        if (text.len == 0) return;
        // Model text must not move the cursor or change colors.
        try self.filter.feed(text, self.out);
        try self.out.flush();
        self.last = text[text.len - 1];
    }

    fn finish(self: *StreamSink) !void {
        try self.filter.finish(self.out);
        if (self.last != '\n') try self.out.writeByte('\n');
        try self.out.flush();
    }
};

fn activeProvider(ctx: *const Ctx, cfg: *const config.Config) !*const config.Provider {
    return cfg.active() orelse ctx.fail("provider '{s}' is not defined", .{cfg.provider});
}

fn generate(
    ctx: *const Ctx,
    engine: *llm.Engine,
    provider: *const config.Provider,
    req: llm.Request,
    sink: llm.Sink,
) !void {
    var diag: llm.Diag = .{};
    engine.generate(provider, req, sink, &diag) catch |err| switch (err) {
        error.ProviderFailed => return ctx.fail("{s}", .{diag.message()}),
        else => return err,
    };
}

/// Read one line from the user. Null at end of input.
fn readLine(ctx: *const Ctx) !?[]const u8 {
    const line = ctx.in.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return ctx.fail("that line is too long", .{}),
        else => return err,
    } orelse return null;
    return try ctx.arena.dupe(u8, std.mem.trim(u8, line, " \t\r"));
}

fn ask(ctx: *const Ctx, comptime fmt: []const u8, args: anytype) !?[]const u8 {
    try ctx.out.print(fmt, args);
    try ctx.out.flush();
    return readLine(ctx);
}

/// Read a line without showing it on screen.
fn readSecret(ctx: *const Ctx, label: []const u8) !?[]const u8 {
    const stdin = Io.File.stdin();
    if (!stdinIsTty(ctx)) return readLine(ctx);
    try ctx.out.writeAll(label);
    try ctx.out.flush();
    const original = try posix.tcgetattr(stdin.handle);
    var hidden = original;
    hidden.lflag.ECHO = false;
    try posix.tcsetattr(stdin.handle, .FLUSH, hidden);
    defer {
        posix.tcsetattr(stdin.handle, .FLUSH, original) catch {};
        ctx.out.writeByte('\n') catch {};
        ctx.out.flush() catch {};
    }
    return readLine(ctx);
}

fn writeConfig(ctx: *const Ctx, text: []const u8) !void {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(ctx.io, ctx.paths.config_dir) catch |err|
        return ctx.fail("can not create {s}: {s}", .{ ctx.paths.config_dir, @errorName(err) });
    var file = cwd.createFileAtomic(ctx.io, ctx.paths.config_file, .{
        .replace = true,
        .permissions = @fromBackingInt(@intCast(0o600)),
    }) catch |err| return ctx.fail("can not write {s}: {s}", .{ ctx.paths.config_file, @errorName(err) });
    defer file.deinit(ctx.io);
    var buf: [4096]u8 = undefined;
    var w = file.file.writer(ctx.io, &buf);
    // Disk full and the like. Say it: the old config is still in place.
    w.interface.writeAll(text) catch return ctx.fail("can not write {s}", .{ctx.paths.config_file});
    w.interface.flush() catch return ctx.fail("can not write {s}", .{ctx.paths.config_file});
    file.replace(ctx.io) catch |err| return ctx.fail("can not write {s}: {s}", .{ ctx.paths.config_file, @errorName(err) });
}

/// Change keys in the config file. Refuses a result that does not parse.
fn updateConfig(ctx: *const Ctx, pairs: []const [2][]const u8) !void {
    var text: []const u8 = try readConfigText(ctx) orelse config.default_text;
    for (pairs) |pair| text = try config.setValue(ctx.arena, text, pair[0], pair[1]);
    var diag: config.Diag = .{};
    _ = config.parse(ctx.arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidConfig => return ctx.fail("not saved: {s}", .{diag.message}),
    };
    try writeConfig(ctx, text);
    // The daemon reads the config at start. The shell starts a new one by itself.
    _ = client.stop(ctx.gpa, ctx.io, ctx.paths.socket) catch false;
}

// ---------------------------------------------------------------- commands

fn cmdAsk(ctx: *Ctx) !void {
    var question = try joinArgs(ctx, ctx.args);
    if (!stdinIsTty(ctx)) {
        // Piped input becomes part of the question: `git diff | djehuty ask review this`
        const piped = ctx.in.allocRemaining(ctx.arena, .limited(400 * 1024)) catch |err| switch (err) {
            error.StreamTooLong => return ctx.fail("piped input is too big (limit 400 KB)", .{}),
            else => return err,
        };
        if (std.mem.trim(u8, piped, " \t\r\n").len > 0) {
            question = try std.fmt.allocPrint(ctx.arena, "{s}\n\nInput:\n{s}", .{ question, piped });
        }
    }
    if (std.mem.trim(u8, question, " \t\r\n").len == 0) {
        return ctx.fail("nothing to ask. Example: djehuty ask how do I undo the last git commit", .{});
    }
    const cfg = try loadConfig(ctx);
    const provider = try activeProvider(ctx, cfg);
    var engine = llm.Engine.init(ctx.gpa, ctx.io, ctx.env, cfg);
    defer engine.deinit();
    var sink: StreamSink = .{ .out = ctx.out };
    try generate(ctx, &engine, provider, .{
        .system = prompt.system_ask,
        .messages = &.{.{ .role = .user, .content = question }},
        .max_tokens = 800,
    }, sink.sink());
    try sink.finish();
}

fn cmdCmd(ctx: *Ctx) !void {
    const request = try joinArgs(ctx, ctx.args);
    if (std.mem.trim(u8, request, " \t\r\n").len == 0) {
        return ctx.fail("say what you want. Example: djehuty cmd find files bigger than 100 MB", .{});
    }
    const cfg = try loadConfig(ctx);
    const provider = try activeProvider(ctx, cfg);
    var engine = llm.Engine.init(ctx.gpa, ctx.io, ctx.env, cfg);
    defer engine.deinit();
    var collector: llm.Collector = .{ .gpa = ctx.gpa, .limit = 16 * 1024 };
    defer collector.deinit();
    try generate(ctx, &engine, provider, .{
        .system = prompt.system_cmd,
        .messages = &.{.{ .role = .user, .content = try prompt.userCmd(ctx.arena, request, currentDir(ctx)) }},
        .max_tokens = 200,
    }, collector.sink());

    const command = prompt.cleanCommand(collector.list.items);
    if (command.len == 0) return ctx.fail("the model gave no command. Try other words.", .{});
    if (std.mem.startsWith(u8, command, "# ")) return ctx.fail("{s}", .{command[2..]});
    // The shell puts this text on the command line, so keep it clean.
    const safe = sanitize.inPlace(try ctx.arena.dupe(u8, command));
    for (safe) |*c| {
        if (c.* == '\t') c.* = ' ';
    }
    try ctx.print("{s}\n", .{safe});
}

fn cmdExplain(ctx: *Ctx) !void {
    const rerun = ctx.args.len > 0 and std.mem.eql(u8, ctx.args[0], "--rerun");
    const last_cmd = ctx.env.get("DJEHUTY_LAST_CMD") orelse "";
    const last_exit = ctx.env.get("DJEHUTY_LAST_EXIT") orelse "";

    var output: []const u8 = "";
    if (!stdinIsTty(ctx)) {
        output = ctx.in.allocRemaining(ctx.arena, .limited(400 * 1024)) catch |err| switch (err) {
            error.StreamTooLong => return ctx.fail("piped input is too big (limit 400 KB)", .{}),
            else => return err,
        };
    }
    if (last_cmd.len == 0 and output.len == 0) {
        return ctx.fail(
            \\no last command to explain.
            \\Load the shell integration first:  eval "$(djehuty init zsh)"
            \\Or pipe the error in:              make 2>&1 | djehuty explain
        , .{});
    }
    var exit_text = last_exit;
    if (rerun and last_cmd.len > 0) {
        // The user asked for it: run the command again to see its output.
        const res = std.process.run(ctx.arena, ctx.io, .{
            .argv = &.{ "/bin/zsh", "-c", last_cmd },
            .stdout_limit = .limited(400 * 1024),
            .stderr_limit = .limited(400 * 1024),
        }) catch |err| return ctx.fail("can not run the command again: {s}", .{@errorName(err)});
        output = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ res.stdout, res.stderr });
        switch (res.term) {
            .exited => |code| exit_text = try std.fmt.allocPrint(ctx.arena, "{d}", .{code}),
            else => {},
        }
    }
    if (output.len == 0 and std.mem.eql(u8, last_exit, "0")) {
        try ctx.print("The last command worked (exit code 0): {s}\n", .{last_cmd});
        return;
    }

    const cfg = try loadConfig(ctx);
    const provider = try activeProvider(ctx, cfg);
    var engine = llm.Engine.init(ctx.gpa, ctx.io, ctx.env, cfg);
    defer engine.deinit();
    var sink: StreamSink = .{ .out = ctx.out };
    try generate(ctx, &engine, provider, .{
        .system = prompt.system_explain,
        .messages = &.{.{
            .role = .user,
            .content = try prompt.userExplain(ctx.arena, if (last_cmd.len > 0) last_cmd else "(unknown)", exit_text, output),
        }},
        .max_tokens = 500,
    }, sink.sink());
    try sink.finish();
}

fn cmdChat(ctx: *Ctx) !void {
    const cfg = try loadConfig(ctx);
    const provider = try activeProvider(ctx, cfg);
    var engine = llm.Engine.init(ctx.gpa, ctx.io, ctx.env, cfg);
    defer engine.deinit();

    const tty = stdinIsTty(ctx);
    if (tty) {
        try ctx.print("Chat with {s}{s}. Type /exit to leave, /clear to start over.\n", .{
            provider.name,
            if (provider.isLocal()) " (stays on this Mac)" else " (cloud)",
        });
    }
    var messages: std.ArrayList(llm.Message) = .empty;
    while (true) {
        const line = (if (tty) try ask(ctx, "\n> ", .{}) else try readLine(ctx)) orelse break;
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, "/exit") or std.mem.eql(u8, line, "/quit")) break;
        if (std.mem.eql(u8, line, "/clear")) {
            messages.clearRetainingCapacity();
            try ctx.print("Cleared.\n", .{});
            continue;
        }
        try messages.append(ctx.arena, .{ .role = .user, .content = line });

        var answer: std.ArrayList(u8) = .empty;
        var tee: Tee = .{ .stream = .{ .out = ctx.out }, .gpa = ctx.arena, .text = &answer };
        var diag: llm.Diag = .{};
        engine.generate(provider, .{
            .system = prompt.system_ask,
            .messages = messages.items,
            .max_tokens = 800,
        }, tee.sink(), &diag) catch |err| switch (err) {
            error.ProviderFailed => {
                try tee.stream.finish();
                try ctx.err.print("djehuty: {s}\n", .{diag.message()});
                try ctx.err.flush();
                _ = messages.pop();
                if (!tty) return error.Reported;
                continue;
            },
            else => return err,
        };
        try tee.stream.finish();
        try messages.append(ctx.arena, .{ .role = .assistant, .content = answer.items });
    }
}

/// Shows the answer and keeps a copy for the chat history.
const Tee = struct {
    stream: StreamSink,
    gpa: Allocator,
    text: *std.ArrayList(u8),

    fn sink(self: *Tee) llm.Sink {
        return .{ .ctx = self, .func = write };
    }

    fn write(ptr: *anyopaque, piece: []const u8) anyerror!void {
        const self: *Tee = @ptrCast(@alignCast(ptr));
        try self.text.appendSlice(self.gpa, piece);
        try StreamSink.write(&self.stream, piece);
    }
};

fn cmdConfig(ctx: *Ctx) !void {
    const action = if (ctx.args.len > 0) ctx.args[0] else "show";
    if (std.mem.eql(u8, action, "path")) {
        try ctx.print("{s}\n", .{ctx.paths.config_file});
    } else if (std.mem.eql(u8, action, "show")) {
        const text = try readConfigText(ctx) orelse config.default_text;
        try ctx.out.writeAll(text);
        if (text.len > 0 and text[text.len - 1] != '\n') try ctx.out.writeByte('\n');
    } else if (std.mem.eql(u8, action, "get")) {
        if (ctx.args.len != 2) return ctx.fail("usage: djehuty config get <key>", .{});
        const text = try readConfigText(ctx) orelse config.default_text;
        const value = try config.getValue(ctx.arena, text, ctx.args[1]) orelse
            return ctx.fail("'{s}' is not set", .{ctx.args[1]});
        try ctx.print("{s}\n", .{value});
    } else if (std.mem.eql(u8, action, "set")) {
        if (ctx.args.len != 3) return ctx.fail("usage: djehuty config set <key> <value>   (example: djehuty config set provider anthropic)", .{});
        try updateConfig(ctx, &.{.{ ctx.args[1], ctx.args[2] }});
        try ctx.print("Saved {s} = {s}\n", .{ ctx.args[1], ctx.args[2] });
    } else {
        return ctx.fail("usage: djehuty config show | get <key> | set <key> <value> | path", .{});
    }
}

fn cmdKey(ctx: *Ctx) !void {
    const action = if (ctx.args.len > 0) ctx.args[0] else "status";
    const cfg = try loadConfig(ctx);

    if (std.mem.eql(u8, action, "status")) {
        for (cfg.providers) |*p| {
            if (p.kind == .apple) continue;
            const where: []const u8 = if (llm.keySourceEnv(ctx.env, p))
                try std.fmt.allocPrint(ctx.arena, "from ${s}", .{p.api_key_env})
            else if (try keychainHas(ctx, p.name))
                "in the Keychain"
            else if (p.isLocal())
                "not needed (local server)"
            else
                "missing";
            try ctx.print("{s}: {s}\n", .{ p.name, where });
        }
        return;
    }

    if (ctx.args.len != 2) return ctx.fail("usage: djehuty key set <provider> | delete <provider> | status", .{});
    const name = ctx.args[1];
    const provider = cfg.find(name) orelse return ctx.fail("unknown provider '{s}'", .{name});
    if (provider.kind == .apple) return ctx.fail("the Apple model needs no key", .{});

    if (std.mem.eql(u8, action, "set")) {
        // The key is typed or piped, never an argument: arguments end up in shell history.
        const key = try readSecret(ctx, "Paste the API key (it stays hidden): ") orelse "";
        if (key.len == 0) return ctx.fail("no key given", .{});
        keychain.set(name, key) catch return ctx.fail("the Keychain refused to save the key", .{});
        try ctx.print("Saved the {s} key in the Keychain.\n", .{name});
    } else if (std.mem.eql(u8, action, "delete")) {
        const removed = keychain.delete(name) catch return ctx.fail("the Keychain refused to delete the key", .{});
        try ctx.print("{s}\n", .{if (removed) "Deleted." else "There was no key."});
    } else {
        return ctx.fail("usage: djehuty key set <provider> | delete <provider> | status", .{});
    }
}

fn keychainHas(ctx: *const Ctx, name: []const u8) !bool {
    const key = keychain.get(ctx.gpa, name) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.KeychainFailed => return false,
    };
    if (key) |k| {
        ctx.gpa.free(k);
        return true;
    }
    return false;
}

fn cmdDaemon(ctx: *Ctx) !void {
    const action = if (ctx.args.len > 0) ctx.args[0] else "status";
    const socket = ctx.paths.socket;
    if (std.mem.eql(u8, action, "run")) {
        const detach = ctx.args.len > 1 and std.mem.eql(u8, ctx.args[1], "--detach");
        const cfg = try loadConfig(ctx);
        daemon.run(ctx.gpa, ctx.io, ctx.env, &ctx.paths, cfg, detach) catch |err| switch (err) {
            error.AlreadyRunning => return,
            error.SetupFailed => return ctx.fail("the socket path is not usable: {s}", .{socket}),
            error.UnsafeStateDir => return ctx.fail("{s} belongs to another user. Refusing to use it.", .{ctx.paths.state_dir}),
            else => return ctx.fail("daemon stopped: {s}", .{@errorName(err)}),
        };
    } else if (std.mem.eql(u8, action, "start")) {
        if (try runningVersion(ctx)) |version| {
            if (std.mem.eql(u8, version, build_options.version)) return;
            // An old daemon from before an upgrade. Replace it.
            _ = try client.stop(ctx.gpa, ctx.io, socket);
        }
        client.start(ctx.gpa, ctx.io, socket) catch return ctx.fail("the daemon did not start. Try: djehuty daemon run", .{});
    } else if (std.mem.eql(u8, action, "stop")) {
        const was = try client.stop(ctx.gpa, ctx.io, socket);
        try ctx.print("{s}\n", .{if (was) "Stopped." else "Not running."});
    } else if (std.mem.eql(u8, action, "restart")) {
        _ = try client.stop(ctx.gpa, ctx.io, socket);
        client.start(ctx.gpa, ctx.io, socket) catch return ctx.fail("the daemon did not start. Try: djehuty daemon run", .{});
        try ctx.print("Restarted.\n", .{});
    } else if (std.mem.eql(u8, action, "status")) {
        const reply = client.request(ctx.arena, ctx.io, socket, "stat", 1000) catch {
            try ctx.print("Not running.\n", .{});
            return error.Reported;
        };
        const f = wire.split(reply);
        try ctx.print("Running (pid {s}), up {s} s, {s} commands known, {s} suggestions, {s} us average.\n", .{
            f.get(5), f.get(2), f.get(1), f.get(3), f.get(4),
        });
    } else if (std.mem.eql(u8, action, "bench")) {
        try daemonBench(ctx);
    } else {
        return ctx.fail("usage: djehuty daemon start | stop | restart | status", .{});
    }
}

fn runningVersion(ctx: *const Ctx) !?[]const u8 {
    const reply = client.request(ctx.arena, ctx.io, ctx.paths.socket, "v", 1000) catch return null;
    return wire.split(reply).get(1);
}

/// Ask the daemon what it would suggest for a line. For tests and debugging.
fn cmdSuggest(ctx: *Ctx) !void {
    const buffer = try joinArgs(ctx, ctx.args);
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(ctx.arena, "s\t1\t");
    try wire.escape(ctx.arena, &line, currentDir(ctx));
    try line.append(ctx.arena, '\t');
    try wire.escape(ctx.arena, &line, buffer);
    const reply = client.request(ctx.arena, ctx.io, ctx.paths.socket, line.items, 2000) catch
        return ctx.fail("the daemon is not running. Run: djehuty daemon start", .{});
    const f = wire.split(reply);
    try ctx.print("ghost: {s}\nsource: {s}\n", .{ try wire.unescape(ctx.arena, f.get(2)), f.get(3) });
    // The drop-down list: text, label and description for each row.
    var rows = std.mem.splitScalar(u8, reply, '\t');
    for (0..6) |_| _ = rows.next();
    while (rows.next()) |_| {
        const text = rows.next() orelse "";
        _ = rows.next();
        const desc = rows.next() orelse "";
        try ctx.print("menu: {s}  |  {s}\n", .{ try wire.unescape(ctx.arena, text), try wire.unescape(ctx.arena, desc) });
    }
}

/// Measure how fast the daemon answers, over one connection like a shell does.
fn daemonBench(ctx: *Ctx) !void {
    const rounds: usize = if (ctx.args.len > 1) std.fmt.parseInt(usize, ctx.args[1], 10) catch 2000 else 2000;
    const addr = Io.net.UnixAddress.init(ctx.paths.socket) catch return ctx.fail("bad socket path", .{});
    const stream = addr.connect(ctx.io) catch return ctx.fail("the daemon is not running. Run: djehuty daemon start", .{});
    defer stream.close(ctx.io);
    var wbuf: [1024]u8 = undefined;
    const rbuf = try ctx.arena.alloc(u8, 64 * 1024);
    var w = stream.writer(ctx.io, &wbuf);
    var r = stream.reader(ctx.io, rbuf);

    const samples = try ctx.arena.alloc(u64, rounds);
    const lines = [_][]const u8{ "git st", "docker ru", "ls -", "npm run ", "kubectl get po", "zzzz" };
    for (samples, 0..) |*sample, i| {
        const t0 = Io.Clock.awake.now(ctx.io);
        try w.interface.print("s\t{d}\t/tmp\t{s}\n", .{ i, lines[i % lines.len] });
        try w.interface.flush();
        _ = (try r.interface.takeDelimiter('\n')) orelse return ctx.fail("the daemon closed the connection", .{});
        sample.* = @intCast(@max(t0.untilNow(ctx.io, .awake).toNanoseconds(), 0));
    }
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (samples) |s| sum += s;
    try ctx.print("rounds={d} avg_us={d} p50_us={d} p99_us={d} max_us={d}\n", .{
        rounds,
        sum / rounds / 1000,
        samples[rounds / 2] / 1000,
        samples[rounds * 99 / 100] / 1000,
        samples[rounds - 1] / 1000,
    });
}

fn cmdDoctor(ctx: *Ctx) !void {
    var problems: usize = 0;
    try ctx.print("djehuty {s}\n\n", .{build_options.version});

    const has_config = (try readConfigText(ctx)) != null;
    try ctx.print("config     {s}{s}\n", .{ ctx.paths.config_file, if (has_config) "" else " (not there yet, using defaults)" });

    const cfg = loadConfig(ctx) catch |err| switch (err) {
        error.Reported => {
            try ctx.print("\n1 problem. Fix the config file first.\n", .{});
            return error.Reported;
        },
        else => return err,
    };
    const provider = try activeProvider(ctx, cfg);
    try ctx.print("provider   {s} ({s})\n", .{ provider.name, if (provider.isLocal()) "on this Mac" else "cloud" });
    if (provider.kind != .apple) {
        try ctx.print("model      {s}\n", .{provider.model});
        try ctx.print("endpoint   {s}\n", .{provider.base_url});
        const key_text: []const u8 = if (llm.keySourceEnv(ctx.env, provider))
            try std.fmt.allocPrint(ctx.arena, "from ${s}", .{provider.api_key_env})
        else if (try keychainHas(ctx, provider.name))
            "in the Keychain"
        else if (provider.isLocal())
            "not needed"
        else blk: {
            problems += 1;
            break :blk try std.fmt.allocPrint(ctx.arena, "MISSING. Run: djehuty key set {s}", .{provider.name});
        };
        try ctx.print("key        {s}\n", .{key_text});
    } else {
        if (try apple.findHelper(ctx.arena, ctx.io, ctx.env)) |path| {
            var engine = llm.Engine.init(ctx.gpa, ctx.io, ctx.env, cfg);
            defer engine.deinit();
            var diag: llm.Diag = .{};
            const ok = engine.apple_helper.available(ctx.arena, &diag) catch false;
            if (ok) {
                try ctx.print("model      Apple on-device model is ready\n", .{});
            } else {
                problems += 1;
                try ctx.print("model      NOT READY. {s}\n", .{diag.message()});
            }
            try ctx.print("helper     {s}\n", .{path});
        } else {
            problems += 1;
            try ctx.print("helper     MISSING. '{s}' must sit next to djehuty.\n", .{apple.helper_name});
        }
    }

    if (client.request(ctx.arena, ctx.io, ctx.paths.socket, "stat", 1000)) |reply| {
        const f = wire.split(reply);
        try ctx.print("daemon     running (pid {s}), {s} commands known, {s} us per suggestion\n", .{ f.get(5), f.get(1), f.get(4) });
    } else |_| {
        try ctx.print("daemon     not running (it starts when you open a shell)\n", .{});
    }

    const zshrc = try zshrcPath(ctx);
    const shell_ok = if (Io.Dir.cwd().readFileAlloc(ctx.io, zshrc, ctx.arena, .limited(4 << 20))) |text|
        std.mem.indexOf(u8, text, "djehuty init zsh") != null
    else |_|
        false;
    if (shell_ok) {
        try ctx.print("shell      loaded from {s}\n", .{zshrc});
    } else {
        problems += 1;
        try ctx.print("shell      NOT SET UP. Run: djehuty init\n", .{});
    }

    try ctx.print("\nWhat leaves this Mac:\n", .{});
    if (provider.isLocal()) {
        try ctx.print("  Nothing, as long as {s} is a model on this Mac.\n", .{if (provider.kind == .apple) "Apple Intelligence" else provider.base_url});
        if (provider.kind != .apple)
            try ctx.print("  A local proxy that forwards to a cloud is NOT covered. Secrets are not hidden for local servers.\n", .{});
    } else {
        try ctx.print("  ask, cmd, explain, chat: your text goes to {s}\n", .{provider.base_url});
        try ctx.print("  Secrets in that text are hidden first: {s}\n", .{if (cfg.redact) "yes" else "NO (privacy.redact = false)"});
        try ctx.print("  What you type at the prompt: {s}\n", .{
            if (!cfg.suggest_ai or !cfg.suggest_enabled)
                "never sent"
            else if (cfg.cloud_suggestions)
                "SENT while you type, with the folder path and your last 5 commands (privacy.cloud_suggestions = true)"
            else
                "never sent (suggestions use history only)",
        });
    }
    try ctx.print("  No telemetry. No account.\n", .{});

    if (problems > 0) {
        try ctx.print("\n{d} problem{s} found.\n", .{ problems, if (problems == 1) "" else "s" });
        return error.Reported;
    }
    try ctx.print("\nAll good.\n", .{});
}

fn zshrcPath(ctx: *const Ctx) ![]const u8 {
    const dir = if (ctx.env.get("ZDOTDIR")) |z| (if (z.len > 0) z else ctx.paths.home) else ctx.paths.home;
    return std.fs.path.join(ctx.arena, &.{ dir, ".zshrc" });
}

fn cmdInit(ctx: *Ctx) !void {
    if (ctx.args.len > 0) {
        if (std.mem.eql(u8, ctx.args[0], "zsh")) {
            try ctx.out.writeAll(zsh_script);
            return;
        }
        return ctx.fail("only zsh is supported for now. Usage: djehuty init   or   eval \"$(djehuty init zsh)\"", .{});
    }
    if (!stdinIsTty(ctx)) {
        return ctx.fail("run 'djehuty init' in a terminal. For scripts: eval \"$(djehuty init zsh)\"", .{});
    }

    try ctx.print(
        \\Djehuty setup. 3 questions.
        \\
        \\1/3  Which model?
        \\  1) Apple on-device  - private, free, works offline (default)
        \\  2) Anthropic Claude - needs an API key
        \\  3) OpenAI           - needs an API key
        \\  4) Local server     - LM Studio, Ollama, llama.cpp
        \\
    , .{});
    const choice = try ask(ctx, "Choice [1]: ", .{}) orelse return;

    var pairs: std.ArrayList([2][]const u8) = .empty;
    var needs_key: ?[]const u8 = null;
    if (choice.len == 0 or std.mem.eql(u8, choice, "1")) {
        try pairs.append(ctx.arena, .{ "provider", "apple" });
    } else if (std.mem.eql(u8, choice, "2")) {
        try pairs.append(ctx.arena, .{ "provider", "anthropic" });
        needs_key = "anthropic";
    } else if (std.mem.eql(u8, choice, "3")) {
        try pairs.append(ctx.arena, .{ "provider", "openai" });
        needs_key = "openai";
    } else if (std.mem.eql(u8, choice, "4")) {
        const url_in = try ask(ctx, "Server URL [http://localhost:1234/v1]: ", .{}) orelse return;
        const url = if (url_in.len > 0) url_in else "http://localhost:1234/v1";
        const model = try ask(ctx, "Model name: ", .{}) orelse return;
        if (model.len == 0) return ctx.fail("a model name is needed", .{});
        try pairs.append(ctx.arena, .{ "providers.local.kind", "openai" });
        try pairs.append(ctx.arena, .{ "providers.local.base_url", url });
        try pairs.append(ctx.arena, .{ "providers.local.model", model });
        try pairs.append(ctx.arena, .{ "provider", "local" });
    } else {
        return ctx.fail("please answer 1, 2, 3 or 4", .{});
    }

    if (needs_key) |name| {
        const env_name: []const u8 = if (std.mem.eql(u8, name, "anthropic")) "ANTHROPIC_API_KEY" else "OPENAI_API_KEY";
        const has_env = if (ctx.env.get(env_name)) |v| v.len > 0 else false;
        try ctx.print("\n2/3  API key. It is stored in the macOS Keychain, not in a file.\n", .{});
        const label = if (has_env)
            try std.fmt.allocPrint(ctx.arena, "Paste the key, or press Enter to use ${s}: ", .{env_name})
        else
            "Paste the key (it stays hidden): ";
        const key = try readSecret(ctx, label) orelse "";
        if (key.len > 0) {
            keychain.set(name, key) catch return ctx.fail("the Keychain refused to save the key", .{});
            try ctx.print("Saved in the Keychain.\n", .{});
        } else if (!has_env) {
            try ctx.print("No key saved. Add it later with: djehuty key set {s}\n", .{name});
        }
    } else {
        try ctx.print("\n2/3  No API key needed.\n", .{});
    }

    try updateConfig(ctx, pairs.items);
    daemon.writePlugin(ctx.io, &ctx.paths, ctx.gpa) catch |err|
        return ctx.fail("can not write {s}: {s}", .{ ctx.paths.plugin_file, @errorName(err) });

    const zshrc = try zshrcPath(ctx);
    const cwd = Io.Dir.cwd();
    const current = cwd.readFileAlloc(ctx.io, zshrc, ctx.arena, .limited(4 << 20)) catch "";
    if (std.mem.indexOf(u8, current, "djehuty init zsh") != null) {
        try ctx.print("\n3/3  {s} already loads djehuty.\n", .{zshrc});
    } else {
        const answer = try ask(ctx, "\n3/3  Add djehuty to {s}? [Y/n]: ", .{zshrc}) orelse "";
        if (answer.len == 0 or answer[0] == 'y' or answer[0] == 'Y') {
            // Source the saved copy: no program has to start. Fall back when it is missing.
            // The path goes in single quotes, so nothing in it is run by the shell.
            const under_home = std.mem.startsWith(u8, ctx.paths.plugin_file, ctx.paths.home) and ctx.paths.home.len > 1;
            const tail_path = if (under_home) ctx.paths.plugin_file[ctx.paths.home.len..] else ctx.paths.plugin_file;
            const quoted = try std.mem.replaceOwned(u8, ctx.arena, tail_path, "'", "'\\''");
            const line = try std.fmt.allocPrint(
                ctx.arena,
                "\n# djehuty: AI help in the terminal\nsource {s}'{s}' 2>/dev/null || eval \"$(djehuty init zsh)\"\n",
                .{ if (under_home) "\"$HOME\"" else "", quoted },
            );
            const file = cwd.createFile(ctx.io, zshrc, .{ .truncate = false }) catch |err|
                return ctx.fail("can not open {s}: {s}", .{ zshrc, @errorName(err) });
            defer file.close(ctx.io);
            try file.writePositionalAll(ctx.io, line, try file.length(ctx.io));
            try ctx.print("Added.\n", .{});
        } else {
            try ctx.print("Skipped. Add this line yourself:  eval \"$(djehuty init zsh)\"\n", .{});
        }
    }

    try ctx.print(
        \\
        \\Done. Config: {s}
        \\Next: open a new terminal (or run: exec zsh), then run: djehuty doctor
        \\
    , .{ctx.paths.config_file});
}

test {
    _ = @import("wire.zig");
    _ = @import("redact.zig");
    _ = @import("sse.zig");
    _ = @import("config.zig");
    _ = @import("history.zig");
    _ = @import("specs.zig");
    _ = @import("prompt.zig");
    _ = @import("paths.zig");
    _ = @import("keychain.zig");
    _ = @import("llm.zig");
    _ = @import("daemon.zig");
    _ = @import("client.zig");
    _ = @import("sanitize.zig");
    _ = @import("menu.zig");
}

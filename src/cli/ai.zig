//! The commands that talk to a model: ask, cmd, explain, chat.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const llm = @import("../llm.zig");
const notes = @import("../notes.zig");
const platform = @import("../platform.zig");
const prompt = @import("../prompt.zig");
const sanitize = @import("../sanitize.zig");
const config_file = @import("config_file.zig");
const screen = @import("screen.zig");
const Ctx = @import("ctx.zig").Ctx;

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
        self.filter.finish();
        if (self.last != '\n') try self.out.writeByte('\n');
        try self.out.flush();
    }
};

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

const Session = struct {
    ctx: *const Ctx,
    provider: *const config.Provider,
    engine: llm.Engine,

    fn open(ctx: *const Ctx) !Session {
        const cfg = try config_file.load(ctx);
        const provider = cfg.active() orelse return ctx.fail("provider '{s}' isn't defined", .{cfg.provider});
        if (provider.kind == .none) return ctx.fail("{s}", .{llm.no_model});
        // Ctrl-C must stop a program that is the model too.
        if (provider.kind == .cli) llm.passSignalsOn();
        return .{ .ctx = ctx, .provider = provider, .engine = llm.Engine.init(ctx.gpa, ctx.io, ctx.env, cfg) };
    }

    fn close(self: *Session) void {
        self.engine.deinit();
    }

    /// Adds the notes of this project, when the user turned that on.
    fn withNotes(self: *const Session, text: []const u8) ![]const u8 {
        const cfg = self.engine.cfg;
        if (!cfg.project_notes) return text;
        const found = try notes.read(self.ctx.arena, self.ctx.io, self.ctx.currentDir(), llm.hidesSecrets(cfg, self.provider));
        return prompt.withNotes(self.ctx.arena, found, text);
    }

    /// Shows provider errors to the user. `shown` is the answer on the screen, if any.
    fn run(self: *Session, req: llm.Request, sink: llm.Sink, shown: ?*StreamSink) !void {
        var diag: llm.Diag = .{};
        self.engine.generate(self.provider, req, sink, &diag) catch |err| switch (err) {
            error.ProviderFailed => {
                // End the line first, so the error isn't behind half an answer.
                if (shown) |s| s.finish() catch {};
                return self.ctx.fail("{s}", .{diag.message()});
            },
            else => return err,
        };
    }

    fn stream(self: *Session, req: llm.Request) !void {
        var sink: StreamSink = .{ .out = self.ctx.out };
        try self.run(req, sink.sink(), &sink);
        try sink.finish();
    }
};

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

pub fn ask(ctx: *const Ctx) !void {
    var question = try ctx.joinArgs();
    // Piped input becomes part of the question: `git diff | djehuty ask review this`
    const piped = try ctx.readPiped();
    if (!isBlank(piped)) {
        question = try std.fmt.allocPrint(ctx.arena, "{s}\n\nInput:\n{s}", .{ question, piped });
    }
    if (isBlank(question)) {
        return ctx.fail("nothing to ask. Example: djehuty ask how do I undo the last git commit", .{});
    }
    var session = try Session.open(ctx);
    defer session.close();
    try session.stream(.{
        .system = prompt.systemAsk(ctx.shell()),
        .messages = &.{.{ .role = .user, .content = try session.withNotes(question) }},
        .max_tokens = 800,
    });
}

pub fn cmd(ctx: *const Ctx) !void {
    var request = try ctx.joinArgs();
    // The shell plugins pipe the text in, so other users don't see it in `ps`.
    if (isBlank(request)) request = try ctx.readPiped();
    if (isBlank(request)) {
        return ctx.fail("say what you want. Example: djehuty cmd find files bigger than 100 MB", .{});
    }
    var session = try Session.open(ctx);
    defer session.close();
    var collector: llm.Collector = .{ .gpa = ctx.gpa, .limit = 16 * 1024 };
    defer collector.deinit();
    try session.run(.{
        .system = prompt.systemCmd(ctx.shell()),
        // Don't send your folder to a cloud. The model writes "." for it anyway.
        .messages = &.{.{ .role = .user, .content = try session.withNotes(try prompt.userCmd(ctx.arena, request, if (session.provider.isLocal()) ctx.currentDir() else "")) }},
        .max_tokens = 200,
        .whole = true,
    }, collector.sink(), null);

    const command = prompt.cleanCommand(collector.list.items);
    if (command.len == 0) return ctx.fail("the model gave no command. Try other words.", .{});
    if (std.mem.startsWith(u8, command, "# ")) return ctx.fail("{s}", .{command[2..]});
    // This goes on the command line, so no control characters.
    const safe = sanitize.oneLine(try ctx.arena.dupe(u8, command));
    try ctx.print("{s}\n", .{safe});
}

pub fn explain(ctx: *const Ctx) !void {
    const rerun = std.mem.eql(u8, ctx.action(""), "--rerun");
    const last_cmd = ctx.env.get("DJEHUTY_LAST_CMD") orelse "";
    const last_exit = ctx.env.get("DJEHUTY_LAST_EXIT") orelse "";

    var output = try ctx.readPiped();
    if (last_cmd.len == 0 and output.len == 0) {
        if (platform.is_windows) return ctx.fail("no last command to explain. Set up PowerShell first: djehuty init", .{});
        return ctx.fail(
            \\no last command to explain.
            \\Load the shell integration first:  eval "$(djehuty init {s})"
            \\Or pipe the error in:              make 2>&1 | djehuty explain
        , .{@tagName(ctx.shell())});
    }
    var exit_text = last_exit;
    if (rerun and last_cmd.len > 0) {
        // --rerun: run the command again to see its output.
        const res = std.process.run(ctx.arena, ctx.io, .{
            // bash can be anywhere, so find it in PATH.
            .argv = if (platform.is_windows) &.{ ctx.env.get("DJEHUTY_PWSH") orelse return ctx.fail("open a new terminal first", .{}), "-NoProfile", "-Command", last_cmd } else &.{ switch (ctx.shell()) {
                .zsh => "/bin/zsh",
                .bash => "bash",
            }, "-c", last_cmd },
            .stdout_limit = .limited(400 * 1024),
            .stderr_limit = .limited(400 * 1024),
        }) catch |err| return switch (err) {
            error.StreamTooLong => ctx.fail("the command printed too much to explain (limit 400 KB)", .{}),
            else => ctx.fail("can't run the command again: {s}", .{@errorName(err)}),
        };
        output = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ res.stdout, res.stderr });
        switch (res.term) {
            .exited => |code| exit_text = try std.fmt.allocPrint(ctx.arena, "{d}", .{code}),
            else => {},
        }
    }
    if (output.len == 0 and std.mem.eql(u8, exit_text, "0")) {
        try ctx.print("The last command worked (exit code 0): {s}\n", .{last_cmd});
        return;
    }
    // Nothing piped in, so read what the command printed from the screen.
    if (output.len == 0 and !rerun) output = screen.lastOutput(ctx.arena, ctx.io, ctx.env, last_cmd);

    var session = try Session.open(ctx);
    defer session.close();
    const shown_cmd = if (last_cmd.len > 0) last_cmd else "(unknown)";
    try session.stream(.{
        .system = prompt.systemExplain(ctx.shell()),
        .messages = &.{.{ .role = .user, .content = try session.withNotes(try prompt.userExplain(ctx.arena, shown_cmd, exit_text, output, llm.hidesSecrets(session.engine.cfg, session.provider))) }},
        .max_tokens = 500,
    });
}

pub fn chat(ctx: *const Ctx) !void {
    var session = try Session.open(ctx);
    defer session.close();
    const provider = session.provider;
    const system = try session.withNotes(prompt.systemAsk(ctx.shell()));

    const tty = ctx.stdinIsTty();
    if (tty) {
        try ctx.print("Chat with {s}{s}. Type /exit to leave, /clear to start over.\n", .{
            provider.name,
            if (provider.isLocal()) " (stays on " ++ platform.this_machine ++ ")" else " (cloud)",
        });
    }
    var messages: std.ArrayList(llm.Message) = .empty;
    while (true) {
        const line = (if (tty) try ctx.ask("\n> ", .{}) else try ctx.readLine()) orelse break;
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
        // One failed answer shouldn't end the chat.
        session.engine.generate(provider, .{
            .system = system,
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
        if (isBlank(answer.items)) {
            // A server refuses a chat with an empty answer in it, so forget this turn.
            _ = messages.pop();
            try ctx.err.writeAll("djehuty: the model gave no answer\n");
            try ctx.err.flush();
            continue;
        }
        try messages.append(ctx.arena, .{ .role = .assistant, .content = answer.items });
    }
}

//! The commands around the background process: daemon, suggest, record and fill.

const std = @import("std");
const Io = std.Io;

const build_options = @import("build_options");
const client = @import("../client.zig");
const daemon = @import("../daemon.zig");
const wire = @import("../wire.zig");
const sanitize = @import("../sanitize.zig");
const config_file = @import("config_file.zig");
const Ctx = @import("ctx.zig").Ctx;

const eql = std.mem.eql;
const not_running = "the daemon is not running. Run: djehuty daemon start";

/// What the daemon says about itself. All fields are text, ready to print.
pub const Stat = struct {
    pid: []const u8,
    uptime_s: []const u8,
    commands: []const u8,
    suggestions: []const u8,
    avg_us: []const u8,
};

/// Null when the daemon does not answer.
pub fn stat(ctx: *const Ctx) ?Stat {
    const reply = client.request(ctx.arena, ctx.io, ctx.paths.socket, "stat", 1000) catch return null;
    const f = wire.split(reply);
    // These go to the terminal. A real daemon sends numbers only.
    for (1..6) |i| {
        if (f.get(i).len == 0) return null;
        for (f.get(i)) |c| if (!std.ascii.isDigit(c)) return null;
    }
    return .{ .commands = f.get(1), .uptime_s = f.get(2), .suggestions = f.get(3), .avg_us = f.get(4), .pid = f.get(5) };
}

fn runningVersion(ctx: *const Ctx) ?[]const u8 {
    const reply = client.request(ctx.arena, ctx.io, ctx.paths.socket, "v", 1000) catch return null;
    return wire.split(reply).get(1);
}

fn start(ctx: *const Ctx) !void {
    client.start(ctx.gpa, ctx.io, ctx.paths.socket) catch
        return ctx.fail("the daemon did not start. Try: djehuty daemon run", .{});
}

fn stop(ctx: *const Ctx) !bool {
    return client.stop(ctx.gpa, ctx.io, ctx.paths.socket);
}

pub fn daemonCmd(ctx: *const Ctx) !void {
    const action = ctx.action("status");
    if (eql(u8, action, "run")) {
        const detach = ctx.args.len > 1 and eql(u8, ctx.args[1], "--detach");
        // Taken before the file is read: a change in between is seen too.
        const config_then = daemon.configStamp(ctx.io, ctx.paths.config_file);
        const cfg = try config_file.load(ctx);
        daemon.run(ctx.gpa, ctx.io, ctx.env, &ctx.paths, cfg, config_then, detach) catch |err| switch (err) {
            error.AlreadyRunning => return,
            error.SetupFailed => return ctx.fail("the socket path is not usable: {s}", .{ctx.paths.socket}),
            error.UnsafeStateDir => return ctx.fail("{s} belongs to another user. Refusing to use it.", .{ctx.paths.state_dir}),
            else => return ctx.fail("daemon stopped: {s}", .{@errorName(err)}),
        };
    } else if (eql(u8, action, "start")) {
        if (runningVersion(ctx)) |version| {
            if (eql(u8, version, build_options.version)) return;
            // An old daemon from before an upgrade. Replace it.
            _ = try stop(ctx);
        }
        try start(ctx);
    } else if (eql(u8, action, "stop")) {
        try ctx.print("{s}\n", .{if (try stop(ctx)) "Stopped." else "Not running."});
    } else if (eql(u8, action, "restart")) {
        _ = try stop(ctx);
        try start(ctx);
        try ctx.print("Restarted.\n", .{});
    } else if (eql(u8, action, "status")) {
        const s = stat(ctx) orelse {
            try ctx.print("Not running.\n", .{});
            return error.Reported;
        };
        try ctx.print("Running (pid {s}), up {s} s, {s} commands known, {s} suggestions, {s} us average.\n", .{
            s.pid, s.uptime_s, s.commands, s.suggestions, s.avg_us,
        });
    } else if (eql(u8, action, "bench")) {
        try bench(ctx);
    } else {
        return ctx.fail("usage: djehuty daemon start | stop | restart | status", .{});
    }
}

/// The folder as the shell shows it ($PWD). The zsh plugin sends the same.
fn shellDir(ctx: *const Ctx) []const u8 {
    const pwd = ctx.env.get("PWD") orelse "";
    return if (pwd.len > 0 and pwd[0] == '/') pwd else ctx.currentDir();
}

/// The text a shell plugin gives us: piped in, or the argument at `at`.
/// The plugins pipe it, so other users don't see it in "ps". An open shell can still have an old plugin.
fn pluginText(ctx: *const Ctx, at: usize) !?[]const u8 {
    if (ctx.args.len == at + 1) return ctx.args[at];
    if (ctx.args.len != at or ctx.stdinIsTty()) return null;
    return try ctx.readPiped();
}

/// `djehuty record <exit code> <folder> <shell pid>`, the command is piped in: tell the daemon a command ran.
/// For bash: it has no sockets, so its plugin runs this.
pub fn record(ctx: *const Ctx) !void {
    const command = try pluginText(ctx, 3) orelse
        return ctx.fail("usage: printf %s <command> | djehuty record <exit code> <folder> <shell pid>", .{});
    const arena = ctx.arena;
    var line: std.ArrayList(u8) = .empty;
    try line.append(arena, 'x');
    // The daemon wants: exit code, folder, command, shell pid.
    for ([_][]const u8{ ctx.args[0], ctx.args[1], command, ctx.args[2] }) |part| try wire.field(arena, &line, part);
    client.send(ctx.io, ctx.paths.socket, line.items) catch {
        // No daemon. Start one and try again.
        try start(ctx);
        client.send(ctx.io, ctx.paths.socket, line.items) catch return ctx.fail(not_running, .{});
    };
}

/// `djehuty fill <shell pid>`, the line is piped in: print the rest of the line, or nothing.
/// For bash: Alt-G puts this text on the line.
pub fn fill(ctx: *const Ctx) !void {
    const typed = try pluginText(ctx, 1) orelse return ctx.fail("usage: printf %s <line> | djehuty fill <shell pid>", .{});
    const arena = ctx.arena;
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, "s\t1");
    try wire.field(arena, &line, shellDir(ctx));
    try wire.field(arena, &line, typed);
    // Empty alias field, then the shell pid, then the flag "b".
    try line.append(arena, '\t');
    try wire.field(arena, &line, ctx.args[0]);
    try line.appendSlice(arena, "\tb");
    // The user is waiting. If it fails or is slow, print nothing.
    const reply = client.request(arena, ctx.io, ctx.paths.socket, line.items, 500) catch return;
    try ctx.out.writeAll(sanitize.inPlace(try wire.unescape(arena, wire.split(reply).get(2))));
}

/// Ask the daemon what it would suggest for a line. For tests and debugging.
pub fn suggest(ctx: *const Ctx) !void {
    const arena = ctx.arena;
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, "s\t1");
    try wire.field(arena, &line, shellDir(ctx));
    try wire.field(arena, &line, try ctx.joinArgs());
    const reply = client.request(arena, ctx.io, ctx.paths.socket, line.items, 2000) catch
        return ctx.fail(not_running, .{});

    var fields = std.mem.splitScalar(u8, reply, '\t');
    // s, seq, ghost, source, hints, word length.
    var head: [6][]const u8 = undefined;
    for (&head) |*h| h.* = fields.next() orelse "";
    try ctx.print("ghost: {s}\nsource: {s}\n", .{ sanitize.inPlace(try wire.unescape(arena, head[2])), sanitize.inPlace(try arena.dupe(u8, head[3])) });
    // The drop-down list: kind, text, label and description for each row.
    while (fields.next()) |_| {
        const text = fields.next() orelse "";
        _ = fields.next();
        const desc = fields.next() orelse "";
        try ctx.print("menu: {s}  |  {s}\n", .{ sanitize.inPlace(try wire.unescape(arena, text)), sanitize.inPlace(try wire.unescape(arena, desc)) });
    }
}

/// Measure how fast the daemon answers, over one connection like a shell does.
fn bench(ctx: *const Ctx) !void {
    const rounds: usize = if (ctx.args.len > 1) std.fmt.parseInt(usize, ctx.args[1], 10) catch 2000 else 2000;
    if (rounds == 0) return ctx.fail("usage: djehuty daemon bench [rounds]   (rounds is 1 or more)", .{});
    const stream = client.connect(ctx.io, ctx.paths.socket) catch return ctx.fail(not_running, .{});
    defer stream.close(ctx.io);
    var wbuf: [1024]u8 = undefined;
    const rbuf = try ctx.arena.alloc(u8, 64 * 1024);
    var w = stream.writer(ctx.io, &wbuf);
    var r = stream.reader(ctx.io, rbuf);

    // Lines as people type them: short and long, with and without a list.
    // They are asked in the folder the bench is started in.
    const lines = [_][]const u8{
        "g",        "git ",    "git st",    "git checkout ", "git commit -m \"", "cd ",
        "cat src/", "ls -",    "docker ru", "npm run ",      "kubectl get po",   "zzzz",
        "c",        "command", "vim R",     "git push ",
    };
    var cwd: std.ArrayList(u8) = .empty;
    try wire.escape(ctx.arena, &cwd, ctx.currentDir());
    const per_line = @max(rounds / lines.len, 1);
    const samples = try ctx.arena.alloc(u64, per_line * lines.len);
    for (samples, 0..) |*sample, i| {
        const t0 = Io.Clock.awake.now(ctx.io);
        try w.interface.print("s\t{d}\t{s}\t{s}\n", .{ i, cwd.items, lines[i % lines.len] });
        try w.interface.flush();
        _ = (try r.interface.takeDelimiter('\n')) orelse return ctx.fail("the daemon closed the connection", .{});
        sample.* = @intCast(@max(t0.untilNow(ctx.io, .awake).toNanoseconds(), 0));
    }

    // One row per line first, so the slow ones are easy to find.
    const one = try ctx.arena.alloc(u64, per_line);
    var rows: std.ArrayList(u8) = .empty;
    for (lines, 0..) |line, l| {
        for (one, 0..) |*o, k| o.* = samples[k * lines.len + l];
        std.mem.sort(u64, one, {}, std.sort.asc(u64));
        var line_sum: u64 = 0;
        for (one) |s| line_sum += s;
        try rows.print(ctx.arena, "  {s:<18} avg {d:>5} us   p99 {d:>5} us\n", .{
            line, line_sum / per_line / 1000, one[per_line * 99 / 100] / 1000,
        });
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (samples) |s| sum += s;
    const n = samples.len;
    try ctx.print("rounds={d} avg_us={d} p50_us={d} p99_us={d} max_us={d}\n{s}", .{
        n,
        sum / n / 1000,
        samples[n / 2] / 1000,
        samples[n * 99 / 100] / 1000,
        samples[n - 1] / 1000,
        rows.items,
    });
}

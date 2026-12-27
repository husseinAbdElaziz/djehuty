//! The commands around the daemon: daemon, suggest, record and fill.

const std = @import("std");
const Io = std.Io;

const build_options = @import("build_options");
const client = @import("../client.zig");
const daemon = @import("../daemon.zig");
const platform = @import("../platform.zig");
const plugin = @import("../plugin.zig");
const Shell = @import("../shell.zig").Shell;
const zshHistfile = @import("../daemon/store.zig").zshHistfile;
const wire = @import("../wire.zig");
const sanitize = @import("../sanitize.zig");
const config_file = @import("config_file.zig");
const Ctx = @import("ctx.zig").Ctx;

const eql = std.mem.eql;
const not_running = "the daemon isn't running. Run: djehuty daemon start";

/// What the daemon says about itself, as text.
pub const Stat = struct {
    pid: []const u8,
    uptime_s: []const u8,
    commands: []const u8,
    suggestions: []const u8,
    avg_us: []const u8,
};

/// Null when the daemon doesn't answer.
pub fn stat(ctx: *const Ctx) ?Stat {
    const reply = client.request(ctx.arena, ctx.io, ctx.paths.socket, "stat", 1000) catch return null;
    const f = wire.split(reply);
    // We print these, and a real daemon only sends numbers.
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
        return ctx.fail("the daemon didn't start. Try: djehuty daemon run", .{});
}

fn stop(ctx: *const Ctx) !bool {
    return client.stop(ctx.gpa, ctx.io, ctx.paths.socket);
}

/// The plugins run "daemon start" and say where the history file is.
/// We save that, so the daemon also finds the file after "daemon restart".
fn rememberHistfiles(ctx: *const Ctx) !void {
    if (platform.is_windows) {
        if (ctx.env.get("DJEHUTY_PS_HISTFILE")) |path| try remember(ctx, ctx.paths.zsh_histfile, path);
        return;
    }
    if (ctx.env.get("DJEHUTY_BASH_HISTFILE")) |path| try remember(ctx, ctx.paths.bash_histfile, path);
    // When you type "djehuty daemon start" in bash, HISTFILE is the bash file.
    if (Shell.of(ctx.env) == .bash) return;
    if (zshHistfile(ctx.env)) |path| try remember(ctx, ctx.paths.zsh_histfile, path);
}

fn remember(ctx: *const Ctx, file: []const u8, path: []const u8) !void {
    if (!std.fs.path.isAbsolute(path)) return;
    try ctx.paths.makeStateDir(ctx.io);
    try plugin.writeOne(ctx.io, file, path, ctx.gpa);
}

pub fn daemonCmd(ctx: *const Ctx) !void {
    const action = ctx.action("status");
    if (eql(u8, action, "run")) {
        const detach = ctx.args.len > 1 and eql(u8, ctx.args[1], "--detach");
        // Take this before reading the file, so we don't miss a change in between.
        const config_then = daemon.configStamp(ctx.io, ctx.paths.config_file);
        const cfg = try config_file.load(ctx);
        daemon.run(ctx.gpa, ctx.io, ctx.env, &ctx.paths, cfg, config_then, detach) catch |err| switch (err) {
            error.AlreadyRunning => return,
            error.SetupFailed => return ctx.fail("the socket path isn't usable: {s}", .{ctx.paths.socket}),
            error.UnsafeStateDir => return ctx.fail("{s} belongs to another user. Refusing to use it.", .{ctx.paths.state_dir}),
            else => return ctx.fail("daemon stopped: {s}", .{@errorName(err)}),
        };
    } else if (eql(u8, action, "start")) {
        rememberHistfiles(ctx) catch {};
        if (runningVersion(ctx)) |version| {
            if (eql(u8, version, build_options.version)) return;
            // This one is from before an upgrade, so replace it.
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

/// $PWD, the same folder the zsh plugin sends.
fn shellDir(ctx: *const Ctx) []const u8 {
    if (platform.is_windows) return ctx.currentDir();
    const pwd = ctx.env.get("PWD") orelse "";
    return if (pwd.len > 0 and pwd[0] == '/') pwd else ctx.currentDir();
}

/// The plugins pipe the text in, so other users don't see it in "ps".
/// A shell that's still open can have an old plugin, which sends it as argument `at`.
fn pluginText(ctx: *const Ctx, at: usize) !?[]const u8 {
    if (ctx.args.len == at + 1) return ctx.args[at];
    if (ctx.args.len != at or ctx.stdinIsTty()) return null;
    return try ctx.readPiped();
}

/// `djehuty record <exit code> <folder> <shell pid>`, with the command on stdin.
/// The bash plugin runs this after each command, because bash has no sockets.
pub fn record(ctx: *const Ctx) !void {
    const command = try pluginText(ctx, 3) orelse
        return ctx.fail("usage: printf %s <command> | djehuty record <exit code> <folder> <shell pid>", .{});
    const arena = ctx.arena;
    var line: std.ArrayList(u8) = .empty;
    try line.append(arena, 'x');
    // The daemon wants: exit code, folder, command, shell pid.
    for ([_][]const u8{ ctx.args[0], ctx.args[1], command, ctx.args[2] }) |part| try wire.field(arena, &line, part);
    client.send(ctx.io, ctx.paths.socket, line.items) catch {
        // No daemon, so start one and try again.
        try start(ctx);
        client.send(ctx.io, ctx.paths.socket, line.items) catch return ctx.fail(not_running, .{});
    };
}

/// `djehuty fill <shell pid>`, with the line on stdin. Prints the rest of the line, or nothing.
/// Alt-G in bash uses it.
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
    // The user is waiting, so print nothing when it fails or takes too long.
    const reply = client.request(arena, ctx.io, ctx.paths.socket, line.items, 500) catch return;
    try ctx.out.writeAll(sanitize.inPlace(try wire.unescape(arena, wire.split(reply).get(2))));
}

/// Shows what the daemon suggests for a line. For tests and debugging.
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
    // Then the menu: kind, text, label and description per row.
    while (fields.next()) |_| {
        const text = fields.next() orelse "";
        _ = fields.next();
        const desc = fields.next() orelse "";
        try ctx.print("menu: {s}  |  {s}\n", .{ sanitize.inPlace(try wire.unescape(arena, text)), sanitize.inPlace(try wire.unescape(arena, desc)) });
    }
}

/// Measures the daemon over one connection, like a shell.
fn bench(ctx: *const Ctx) !void {
    const rounds: usize = if (ctx.args.len > 1) std.fmt.parseInt(usize, ctx.args[1], 10) catch 2000 else 2000;
    if (rounds == 0) return ctx.fail("usage: djehuty daemon bench [rounds]   (rounds is 1 or more)", .{});
    const stream = client.connect(ctx.io, ctx.paths.socket) catch return ctx.fail(not_running, .{});
    defer stream.close(ctx.io);
    var wbuf: [1024]u8 = undefined;
    const rbuf = try ctx.arena.alloc(u8, 64 * 1024);
    var w = stream.writer(ctx.io, &wbuf);
    var r = stream.reader(ctx.io, rbuf);

    // Lines as people type them: short, long, with a menu and without.
    // They run in the current folder.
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

    // Show each line first, so the slow ones are easy to find.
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

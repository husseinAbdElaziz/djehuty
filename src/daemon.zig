//! The background process.
//! It keeps history in memory and the model warm, so each key press is cheap.
//! Shells talk to it over a unix socket with the line protocol in wire.zig.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;

const build_options = @import("build_options");
const config = @import("config.zig");
const History = @import("history.zig").History;
const llm = @import("llm.zig");
const Paths = @import("paths.zig").Paths;
const prompt = @import("prompt.zig");
const redact = @import("redact.zig");
const specs = @import("specs.zig");
const menu = @import("menu.zig");
const wire = @import("wire.zig");

var stop_flag: std.atomic.Value(bool) = .init(false);

fn onSignal(_: posix.SIG) callconv(.c) void {
    stop_flag.store(true, .release);
}

/// Keep at most this many lines in our own history file.
const max_history_lines = 20_000;
const max_history_bytes = 32 * 1024 * 1024;

pub const Daemon = struct {
    gpa: Allocator,
    io: Io,
    env: *const EnvMap,
    paths: *const Paths,
    cfg: *const config.Config,
    engine: llm.Engine,

    history: History,
    history_mutex: Io.Mutex = .init,
    history_file: ?Io.File = null,

    /// Program names from PATH, for the drop-down list.
    commands: menu.CommandIndex = .{},
    commands_mutex: Io.Mutex = .init,
    commands_loaded: ?Io.Timestamp = null,

    /// Last "git status" answer. Typing a file name asks for it on every key.
    git_mutex: Io.Mutex = .init,
    git_cwd: []u8 = &.{},
    git_text: []u8 = &.{},
    git_at: ?Io.Timestamp = null,

    group: Io.Group = .init,
    started: Io.Timestamp,
    requests: std.atomic.Value(u64) = .init(0),
    total_ns: std.atomic.Value(u64) = .init(0),

    /// May the model see what the user types?
    fn aiAllowed(self: *const Daemon) ?*const config.Provider {
        if (!self.cfg.suggest_enabled or !self.cfg.suggest_ai) return null;
        const p = self.cfg.active() orelse return null;
        // A cloud provider only sees key presses when the user said yes.
        if (!p.isLocal() and !self.cfg.cloud_suggestions) return null;
        return p;
    }
};

pub const RunError = error{ AlreadyRunning, SetupFailed };

/// Run the daemon until it is told to stop. `detach` cuts it loose from the terminal.
pub fn run(
    gpa: Allocator,
    io: Io,
    env: *const EnvMap,
    paths: *const Paths,
    cfg: *const config.Config,
    detach: bool,
) !void {
    if (detach) _ = std.c.setsid();

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, paths.state_dir);
    // Only the owner may see the socket and the history.
    // This fails when the folder belongs to someone else. Then we must not use it.
    cwd.setFilePermissions(io, paths.state_dir, @fromBackingInt(@intCast(0o700)), .{}) catch return error.UnsafeStateDir;

    writePlugin(io, paths, gpa) catch {};

    // One daemon at a time. The lock goes away when the process ends.
    const lock = try cwd.createFile(io, paths.lock_file, .{ .truncate = false, .permissions = @fromBackingInt(@intCast(0o600)) });
    defer lock.close(io);
    if (!try lock.tryLock(io, .exclusive)) return error.AlreadyRunning;

    const addr = net.UnixAddress.init(paths.socket) catch return error.SetupFailed;
    cwd.deleteFile(io, paths.socket) catch {};
    var server = try addr.listen(io, .{});
    defer cwd.deleteFile(io, paths.socket) catch {};
    defer server.deinit(io);
    cwd.setFilePermissions(io, paths.socket, @fromBackingInt(@intCast(0o600)), .{}) catch {};

    var d: Daemon = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .paths = paths,
        .cfg = cfg,
        .engine = llm.Engine.init(gpa, io, env, cfg),
        .history = History.init(gpa),
        .started = Io.Clock.awake.now(io),
    };
    defer d.history.deinit();
    defer d.commands.deinit();
    defer gpa.free(d.git_cwd);
    defer gpa.free(d.git_text);
    defer d.engine.deinit();

    loadHistory(&d) catch {};
    defer if (d.history_file) |f| f.close(io);

    const act: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.TERM, &act, null);
    const ign: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.PIPE, &ign, null);
    posix.sigaction(.HUP, &ign, null);

    var accept_task = try io.concurrent(acceptLoop, .{ &d, &server });
    // A signal does not wake a blocked accept, so this loop watches the flag.
    while (!stop_flag.load(.acquire)) {
        io.sleep(.fromMilliseconds(100), .awake) catch break;
    }
    // New clients must not find us from now on.
    cwd.deleteFile(io, paths.socket) catch {};
    // A task stuck in a call that can not be interrupted must not keep us alive.
    if (std.Thread.spawn(.{}, exitLater, .{})) |t| t.detach() else |_| {}
    accept_task.cancel(io);
    d.group.cancel(io);
}

fn exitLater() void {
    const two_seconds: std.c.timespec = .{ .sec = 2, .nsec = 0 };
    _ = std.c.nanosleep(&two_seconds, null);
    std.process.exit(0);
}

fn acceptLoop(d: *Daemon, server: *net.Server) void {
    while (true) {
        const stream = server.accept(d.io) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                // Too many open files and the like. Wait a bit, then go on.
                d.io.sleep(.fromMilliseconds(50), .awake) catch return;
                continue;
            },
        };
        d.group.concurrent(d.io, handle, .{ d, stream }) catch stream.close(d.io);
    }
}

const Conn = struct {
    d: *Daemon,
    stream: net.Stream,
    writer: net.Stream.Writer,
    write_mutex: Io.Mutex = .init,
    ai: ?Io.Future(void) = null,
    /// Tasks that wait for a stopped model request to really end.
    reapers: Io.Group = .init,

    fn sendLine(self: *Conn, line: []const u8) void {
        const io = self.d.io;
        self.write_mutex.lockUncancelable(io);
        defer self.write_mutex.unlock(io);
        const w = &self.writer.interface;
        sendInner(w, line) catch {
            // A stop request is given only once. Hand it back, so the read loop sees it.
            if (self.writer.err) |e| if (e == error.Canceled) {
                self.writer.err = null;
                io.recancel();
            };
        };
    }

    fn sendInner(w: *Io.Writer, line: []const u8) !void {
        try w.writeAll(line);
        try w.writeByte('\n');
        try w.flush();
    }

    /// Stop the model request, without waiting for it.
    /// A slow DNS lookup can not be interrupted, and typing must not wait for it.
    fn dropAi(self: *Conn) void {
        const io = self.d.io;
        const fut = self.ai orelse return;
        self.ai = null;
        self.reapers.concurrent(io, reap, .{ io, fut }) catch {
            var f = fut;
            f.cancel(io);
        };
    }

    fn reap(io: Io, fut: Io.Future(void)) void {
        var f = fut;
        f.cancel(io);
    }

    fn cancelAi(self: *Conn) void {
        if (self.ai) |*task| task.cancel(self.d.io);
        self.ai = null;
    }
};

fn handle(d: *Daemon, stream: net.Stream) void {
    const io = d.io;
    defer stream.close(io);

    const rbuf = d.gpa.alloc(u8, wire.max_line) catch return;
    defer d.gpa.free(rbuf);
    var wbuf: [8192]u8 = undefined;
    var reader = stream.reader(io, rbuf);
    var conn: Conn = .{ .d = d, .stream = stream, .writer = stream.writer(io, &wbuf) };
    defer conn.reapers.cancel(io);
    defer conn.cancelAi();

    while (true) {
        // A line that does not fit ends the connection.
        const line = (reader.interface.takeDelimiter('\n') catch return) orelse return;
        dispatch(&conn, line) catch |err| switch (err) {
            error.Quit => return,
            error.OutOfMemory => continue,
        };
    }
}

fn dispatch(conn: *Conn, line: []const u8) error{ Quit, OutOfMemory }!void {
    const d = conn.d;
    const f = wire.split(line);
    const op = f.get(0);
    if (std.mem.eql(u8, op, "s")) {
        try onSuggest(conn, f.get(1), f.get(2), f.get(3), f.get(4));
    } else if (std.mem.eql(u8, op, "x")) {
        try onExecuted(d, f.get(1), f.get(2), f.get(3));
    } else if (std.mem.eql(u8, op, "v")) {
        var buf: [128]u8 = undefined;
        conn.sendLine(std.fmt.bufPrint(&buf, "v\t{s}", .{build_options.version}) catch return);
    } else if (std.mem.eql(u8, op, "stat")) {
        d.history_mutex.lockUncancelable(d.io);
        const entries = d.history.entries.items.len;
        d.history_mutex.unlock(d.io);
        const n = d.requests.load(.monotonic);
        const avg_us = if (n > 0) d.total_ns.load(.monotonic) / n / 1000 else 0;
        const uptime = d.started.untilNow(d.io, .awake).toSeconds();
        var buf: [256]u8 = undefined;
        conn.sendLine(std.fmt.bufPrint(&buf, "stat\t{d}\t{d}\t{d}\t{d}\t{d}", .{
            entries, uptime, n, avg_us, std.c.getpid(),
        }) catch return);
    } else if (std.mem.eql(u8, op, "q")) {
        conn.sendLine("q");
        stop_flag.store(true, .release);
        return error.Quit;
    }
    // Unknown messages are ignored, so old and new versions can talk.
}

/// `expanded_esc` is the line with the shell alias written out ("gco " -> "git checkout ").
/// Empty when there is no alias.
fn onSuggest(conn: *Conn, seq_text: []const u8, cwd_esc: []const u8, buffer_esc: []const u8, expanded_esc: []const u8) error{OutOfMemory}!void {
    const d = conn.d;
    const io = d.io;
    const t0 = Io.Clock.awake.now(io);

    // A newer line makes the old model request useless.
    conn.dropAi();

    const seq = std.fmt.parseInt(u64, seq_text, 10) catch return;
    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cwd = try wire.unescape(arena, cwd_esc);
    const buffer = try wire.unescape(arena, buffer_esc);
    const expanded = if (expanded_esc.len > 0) try wire.unescape(arena, expanded_esc) else buffer;

    var ghost: []const u8 = "";
    var source: []const u8 = "";
    // Field 5 was a ready-made hint text. The list after it replaced it.
    const hints: []const u8 = "";
    var have_hints = false;

    if (d.cfg.suggest_enabled and buffer.len > 0) {
        d.history_mutex.lockUncancelable(io);
        if (d.history.suggest(buffer, cwd)) |cmd| {
            const rest = cmd[buffer.len..];
            // Only the first line. A ghost over many lines is hard to read.
            const one = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
            ghost = arena.dupe(u8, one) catch "";
            source = "history";
        }
        d.history_mutex.unlock(io);

        const spec = specs.complete(expanded);
        have_hints = spec.hint_count > 0;
        if (ghost.len == 0 and spec.ghost.len > 0) {
            ghost = spec.ghost;
            source = "spec";
        }
    }

    var list: menu.Menu = .{};
    if (d.cfg.suggest_enabled and d.cfg.hints and buffer.len > 0) {
        list = try buildMenu(d, arena, cwd, buffer, expanded);
        // A sure guess, like the current branch after "git push origin", is also the grey text.
        if (ghost.len == 0 and list.strong and list.items.len > 0) {
            const first = list.items[0].text;
            if (first.len > list.token_len) {
                ghost = first[list.token_len..];
                source = "smart";
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "s\t{d}\t", .{seq});
    try wire.escape(arena, &out, ghost);
    try out.append(arena, '\t');
    try out.appendSlice(arena, source);
    try out.append(arena, '\t');
    try wire.escape(arena, &out, hints);
    if (list.items.len > 0) {
        // The list: the word length, then kind, text, label and description per row.
        try out.print(arena, "\t{d}", .{list.token_len});
        for (list.items) |item| {
            try out.append(arena, '\t');
            try out.append(arena, @backingInt(item.kind));
            try out.append(arena, '\t');
            try wire.escape(arena, &out, item.text);
            try out.append(arena, '\t');
            try wire.escape(arena, &out, item.display[0..@min(item.display.len, 80)]);
            try out.append(arena, '\t');
            try wire.escape(arena, &out, item.desc[0..@min(item.desc.len, 80)]);
        }
    }
    conn.sendLine(out.items);

    _ = d.requests.fetchAdd(1, .monotonic);
    const elapsed = t0.untilNow(io, .awake).toNanoseconds();
    _ = d.total_ns.fetchAdd(@intCast(@max(elapsed, 0)), .monotonic);

    // Nothing from history or specs: ask the model, if that is allowed.
    if (ghost.len > 0 or have_hints) return;
    if (buffer.len < d.cfg.min_chars or buffer.len > 400) return;
    if (std.mem.indexOfScalar(u8, buffer, '\n') != null) return;
    const provider = d.aiAllowed() orelse return;

    const job = try d.gpa.create(AiJob);
    errdefer d.gpa.destroy(job);
    job.* = .{
        .conn = conn,
        .provider = provider,
        .seq = seq,
        .buffer = try d.gpa.dupe(u8, buffer),
        .cwd = d.gpa.dupe(u8, cwd) catch |err| {
            d.gpa.free(job.buffer);
            return err;
        },
    };
    conn.ai = io.concurrent(aiTask, .{job}) catch {
        job.destroy(d.gpa);
        return;
    };
}

/// Collect the drop-down list for a line. `buffer` is what the user typed,
/// `expanded` is the same with the alias written out.
fn buildMenu(d: *Daemon, arena: Allocator, cwd: []const u8, buffer: []const u8, expanded: []const u8) error{OutOfMemory}!menu.Menu {
    const io = d.io;
    var src: menu.Sources = .{ .io = io, .cwd = cwd, .home = d.paths.home };
    if (menu.needsGitStatus(specs.commands, expanded)) src.git_status = gitStatus(d, arena, cwd);

    // Only the command name needs the PATH list. It is read again once a minute.
    const typing_command = specs.context(expanded).where == .command;
    if (typing_command) {
        d.commands_mutex.lockUncancelable(io);
        const stale = if (d.commands_loaded) |t| t.untilNow(io, .awake).toSeconds() > 60 else true;
        if (stale) {
            d.commands.load(d.gpa, io, d.env.get("PATH") orelse "") catch {};
            d.commands_loaded = Io.Clock.awake.now(io);
        }
        src.commands = d.commands.names;
    }
    var m = menu.build(arena, src, expanded) catch |err| {
        if (typing_command) d.commands_mutex.unlock(io);
        return err;
    };
    if (typing_command) d.commands_mutex.unlock(io);

    // What the user ran before goes on top.
    d.history_mutex.lockUncancelable(io);
    defer d.history_mutex.unlock(io);
    try menu.applyHistory(arena, &m, &d.history, buffer);
    return m;
}

const GitOutcome = union(enum) {
    done: ?[]u8,
    timeout: Io.Cancelable!void,
};

fn runGitStatus(arena: Allocator, io: Io, cwd: []const u8) ?[]u8 {
    const res = std.process.run(arena, io, .{
        .argv = &.{ "git", "--no-optional-locks", "-C", cwd, "status", "--porcelain", "-z" },
        .stdout_limit = .limited(512 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return null;
    return switch (res.term) {
        .exited => |code| if (code == 0) res.stdout else null,
        else => null,
    };
}

/// "git status" for `cwd`, or null. A big repo must not slow typing down:
/// we wait a short time only, and keep the answer for two seconds.
fn gitStatus(d: *Daemon, arena: Allocator, cwd: []const u8) ?[]const u8 {
    const io = d.io;
    if (cwd.len == 0 or cwd[0] != '/') return null;
    {
        d.git_mutex.lockUncancelable(io);
        defer d.git_mutex.unlock(io);
        if (d.git_at) |t| {
            if (std.mem.eql(u8, d.git_cwd, cwd) and t.untilNow(io, .awake).toMilliseconds() < 2000)
                return arena.dupe(u8, d.git_text) catch null;
        }
    }

    var queue: [2]GitOutcome = undefined;
    var select: Io.Select(GitOutcome) = .init(io, &queue);
    defer select.cancelDiscard();
    select.concurrent(.done, runGitStatus, .{ arena, io, cwd }) catch return null;
    select.async(.timeout, Io.sleep, .{ io, .fromMilliseconds(250), .awake });
    const text = switch (select.await() catch return null) {
        .done => |t| t orelse return null,
        .timeout => return null,
    };

    d.git_mutex.lockUncancelable(io);
    defer d.git_mutex.unlock(io);
    const cwd_copy = d.gpa.dupe(u8, cwd) catch return text;
    const text_copy = d.gpa.dupe(u8, text) catch {
        d.gpa.free(cwd_copy);
        return text;
    };
    d.gpa.free(d.git_cwd);
    d.gpa.free(d.git_text);
    d.git_cwd = cwd_copy;
    d.git_text = text_copy;
    d.git_at = Io.Clock.awake.now(io);
    return text;
}

const AiJob = struct {
    conn: *Conn,
    provider: *const config.Provider,
    seq: u64,
    buffer: []u8,
    cwd: []u8,

    fn destroy(self: *AiJob, gpa: Allocator) void {
        gpa.free(self.buffer);
        gpa.free(self.cwd);
        gpa.destroy(self);
    }
};

fn aiTask(job: *AiJob) void {
    const d = job.conn.d;
    const io = d.io;
    defer job.destroy(d.gpa);

    // Wait until the user stops typing. A new key cancels this task.
    io.sleep(.fromMilliseconds(d.cfg.debounce_ms), .awake) catch return;

    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var recent_buf: [5][]const u8 = undefined;
    d.history_mutex.lock(io) catch return;
    const n = d.history.recent(&recent_buf);
    var recent: [5][]const u8 = undefined;
    var ok = true;
    for (recent_buf[0..n], 0..) |cmd, i| {
        recent[i] = arena.dupe(u8, cmd) catch {
            ok = false;
            break;
        };
    }
    d.history_mutex.unlock(io);
    if (!ok) return;

    const user = prompt.userSuggest(arena, job.buffer, job.cwd, recent[0..n]) catch return;
    var collector: llm.Collector = .{ .gpa = d.gpa, .limit = 2048 };
    defer collector.deinit();
    var diag: llm.Diag = .{};
    d.engine.generate(job.provider, .{
        .system = prompt.system_suggest,
        .messages = &.{.{ .role = .user, .content = user }},
        .max_tokens = 60,
        .fast = true,
        .start_timeout_ms = 8_000,
    }, collector.sink(), &diag) catch return;

    const suffix = prompt.suffixFor(job.buffer, collector.list.items) orelse return;
    var out: std.ArrayList(u8) = .empty;
    out.print(arena, "a\t{d}\t", .{job.seq}) catch return;
    wire.escape(arena, &out, suffix) catch return;
    job.conn.sendLine(out.items);
}

fn onExecuted(d: *Daemon, exit_text: []const u8, cwd_esc: []const u8, cmd_esc: []const u8) error{OutOfMemory}!void {
    const io = d.io;
    // 127 is "command not found": a typo, not something to suggest again.
    const exit_code = std.fmt.parseInt(i32, exit_text, 10) catch 0;
    if (exit_code == 127) return;

    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try wire.unescape(arena, cwd_esc);
    const cmd = try wire.unescape(arena, cmd_esc);
    if (!History.wanted(cmd)) return;

    // A command with a secret in it is never stored or suggested.
    const clean = try redact.redact(arena, cmd);
    if (!std.mem.eql(u8, clean, cmd)) return;

    d.history_mutex.lockUncancelable(io);
    defer d.history_mutex.unlock(io);
    try d.history.add(cmd, cwd);
    if (d.history_file) |file| {
        var line: std.ArrayList(u8) = .empty;
        try wire.escape(arena, &line, cwd);
        try line.append(arena, '\t');
        try wire.escape(arena, &line, cmd);
        try line.append(arena, '\n');
        file.writeStreamingAll(io, line.items) catch {};
    }
}

fn loadHistory(d: *Daemon) !void {
    const io = d.io;
    const gpa = d.gpa;
    const cwd = Io.Dir.cwd();

    // The shell's own history first, so our newer records win.
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const zsh_path = if (d.env.get("HISTFILE")) |p| (if (p.len > 0) p else null) else null;
    const zsh_file = zsh_path orelse
        (std.fmt.bufPrint(&path_buf, "{s}/.zsh_history", .{d.paths.home}) catch "");
    if (zsh_file.len > 0) {
        if (readTail(io, gpa, zsh_file, max_history_bytes)) |text| {
            defer gpa.free(text);
            try d.history.importZsh(text);
        } else |_| {}
    }

    if (readTail(io, gpa, d.paths.history_file, max_history_bytes)) |text| {
        defer gpa.free(text);
        const kept = tail(text, max_history_lines);
        var lines = std.mem.splitScalar(u8, kept, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const f = wire.split(line);
            if (f.len < 2) continue;
            const c = try wire.unescape(gpa, f.get(0));
            defer gpa.free(c);
            const cmd = try wire.unescape(gpa, f.get(1));
            defer gpa.free(cmd);
            try d.history.add(cmd, c);
        }
        // The file grew too big: keep only the newest part.
        if (kept.len < text.len or text.len == max_history_bytes) {
            cwd.writeFile(io, .{
                .sub_path = d.paths.history_file,
                .data = kept,
                .flags = .{ .permissions = @fromBackingInt(@intCast(0o600)) },
            }) catch {};
        }
    } else |_| {}

    const path_z = try gpa.dupeSentinel(u8, d.paths.history_file, 0);
    defer gpa.free(path_z);
    const fd = posix.openat(cwd.handle, path_z, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, 0o600) catch return;
    d.history_file = .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// Read a file. When it is bigger than `max`, read only the end, from a full line on.
fn readTail(io: Io, gpa: Allocator, path: []const u8, max: usize) ![]u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    const want: usize = @intCast(@min(size, max));
    const buf = try gpa.alloc(u8, want);
    errdefer gpa.free(buf);
    const got = try file.readPositionalAll(io, buf, size - want);
    if (size <= max) return gpa.realloc(buf, got);
    // We started in the middle of a line. Drop that piece.
    const nl = std.mem.indexOfScalar(u8, buf[0..got], '\n') orelse got - 1;
    std.mem.copyForwards(u8, buf, buf[nl + 1 .. got]);
    return gpa.realloc(buf, got - nl - 1);
}

/// Keep the plugin copy on disk the same as the one inside this program.
/// After an upgrade the next shell gets the new plugin.
pub fn writePlugin(io: Io, paths: *const Paths, gpa: Allocator) !void {
    const script = @embedFile("djehuty.zsh");
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, paths.state_dir);
    // Shells source this file. Never write it into a folder that is not ours.
    try cwd.setFilePermissions(io, paths.state_dir, @fromBackingInt(@intCast(0o700)), .{});
    if (cwd.readFileAlloc(io, paths.plugin_file, gpa, .limited(1 << 20))) |current| {
        defer gpa.free(current);
        if (std.mem.eql(u8, current, script)) return;
    } else |_| {}
    var file = try cwd.createFileAtomic(io, paths.plugin_file, .{
        .replace = true,
        .permissions = @fromBackingInt(@intCast(0o600)),
    });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, script, 0);
    try file.replace(io);
}

/// The last `max_lines` lines of `text`.
fn tail(text: []const u8, max_lines: usize) []const u8 {
    var count: usize = 0;
    var i = text.len;
    while (i > 0) {
        i -= 1;
        if (text[i] == '\n' and i + 1 < text.len) {
            count += 1;
            if (count == max_lines) return text[i + 1 ..];
        }
    }
    return text;
}

test "tail keeps the newest lines" {
    try std.testing.expectEqualStrings("c\nd\n", tail("a\nb\nc\nd\n", 2));
    try std.testing.expectEqualStrings("a\nb\n", tail("a\nb\n", 5));
    try std.testing.expectEqualStrings("b", tail("a\nb", 1));
    try std.testing.expectEqualStrings("", tail("", 3));
}

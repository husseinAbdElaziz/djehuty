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
const menu = @import("menu.zig");
const paths_mod = @import("paths.zig");
const Paths = paths_mod.Paths;
const plugin = @import("plugin.zig");
const wire = @import("wire.zig");
const GitCache = @import("daemon/git_status.zig").Cache;
const store = @import("daemon/store.zig");
const suggest = @import("daemon/suggest.zig");

var stop_flag: std.atomic.Value(bool) = .init(false);

fn onSignal(_: posix.SIG) callconv(.c) void {
    stop_flag.store(true, .release);
}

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
    git: GitCache = .{},

    group: Io.Group = .init,
    started: Io.Timestamp,
    requests: std.atomic.Value(u64) = .init(0),
    total_ns: std.atomic.Value(u64) = .init(0),

    /// May the model see what the user types?
    pub fn aiAllowed(self: *const Daemon) ?*const config.Provider {
        if (!self.cfg.suggest_enabled or !self.cfg.suggest_ai) return null;
        const p = self.cfg.active() orelse return null;
        // A cloud provider only sees key presses when the user said yes.
        if (!p.isLocal() and !self.cfg.cloud_suggestions) return null;
        return p;
    }
};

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
    // What the daemon creates is for the owner only, from the first moment on.
    _ = std.c.umask(0o077);

    const cwd = Io.Dir.cwd();
    // Only the owner may see the socket and the history.
    try paths.makeStateDir(io);
    plugin.write(io, paths, gpa) catch {};

    // One daemon at a time. The lock goes away when the process ends.
    const lock = try cwd.createFile(io, paths.lock_file, .{ .truncate = false, .permissions = paths_mod.private_file });
    defer lock.close(io);
    if (!try lock.tryLock(io, .exclusive)) return error.AlreadyRunning;

    const addr = net.UnixAddress.init(paths.socket) catch return error.SetupFailed;
    cwd.deleteFile(io, paths.socket) catch {};
    var server = try addr.listen(io, .{});
    defer cwd.deleteFile(io, paths.socket) catch {};
    defer server.deinit(io);
    cwd.setFilePermissions(io, paths.socket, paths_mod.private_file, .{}) catch {};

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
    defer d.git.deinit(gpa, io);
    defer d.engine.deinit();

    store.loadHistory(&d) catch {};
    defer if (d.history_file) |f| f.close(io);

    // Let go of the folder the first shell was in. Its disk could not be ejected otherwise.
    // All our paths are full paths, and HISTFILE was read above.
    if (detach) std.process.setCurrentPath(io, "/") catch {};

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

pub const Conn = struct {
    d: *Daemon,
    stream: net.Stream,
    writer: net.Stream.Writer,
    write_mutex: Io.Mutex = .init,
    ai: ?Io.Future(void) = null,
    /// Tasks that wait for a stopped model request to really end.
    reapers: Io.Group = .init,

    pub fn sendLine(self: *Conn, line: []const u8) void {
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
    pub fn dropAi(self: *Conn) void {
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
        // The shell shows only the answer to its newest line. Skip the ones typed over.
        if (std.mem.startsWith(u8, line, "s\t") and wire.suggestWaits(reader.interface.buffered())) continue;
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
        try suggest.onSuggest(conn, f.get(1), f.get(2), f.get(3), f.get(4));
    } else if (std.mem.eql(u8, op, "x")) {
        try store.onExecuted(d, f.get(1), f.get(2), f.get(3));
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

//! The background process. It keeps the history in memory and the model warm,
//! so a key press is cheap. Shells talk to it over a unix socket, see wire.zig.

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
const platform = @import("platform.zig");
const plugin = @import("plugin.zig");
const Stats = @import("stats.zig").Stats;
const windows = @import("windows.zig");
const wire = @import("wire.zig");
const FsCache = @import("fscache.zig").FsCache;
const Ai = @import("daemon/ai.zig").Ai;
const commit = @import("daemon/commit.zig");
const counts = @import("daemon/counts.zig");
const GitCache = @import("daemon/git_status.zig").Cache;
const Sessions = @import("daemon/sessions.zig").Sessions;
const learn = @import("daemon/learn.zig");
const store = @import("daemon/store.zig");
const suggest = @import("daemon/suggest.zig");

/// Seconds before we read PATH again.
const commands_keep_s = 60;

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
    /// What each open shell ran last. Guarded by `history_mutex`.
    sessions: Sessions = .{},

    /// Program names from PATH, for the menu.
    commands: menu.CommandIndex = .{},
    commands_mutex: Io.Mutex = .init,
    commands_loaded: ?Io.Timestamp = null,
    /// True while PATH is read in the background.
    commands_busy: bool = false,
    commands_ready: Io.Condition = .init,

    stop: Io.Event = .unset,

    /// The last "git status". Typing a file name needs it on every key.
    git: GitCache = .{},
    /// Files and folder listings the menu needs on every key.
    fs: FsCache,
    /// Commit messages the model already wrote.
    ready: commit.Ready = .{},
    /// What the user accepted, per day. Only numbers.
    stats: Stats = .{},
    stats_mutex: Io.Mutex = .init,
    /// One writer at a time for the files in `specs_dir`.
    learn_mutex: Io.Mutex = .init,
    /// The tools whose man page we already asked for. Guarded by `asked_mutex`.
    /// A key press reads this, so it must not wait for `learn_mutex` and a file.
    asked_mutex: Io.Mutex = .init,
    man_asked: [256]u64 = undefined,
    man_asked_n: usize = 0,

    group: Io.Group = .init,
    started: Io.Timestamp,
    requests: std.atomic.Value(u64) = .init(0),
    total_ns: std.atomic.Value(u64) = .init(0),

    /// The model for inline suggestions. Null when none is allowed.
    pub fn aiAllowed(self: *const Daemon) ?*const config.Provider {
        if (!self.cfg.suggest_enabled or !self.cfg.suggest_ai) return null;
        const p = self.cfg.active() orelse return null;
        if (p.kind == .none) return null;
        // A cloud only sees what you type if you turned that on.
        if (!p.isLocal() and !self.cfg.cloud_suggestions) return null;
        return p;
    }

    /// The program names for the menu. Call with `commands_mutex` held.
    /// Reading PATH is too slow for a key press, so this returns the old names while
    /// a task reads PATH again. Only the first call waits.
    pub fn commandNames(self: *Daemon) []const []const u8 {
        const io = self.io;
        const old = if (self.commands_loaded) |t| t.untilNow(io, .awake).toSeconds() > commands_keep_s else true;
        if (old and !self.commands_busy) {
            self.commands_busy = true;
            self.group.concurrent(io, readCommands, .{self}) catch {
                self.commands_busy = false;
            };
        }
        while (self.commands_loaded == null and self.commands_busy) self.commands_ready.waitUncancelable(io, &self.commands_mutex);
        return self.commands.names;
    }

    fn readCommands(self: *Daemon) void {
        const io = self.io;
        const fresh = menu.CommandIndex.scan(self.gpa, io, self.env.get("PATH") orelse "") catch null;
        self.commands_mutex.lockUncancelable(io);
        defer self.commands_mutex.unlock(io);
        if (fresh) |index| {
            self.commands.deinit();
            self.commands = index;
        }
        self.commands_loaded = Io.Clock.awake.now(io);
        self.commands_busy = false;
        self.commands_ready.broadcast(io);
    }
};

/// Runs until it's told to stop. `detach` separates it from the terminal.
pub fn run(
    gpa: Allocator,
    io: Io,
    env: *const EnvMap,
    paths: *const Paths,
    cfg: *const config.Config,
    /// The config file as it was when `cfg` was read.
    config_then: ConfigStamp,
    detach: bool,
) !void {
    if (!platform.is_windows) {
        if (detach) _ = std.c.setsid();
        // New files are only for the owner.
        _ = std.c.umask(0o077);
    }

    const cwd = Io.Dir.cwd();
    // Only the owner may see the socket and the history.
    try paths.makeStateDir(io);
    plugin.write(io, paths, gpa) catch {};

    // One daemon at a time. The lock goes away when the process ends.
    const lock = try cwd.createFile(io, paths.lock_file, .{ .truncate = false, .permissions = paths_mod.private_file });
    defer lock.close(io);
    // A daemon that's stopping can hold the lock a bit longer than its socket, so wait.
    var tries: usize = 0;
    while (!try lock.tryLock(io, .exclusive)) : (tries += 1) {
        if (tries == 30) return error.AlreadyRunning;
        if (cwd.access(io, paths.socket, .{})) return error.AlreadyRunning else |_| {}
        try io.sleep(.fromMilliseconds(100), .awake);
    }

    const addr = paths_mod.socketAddress(paths.socket) catch return error.SetupFailed;
    cwd.deleteFile(io, paths.socket) catch {};
    var server = try addr.listen(io, .{});
    defer cwd.deleteFile(io, paths.socket) catch {};
    defer server.deinit(io);
    // Zig can't do this on Windows yet, it panics. The folder there is private already.
    if (!platform.is_windows) cwd.setFilePermissions(io, paths.socket, paths_mod.private_file, .{}) catch {};

    var d: Daemon = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .paths = paths,
        .cfg = cfg,
        .engine = llm.Engine.init(gpa, io, env, cfg),
        .history = History.init(gpa),
        .fs = .{ .gpa = gpa },
        .started = Io.Clock.awake.now(io),
    };
    defer d.history.deinit();
    defer d.sessions.deinit(gpa);
    defer d.commands.deinit();
    defer d.git.deinit(gpa, io);
    defer d.fs.deinit();
    defer d.ready.deinit(gpa);
    defer d.stats.deinit(gpa);
    defer d.engine.deinit();
    // Tasks use everything above, so stop them first when something below fails.
    errdefer d.group.cancel(io);

    store.loadHistory(&d) catch {};
    store.openFile(&d);
    counts.load(&d);
    defer if (d.history_file) |f| f.close(io);
    // Read PATH now, so it's ready before the first key press.
    {
        d.commands_mutex.lockUncancelable(io);
        defer d.commands_mutex.unlock(io);
        d.commands_busy = true;
        d.group.concurrent(io, Daemon.readCommands, .{&d}) catch {
            d.commands_busy = false;
        };
    }

    // Leave the folder of the first shell, or its disk can't be ejected.
    // All our paths are full paths, and we already read HISTFILE above.
    if (platform.is_windows) {
        // Windows looks for programs in the current folder first, so use one that's ours.
        try windows.setCurrentDir(paths.state_dir);
    } else {
        if (detach) std.process.setCurrentPath(io, "/") catch {};

        const act: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 };
        posix.sigaction(.INT, &act, null);
        posix.sigaction(.TERM, &act, null);
        const ign: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
        posix.sigaction(.PIPE, &ign, null);
        posix.sigaction(.HUP, &ign, null);
    }

    var accept_task = try io.concurrent(acceptLoop, .{ &d, &server });
    // "djehuty daemon stop" wakes this right away. A signal can take a second.
    while (!stop_flag.load(.acquire)) {
        d.stop.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => break,
        };
        // Stop when the config changes. The next key press starts a daemon with the new one.
        // Otherwise turning off cloud suggestions would do nothing until a restart.
        if (!std.meta.eql(config_then, configStamp(io, paths.config_file))) break;
    }
    // From here on new clients shouldn't find us.
    cwd.deleteFile(io, paths.socket) catch {};
    // A task can be stuck in a call we can't interrupt, so exit anyway.
    if (std.Thread.spawn(.{}, exitLater, .{})) |t| t.detach() else |_| {}
    // A task that missed the cancel sees this after its current message.
    stop_flag.store(true, .release);
    accept_task.cancel(io);
    d.group.cancel(io);
}

/// Enough to see that a file changed. Null when there's no file.
pub const ConfigStamp = ?struct { inode: Io.File.INode, size: u64, mtime_ns: i96 };

pub fn configStamp(io: Io, path: []const u8) ConfigStamp {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .inode = st.inode, .size = st.size, .mtime_ns = st.mtime.nanoseconds };
}

fn exitLater() void {
    if (platform.is_windows) {
        windows.sleep(2000);
        std.process.exit(0);
    }
    const two_seconds: std.c.timespec = .{ .sec = 2, .nsec = 0 };
    _ = std.c.nanosleep(&two_seconds, null);
    std.process.exit(0);
}

fn acceptLoop(d: *Daemon, server: *net.Server) void {
    while (true) {
        const stream = server.accept(d.io) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                // For example too many open files. Wait a bit and try again.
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
    ai: Ai = .{},
    /// Tasks that wait for stopped model requests to really end.
    reapers: Io.Group = .init,
    /// The last folder, and how much of it is the project path.
    root_cwd: []u8 = &.{},
    root_len: usize = 0,

    pub fn sendLine(self: *Conn, line: []const u8) void {
        const io = self.d.io;
        self.write_mutex.lockUncancelable(io);
        defer self.write_mutex.unlock(io);
        const w = &self.writer.interface;
        sendInner(w, line) catch {
            // Cancel is only reported once, so put it back for the read loop.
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

    /// Stops a model request without waiting for it.
    /// A slow DNS lookup can't be interrupted, and typing shouldn't wait for it.
    pub fn reap(self: *Conn, fut: Io.Future(void)) void {
        const io = self.d.io;
        self.reapers.concurrent(io, stopTask, .{ io, fut }) catch {
            var f = fut;
            f.cancel(io);
        };
    }

    fn stopTask(io: Io, fut: Io.Future(void)) void {
        var f = fut;
        f.cancel(io);
    }

    /// The git project around `cwd`, or empty.
    /// Cached, because the folder can't change while you type a line.
    /// The plugin reconnects after every command, so this can't get old.
    pub fn rootFor(self: *Conn, cwd: []const u8) []const u8 {
        if (self.root_cwd.len == 0 or !std.mem.eql(u8, self.root_cwd, cwd)) {
            const len = menu.projectRoot(self.d.io, cwd).len;
            const copy = self.d.gpa.dupe(u8, cwd) catch return cwd[0..len];
            self.d.gpa.free(self.root_cwd);
            self.root_cwd = copy;
            self.root_len = len;
        }
        return cwd[0..self.root_len];
    }

    fn close(self: *Conn) void {
        self.ai.close(self);
        self.d.gpa.free(self.root_cwd);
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
    defer conn.close();

    while (true) {
        // A line that's too long ends the connection. So does one without its end: it was cut.
        const whole = reader.interface.takeDelimiterInclusive('\n') catch return;
        const line = whole[0 .. whole.len - 1];
        // The shell only shows the answer to its newest line, so skip the older ones.
        if (std.mem.startsWith(u8, line, "s\t") and wire.suggestWaits(reader.interface.buffered())) continue;
        dispatch(&conn, line) catch |err| switch (err) {
            error.Quit => return,
            error.OutOfMemory => {},
        };
        if (stop_flag.load(.acquire)) return;
    }
}

fn dispatch(conn: *Conn, line: []const u8) error{ Quit, OutOfMemory }!void {
    const d = conn.d;
    const f = wire.split(line);
    const op = f.get(0);
    if (std.mem.eql(u8, op, "s")) {
        try suggest.onSuggest(conn, f.get(1), f.get(2), f.get(3), f.get(4), f.get(5), f.get(6));
    } else if (std.mem.eql(u8, op, "x")) {
        try store.onExecuted(d, f.get(1), f.get(2), f.get(3), f.get(4));
        learn.onExecuted(d, f.get(1), f.get(2), f.get(3), f.get(5));
    } else if (std.mem.eql(u8, op, "k")) {
        try counts.onCounts(d, f.get(1), f.get(2));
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
            entries, uptime, n, avg_us, if (platform.is_windows) std.os.windows.GetCurrentProcessId() else std.c.getpid(),
        }) catch return);
    } else if (std.mem.eql(u8, op, "q")) {
        conn.sendLine("q");
        stop_flag.store(true, .release);
        d.stop.set(d.io);
        return error.Quit;
    }
    // Ignore unknown messages, so old and new versions can talk.
}

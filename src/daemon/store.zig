//! The history on disk: load it at start, add each command the user runs.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;

const Daemon = @import("../daemon.zig").Daemon;
const Format = @import("../history/import.zig").Format;
const Known = @import("../history/import.zig").Known;
const Lines = @import("../history/lines.zig").Lines;
const History = @import("../history.zig").History;
const menu = @import("../menu.zig");
const platform = @import("../platform.zig");
const redact = @import("../redact.zig");
const wire = @import("../wire.zig");
const Paths = @import("../paths.zig").Paths;
const plugin = @import("../plugin.zig");
const files = @import("../files.zig");
const TestDir = @import("../test_dir.zig").TestDir;

/// Max lines in our own history file.
const max_lines = 20_000;
/// We don't store a longer shell name.
const max_session = 32;
const max_bytes = 32 * 1024 * 1024;

/// `cwd_esc` is the folder the command was typed in, `session` is the name of the shell.
pub fn onExecuted(d: *Daemon, exit_text: []const u8, cwd_esc: []const u8, cmd_esc: []const u8, session: []const u8) error{OutOfMemory}!void {
    const io = d.io;
    // 127 is "command not found", so it's a typo.
    const exit_code = std.fmt.parseInt(i32, exit_text, 10) catch 0;
    if (exit_code == 127) return;

    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try wire.unescape(arena, cwd_esc);
    const cmd = try wire.unescape(arena, cmd_esc);
    // Never store a command with a secret in it.
    const kept = History.wanted(cmd) and !try redact.hasSecret(arena, cmd);
    const root = menu.projectRoot(io, cwd);

    d.history_mutex.lockUncancelable(io);
    defer d.history_mutex.unlock(io);
    if (!kept) {
        // We didn't keep this command, so we don't know what comes after it either.
        return d.sessions.set(d.gpa, session, null, 0);
    }
    const before = d.sessions.last(session, d.history.epoch);
    const id = try d.history.record(.{ .cmd = cmd, .cwd = cwd, .root = root, .prev = before });
    try d.sessions.set(d.gpa, session, id, d.history.epoch);
    if (d.history_file) |file| {
        var line: std.ArrayList(u8) = .empty;
        try wire.escape(arena, &line, cwd);
        try wire.field(arena, &line, cmd);
        try wire.field(arena, &line, if (session.len <= max_session) session else "");
        try line.append(arena, '\n');
        file.writeStreamingAll(io, line.items) catch {};
    }
}

/// One line of our own file.
const Line = struct {
    cwd: []const u8,
    cmd: []const u8,
    session: []const u8,

    /// Null for a line that isn't a command.
    fn parse(arena: Allocator, line: []const u8) Allocator.Error!?Line {
        if (line.len == 0) return null;
        const f = wire.split(line);
        if (f.len < 2) return null;
        return .{
            .cwd = try wire.unescape(arena, f.get(0)),
            .cmd = std.mem.trimEnd(u8, try wire.unescape(arena, f.get(1)), " \t\r\n"),
            .session = f.get(2),
        };
    }
};

/// HISTFILE from the zsh plugin, or null when it isn't the full history.
/// The macOS Terminal gives each tab its own small file, which ends with "historynew".
pub fn zshHistfile(env: *const EnvMap) ?[]const u8 {
    const path = env.get("HISTFILE") orelse return null;
    if (path.len == 0 or std.mem.endsWith(u8, path, ".historynew")) return null;
    return path;
}

pub fn loadHistory(d: *Daemon) !void {
    const io = d.io;
    const gpa = d.gpa;
    const cwd = Io.Dir.cwd();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Only for one line.
    var line_arena = std.heap.ArenaAllocator.init(gpa);
    defer line_arena.deinit();

    // Our own file. It also has the folder and the shell.
    shorten(io, gpa, d.paths.history_file) catch {};
    var ours: ?Lines = Lines.open(io, gpa, d.paths.history_file, max_bytes) catch null;
    defer if (ours) |*lines| lines.deinit();
    var known: Known = .{};
    defer known.deinit(gpa);
    if (ours) |*lines| {
        while (try lines.next()) |text| {
            _ = line_arena.reset(.retain_capacity);
            if (try Line.parse(line_arena.allocator(), text)) |line| try known.add(gpa, line.cmd);
        }
        try lines.rewind();
    }

    d.history.beginLoad();
    defer d.history.endLoad();

    // Load the shell's own history first, it goes further back.
    // Skip the runs that our file has too, so nothing counts twice.
    if (platform.is_windows) {
        try loadPowerShell(d, &known);
    } else {
        // Without a path from a plugin, use the one we saved.
        var bash_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const bash_file: []const u8 = d.env.get("DJEHUTY_BASH_HISTFILE") orelse
            cwd.readFile(io, d.paths.bash_histfile, &bash_buf) catch "";
        var zsh_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const zsh_file: []const u8 = given: {
            // With "export HISTFILE" in bash, HISTFILE is the bash file.
            if (zshHistfile(d.env)) |path| if (!std.mem.eql(u8, path, bash_file)) break :given path;
            const saved = cwd.readFile(io, d.paths.zsh_histfile, &zsh_buf) catch "";
            if (saved.len > 0) break :given saved;
            break :given std.fmt.bufPrint(&zsh_buf, "{s}/.zsh_history", .{d.paths.home}) catch "";
        };
        if (std.fs.path.isAbsolute(zsh_file)) {
            try importFile(d, zsh_file, .zsh, &known);
        }
        if (std.fs.path.isAbsolute(bash_file) and !std.mem.eql(u8, bash_file, zsh_file)) {
            try importFile(d, bash_file, .bash, &known);
        }
    }

    // The previous command is per shell. Old lines have no shell, so use the line before.
    var last_of: std.StringHashMapUnmanaged(?u32) = .empty;
    var roots: std.StringHashMapUnmanaged([]const u8) = .empty;
    var last_any: ?u32 = null;
    var epoch = d.history.epoch;
    while (if (ours) |*lines| try lines.next() else null) |text| {
        _ = line_arena.reset(.retain_capacity);
        const line = try Line.parse(line_arena.allocator(), text) orelse continue;
        const root = try roots.getOrPut(arena, line.cwd);
        if (!root.found_existing) {
            root.key_ptr.* = try arena.dupe(u8, line.cwd);
            root.value_ptr.* = menu.projectRoot(io, root.key_ptr.*);
        }
        const prev = if (line.session.len > 0) last_of.get(line.session) orelse null else last_any;
        const id = try d.history.record(.{ .cmd = line.cmd, .cwd = line.cwd, .root = root.value_ptr.*, .prev = prev });
        if (d.history.epoch != epoch) {
            // The history dropped its older half, so the numbers we hold are wrong now.
            epoch = d.history.epoch;
            last_of.clearRetainingCapacity();
        }
        last_any = id;
        if (line.session.len > 0) {
            const last = try last_of.getOrPut(arena, line.session);
            if (!last.found_existing) last.key_ptr.* = try arena.dupe(u8, line.session);
            last.value_ptr.* = id;
        }
    }
}

/// Opens our own file, to add each command that runs. Also when loading failed.
pub fn openFile(d: *Daemon) void {
    d.history_file = openToAppend(d.io, d.paths.history_file) catch null;
}

/// A file that isn't there is fine.
fn importFile(d: *Daemon, path: []const u8, format: Format, known: *Known) !void {
    var lines = Lines.open(d.io, d.gpa, path, max_bytes) catch return;
    defer lines.deinit();
    try d.history.import(&lines, format, known);
}

/// Keeps only the newest part of our own file when it got too big.
fn shorten(io: Io, gpa: Allocator, path: []const u8) !void {
    var n: usize = 0;
    {
        var lines = try Lines.open(io, gpa, path, max_bytes);
        defer lines.deinit();
        while (try lines.next()) |_| n += 1;
        // One more, because there's an empty line after the last newline.
        if (n <= max_lines + 1 and !lines.isCut()) return;
    }
    const file = try readTail(io, gpa, path, max_bytes);
    defer gpa.free(file.text);
    const kept = tail(file.text, max_lines);
    if (kept.len < file.text.len or file.cut) try files.writePrivate(io, path, kept, true);
}

fn loadPowerShell(d: *Daemon, known: *Known) !void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = Io.Dir.cwd().readFile(d.io, d.paths.zsh_histfile, &buf) catch return;
    if (!std.fs.path.isAbsolute(path)) return;
    try importFile(d, path, .powershell, known);
}

fn openToAppend(io: Io, path: []const u8) !Io.File {
    if (platform.is_windows) {
        // Only the daemon writes to this file, so we can start at its end.
        const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        errdefer file.close(io);
        var writer: Io.File.Writer = .initStreaming(file, io, &.{});
        try writer.seekTo(try file.length(io));
        return file;
    }
    const fd = try posix.openat(Io.Dir.cwd().handle, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, 0o600);
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

const Tail = struct {
    /// Caller frees.
    text: []u8,
    /// True when the file was too big and we skipped its start.
    cut: bool,
};

/// Reads at most the last `max` bytes, from a full line on.
fn readTail(io: Io, gpa: Allocator, path: []const u8, max: usize) !Tail {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    const want: usize = @intCast(@min(size, max));
    const buf = try gpa.alloc(u8, want);
    errdefer gpa.free(buf);
    const got = try file.readPositionalAll(io, buf, size - want);
    if (size <= max) return .{ .text = try gpa.realloc(buf, got), .cut = false };
    // We started in the middle of a line, so drop that part.
    const start = if (std.mem.indexOfScalar(u8, buf[0..got], '\n')) |nl| nl + 1 else got;
    std.mem.copyForwards(u8, buf, buf[start..got]);
    return .{ .text = try gpa.realloc(buf, got - start), .cut = true };
}

/// The last `max` lines of `text`.
pub fn tail(text: []const u8, max: usize) []const u8 {
    var count: usize = 0;
    var i = text.len;
    while (i > 0) {
        i -= 1;
        if (text[i] == '\n' and i + 1 < text.len) {
            count += 1;
            if (count == max) return text[i + 1 ..];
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

test "the history file of a macOS Terminal tab isn't the zsh history" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(null, zshHistfile(&env));
    try env.put("HISTFILE", "");
    try testing.expectEqual(null, zshHistfile(&env));
    try env.put("HISTFILE", "/Users/me/.zsh_sessions/A1.historynew");
    try testing.expectEqual(null, zshHistfile(&env));
    try env.put("HISTFILE", "/Users/me/.my_history");
    try testing.expectEqualStrings("/Users/me/.my_history", zshHistfile(&env).?);
}

test "a new line goes to the end of the history file" {
    const io = testing.io;
    var dir = try TestDir.init();
    defer dir.deinit();
    const path = try dir.path("history");
    // The first time there is no file yet.
    for ([_][]const u8{ "one\n", "two\n" }) |line| {
        const file = try openToAppend(io, path);
        defer file.close(io);
        try file.writeStreamingAll(io, line);
    }
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("one\ntwo\n", try Io.Dir.cwd().readFile(io, path, &buf));
}

test "the daemon keeps its history after a restart" {
    if (!platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = platform.plainSlashes(try tmp.dir.realPathFileAlloc(io, ".", arena));
    var env = std.process.Environ.Map.init(arena);
    try env.put("USERPROFILE", root);
    const paths = try Paths.init(arena, &env);
    const cfg: @import("../config.zig").Config = .{};

    try tmp.dir.writeFile(io, .{ .sub_path = "ps.txt", .data = "docker compose up -d\r\nlogin --password hunter22222\r\n" });
    // Twice, because the first start makes the files.
    for (0..2) |round| {
        try paths.makeStateDir(io);
        try plugin.write(io, &paths, gpa);
        try files.writeChanged(gpa, io, paths.zsh_histfile, try std.fmt.allocPrint(arena, "{s}/ps.txt", .{root}));
        var d: Daemon = .{
            .gpa = gpa,
            .io = io,
            .env = &env,
            .paths = &paths,
            .cfg = &cfg,
            .engine = @import("../llm.zig").Engine.init(gpa, io, &env, &cfg),
            .history = History.init(gpa),
            .fs = .{ .gpa = gpa },
            .started = Io.Clock.awake.now(io),
        };
        defer d.engine.deinit();
        defer d.history.deinit();
        defer d.sessions.deinit(gpa);
        defer d.stats.deinit(gpa);
        try loadHistory(&d);
        openFile(&d);
        defer d.history_file.?.close(io);
        // The line with the password isn't imported.
        try testing.expectEqual(1 + round * 2, d.history.entries.items.len);
        try onExecuted(&d, "0", root, "zig build", "7");
        try onExecuted(&d, "0", root, if (round == 0) "zig fmt src" else "echo last", "7");
        try @import("counts.zig").onCounts(&d, "9", "history:1:5");
    }
    const text = try Io.Dir.cwd().readFileAlloc(io, paths.history_file, arena, .limited(4096));
    // The second start added its lines at the end.
    try testing.expectEqual(4, std.mem.count(u8, text, "\n"));
    try testing.expect(std.mem.indexOf(u8, text, "echo last").? > std.mem.indexOf(u8, text, "zig fmt src").?);
    try Io.Dir.cwd().access(io, paths.stats_file, .{});
}

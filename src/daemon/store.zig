//! The history on disk: load it at start, add each command the user runs.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;

const Daemon = @import("../daemon.zig").Daemon;
const History = @import("../history.zig").History;
const menu = @import("../menu.zig");
const private_file = @import("../paths.zig").private_file;
const redact = @import("../redact.zig");
const wire = @import("../wire.zig");

/// Keep at most this many lines in our own history file.
const max_lines = 20_000;
/// A shell name longer than this is not stored.
const max_session = 32;
const max_bytes = 32 * 1024 * 1024;

/// The shell ran a command. Remember it.
/// `cwd_esc` is the folder it was typed in. `session` is the name of the shell.
pub fn onExecuted(d: *Daemon, exit_text: []const u8, cwd_esc: []const u8, cmd_esc: []const u8, session: []const u8) error{OutOfMemory}!void {
    const io = d.io;
    // 127 is "command not found": a typo, not something to suggest again.
    const exit_code = std.fmt.parseInt(i32, exit_text, 10) catch 0;
    if (exit_code == 127) return;

    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try wire.unescape(arena, cwd_esc);
    const cmd = try wire.unescape(arena, cmd_esc);
    // A command with a secret in it is never stored or suggested.
    const kept = History.wanted(cmd) and std.mem.eql(u8, try redact.redact(arena, cmd), cmd);
    const root = menu.projectRoot(io, cwd);

    d.history_mutex.lockUncancelable(io);
    defer d.history_mutex.unlock(io);
    if (!kept) {
        // We do not know this command, so we do not know what comes after it either.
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

/// One line of our own history file.
const Line = struct {
    cwd: []const u8,
    cmd: []const u8,
    session: []const u8,
};

pub fn loadHistory(d: *Daemon) !void {
    const io = d.io;
    const gpa = d.gpa;
    const cwd = Io.Dir.cwd();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Our own file: what was run with this tool on, with the folder and the shell.
    var ours: std.ArrayList(Line) = .empty;
    // How often each command is in it.
    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    if (readTail(io, gpa, d.paths.history_file, max_bytes)) |file| {
        const text = file.text;
        defer gpa.free(text);
        const kept = tail(text, max_lines);
        var lines = std.mem.splitScalar(u8, kept, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const f = wire.split(line);
            if (f.len < 2) continue;
            const cmd = std.mem.trimEnd(u8, try wire.unescape(arena, f.get(1)), " \t\r\n");
            try ours.append(arena, .{ .cwd = try wire.unescape(arena, f.get(0)), .cmd = cmd, .session = try arena.dupe(u8, f.get(2)) });
            const count = try counts.getOrPutValue(arena, cmd, 0);
            count.value_ptr.* += 1;
        }
        // The file grew too big: keep only the newest part.
        if (kept.len < text.len or file.cut) rewrite(io, d.paths.history_file, kept) catch {};
    } else |_| {}

    d.history.beginLoad();
    defer d.history.endLoad();

    // The shell's own history first: it goes further back.
    // The runs that our file has too are left out there, so nothing counts twice.
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const histfile: []const u8 = d.env.get("HISTFILE") orelse "";
    const zsh_file = if (histfile.len > 0)
        histfile
    else
        std.fmt.bufPrint(&path_buf, "{s}/.zsh_history", .{d.paths.home}) catch "";
    if (zsh_file.len > 0) {
        if (readTail(io, gpa, zsh_file, max_bytes)) |zsh| {
            defer gpa.free(zsh.text);
            try d.history.importZsh(zsh.text, &counts);
        } else |_| {}
    }
    // A bash that runs djehuty names its history file when it starts the daemon.
    // Nobody else does, so a zsh user gets the same history as before.
    const bash_file: []const u8 = d.env.get("DJEHUTY_BASH_HISTFILE") orelse "";
    if (std.fs.path.isAbsolute(bash_file) and !std.mem.eql(u8, bash_file, zsh_file)) {
        if (readTail(io, gpa, bash_file, max_bytes)) |bash| {
            defer gpa.free(bash.text);
            try d.history.importBash(bash.text, &counts);
        } else |_| {}
    }

    // "What ran before" is kept per shell. Old lines have no shell: the line before has to do.
    var last_of: std.StringHashMapUnmanaged(?u32) = .empty;
    var roots: std.StringHashMapUnmanaged([]const u8) = .empty;
    var last_any: ?u32 = null;
    for (ours.items) |line| {
        const root = try roots.getOrPut(arena, line.cwd);
        if (!root.found_existing) root.value_ptr.* = menu.projectRoot(io, line.cwd);
        const prev = if (line.session.len > 0) last_of.get(line.session) orelse null else last_any;
        const id = try d.history.record(.{ .cmd = line.cmd, .cwd = line.cwd, .root = root.value_ptr.*, .prev = prev });
        last_any = id;
        if (line.session.len > 0) try last_of.put(arena, line.session, id);
    }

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

/// Put new content in the file in one step. A crash in the middle keeps the old file.
pub fn rewrite(io: Io, path: []const u8, data: []const u8) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = private_file });
    defer file.deinit(io);
    try file.file.writePositionalAll(io, data, 0);
    try file.replace(io);
}

const Tail = struct {
    /// Caller frees.
    text: []u8,
    /// True when the file was too big and its start was left out.
    cut: bool,
};

/// Read a file. When it is bigger than `max`, read only the end, from a full line on.
fn readTail(io: Io, gpa: Allocator, path: []const u8, max: usize) !Tail {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    const want: usize = @intCast(@min(size, max));
    const buf = try gpa.alloc(u8, want);
    errdefer gpa.free(buf);
    const got = try file.readPositionalAll(io, buf, size - want);
    if (size <= max) return .{ .text = try gpa.realloc(buf, got), .cut = false };
    // We started in the middle of a line. Drop that piece.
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

//! The history on disk: load it at start, add each command the user runs.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;

const Daemon = @import("../daemon.zig").Daemon;
const History = @import("../history.zig").History;
const private_file = @import("../paths.zig").private_file;
const redact = @import("../redact.zig");
const wire = @import("../wire.zig");

/// Keep at most this many lines in our own history file.
const max_lines = 20_000;
const max_bytes = 32 * 1024 * 1024;

/// The shell ran a command. Remember it.
pub fn onExecuted(d: *Daemon, exit_text: []const u8, cwd_esc: []const u8, cmd_esc: []const u8) error{OutOfMemory}!void {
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
        try wire.field(arena, &line, cmd);
        try line.append(arena, '\n');
        file.writeStreamingAll(io, line.items) catch {};
    }
}

pub fn loadHistory(d: *Daemon) !void {
    const io = d.io;
    const gpa = d.gpa;
    const cwd = Io.Dir.cwd();

    // The shell's own history first, so our newer records win.
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const histfile: []const u8 = d.env.get("HISTFILE") orelse "";
    const zsh_file = if (histfile.len > 0)
        histfile
    else
        std.fmt.bufPrint(&path_buf, "{s}/.zsh_history", .{d.paths.home}) catch "";
    if (zsh_file.len > 0) {
        if (readTail(io, gpa, zsh_file, max_bytes)) |text| {
            defer gpa.free(text);
            try d.history.importZsh(text);
        } else |_| {}
    }

    if (readTail(io, gpa, d.paths.history_file, max_bytes)) |text| {
        defer gpa.free(text);
        const kept = tail(text, max_lines);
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
        if (kept.len < text.len or text.len == max_bytes) {
            cwd.writeFile(io, .{
                .sub_path = d.paths.history_file,
                .data = kept,
                .flags = .{ .permissions = private_file },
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

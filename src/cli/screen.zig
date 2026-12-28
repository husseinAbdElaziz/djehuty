//! Reads the terminal screen, so `explain` sees what the last command printed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

const platform = @import("../platform.zig");
const timeout = @import("../timeout.zig");

const Terminal = struct {
    /// Set when the shell runs inside this terminal.
    env: []const u8,
    /// Prints the screen as plain text, with the lines above it.
    argv: []const []const u8,
};

// tmux is first, because it can run inside the other one.
const terminals = [_]Terminal{
    .{ .env = "TMUX", .argv = &.{ "tmux", "capture-pane", "-p", "-J", "-S", "-2000" } },
    .{ .env = "REX_BLOCK", .argv = &.{ "rex", "capture", "--trim", "--unwrap" } },
};

/// The error is at the end, so the end of a long screen is enough.
const keep = 256 * 1024;
const wait_ms = 2000;

/// What the last command printed. Empty when we can't tell.
pub fn lastOutput(arena: Allocator, io: Io, env: *const EnvMap, last_cmd: []const u8) []const u8 {
    if (platform.is_windows) return "";
    for (terminals) |t| {
        if (env.get(t.env) == null) continue;
        const text = timeout.run(io, wait_ms, capture, .{ arena, io, t.argv }) catch return "";
        return cut(text catch return "", last_cmd, std.fs.path.basename(env.get("PWD") orelse ""));
    }
    return "";
}

fn capture(arena: Allocator, io: Io, argv: []const []const u8) ![]const u8 {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);

    var text: std.ArrayList(u8) = .empty;
    var rbuf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &rbuf);
    const r = &reader.interface;
    while (true) {
        const piece = r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err orelse err,
        };
        try text.appendSlice(arena, piece);
        r.toss(piece.len);
        if (text.items.len > 2 * keep) {
            // Too much, keep only the end.
            std.mem.copyForwards(u8, text.items[0..keep], text.items[text.items.len - keep ..]);
            text.shrinkRetainingCapacity(keep);
        }
    }
    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) return error.CaptureFailed,
        else => return error.CaptureFailed,
    }
    return text.items;
}

/// The lines between the last command and the `explain` line.
/// Both lines start with the same prompt, that is how we find the command.
/// Empty when it isn't on the screen. `folder` is the name of the current folder.
pub fn cut(screen: []const u8, last_cmd: []const u8, folder: []const u8) []const u8 {
    const cmd = std.mem.trim(u8, std.mem.sliceTo(last_cmd, '\n'), " \t\r");
    if (cmd.len == 0) return "";
    const text = std.mem.trimEnd(u8, screen, " \t\r\n");
    const explain_start = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |nl| nl + 1 else return "";
    const explain_line = text[explain_start..];

    var end = explain_start - 1;
    while (true) {
        const start = if (std.mem.lastIndexOfScalar(u8, text[0..end], '\n')) |nl| nl + 1 else 0;
        const line = text[start..end];
        var from: usize = 1;
        while (std.mem.indexOfPos(u8, line, from, cmd)) |at| : (from = at + 1) {
            if (std.mem.startsWith(u8, explain_line, line[0..at])) {
                const above = if (start == 0) "" else lastLine(text[0 .. start - 1]);
                return withoutPromptTop(std.mem.trim(u8, text[end..explain_start], "\r\n"), above, folder);
            }
        }
        if (start == 0) return "";
        end = start - 1;
    }
}

fn lastLine(text: []const u8) []const u8 {
    const start = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |nl| nl + 1 else 0;
    return std.mem.trim(u8, text[start..], " \t\r");
}

/// A prompt of two lines has its top line above the command, and again above "explain".
/// The second one is the last line of `out`, and it must not go to the model.
/// We only cut a line that names the folder, because a command that failed twice
/// also ends with the same line both times.
fn withoutPromptTop(out: []const u8, above_cmd: []const u8, folder: []const u8) []const u8 {
    const last = lastLine(out);
    if (last.len == 0 or !std.mem.eql(u8, last, above_cmd)) return out;
    const names_folder = std.mem.indexOfScalar(u8, last, '~') != null or
        (folder.len > 0 and std.mem.indexOf(u8, last, folder) != null);
    if (!names_folder) return out;
    const start = if (std.mem.lastIndexOfScalar(u8, out, '\n')) |nl| nl else 0;
    return std.mem.trim(u8, out[0..start], "\r\n");
}

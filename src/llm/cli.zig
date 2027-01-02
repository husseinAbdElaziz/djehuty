//! A program on this machine as the model, like `claude -p`.
//! It gets the prompt on stdin and prints the answer. It has its own login,
//! so djehuty doesn't need an API key.

const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const llm = @import("../llm.zig");
const apple = @import("apple.zig");
const platform = @import("../platform.zig");

/// The group of the program that runs now, for `onSignal`. 0 when there is none.
var running: std.atomic.Value(i32) = .init(0);

/// Stops the whole group, because the shell can start more than one program: "a | b".
fn stop(io: std.Io, child: *std.process.Child) void {
    if (!platform.is_windows) {
        running.store(0, .release);
        if (child.id) |pid| posix.kill(-pid, .KILL) catch {};
    }
    child.kill(io);
}

/// The program has its own group, so Ctrl-C in the terminal doesn't reach it. We pass it on.
/// Only for a command in the terminal, the daemon has its own way to stop.
pub fn passSignalsOn() void {
    if (platform.is_windows) return;
    // RESETHAND: `onSignal` runs once, so the `raise` in it ends us.
    const act: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = posix.SA.RESETHAND };
    for ([_]posix.SIG{ .INT, .TERM, .HUP, .QUIT }) |sig| posix.sigaction(sig, &act, null);
}

fn onSignal(sig: posix.SIG) callconv(.c) void {
    const group = running.load(.acquire);
    if (group != 0) posix.kill(-group, sig) catch {};
    // Now it ends us too, so the shell sees that we were stopped.
    posix.raise(sig) catch {};
}

pub fn generate(
    engine: *llm.Engine,
    arena: Allocator,
    p: *const config.Provider,
    req: llm.Request,
    sink: llm.Sink,
    diag: *llm.Diag,
) anyerror!void {
    const io = engine.io;
    // Run it through the shell, so quotes in the command work.
    var windows_env = if (platform.is_windows) try windowsEnv(engine, arena, p.command) else {};
    var child = std.process.spawn(io, .{
        .argv = if (platform.is_windows) try windowsArgv(engine, arena) else &.{ "/bin/sh", "-c", p.command },
        .environ_map = if (platform.is_windows) &windows_env else null,
        .create_no_window = platform.is_windows,
        // Its own group, so we can stop everything it starts. See `stop`.
        .pgid = if (platform.is_windows) null else 0,
        .stdin = .pipe,
        .stdout = .pipe,
        // stderr isn't part of the answer.
        .stderr = .ignore,
    }) catch |err| {
        diag.set("{s}: can't start the command: {s}", .{ p.name, @errorName(err) });
        return error.ProviderFailed;
    };
    // Also stops the program when the request is canceled.
    defer stop(io, &child);
    if (!platform.is_windows) running.store(child.id.?, .release);

    // The program gets one text: the instructions, then the conversation.
    var wbuf: [4096]u8 = undefined;
    var writer = child.stdin.?.writerStreaming(io, &wbuf);
    sendPrompt(&writer.interface, arena, req) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // The pipe closes when the program is missing or doesn't read its input.
        // Go on, the exit code says what happened.
        error.WriteFailed => if (writer.err) |real| {
            if (real == error.Canceled) return error.Canceled;
        },
    };
    // Close our end, so the program knows the prompt is complete.
    child.stdin.?.close(io);
    child.stdin = null;

    var rbuf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &rbuf);
    const r = &reader.interface;
    while (true) {
        const piece = r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err orelse err,
        };
        try sink.write(piece);
        r.toss(piece.len);
    }

    const code: u8 = switch (try child.wait(io)) {
        .exited => |c| c,
        else => 1,
    };
    switch (code) {
        0 => {},
        // The shell returns 127 when it can't find the program.
        127 => {
            diag.set("{s}: the program was not found. Is it installed and on your PATH? Command: {s}", .{ p.name, p.command });
            return error.ProviderFailed;
        },
        else => {
            diag.set("{s}: the command failed (exit code {d}). Run it by hand to see why: {s}", .{ p.name, code, p.command });
            return error.ProviderFailed;
        },
    }
}

/// cmd.exe reads quotes in its own way, so it takes the command from a variable.
/// The full path, because Windows looks for programs in the current folder first.
fn windowsArgv(engine: *llm.Engine, arena: Allocator) Allocator.Error![]const []const u8 {
    const root = engine.env.get("SystemRoot") orelse "C:\\Windows";
    const cmd = try std.fs.path.join(arena, &.{ root, "System32", "cmd.exe" });
    return arena.dupe([]const u8, &.{ cmd, "/d", "/s", "/c", "%DJEHUTY_COMMAND%" });
}

fn windowsEnv(engine: *llm.Engine, arena: Allocator, command: []const u8) Allocator.Error!std.process.Environ.Map {
    var env = try engine.env.clone(arena);
    try env.put("DJEHUTY_COMMAND", command);
    // cmd.exe also looks in the current folder first. This turns it off.
    try env.put("NoDefaultCurrentDirectoryInExePath", "1");
    return env;
}

fn sendPrompt(w: *std.Io.Writer, arena: Allocator, req: llm.Request) !void {
    if (req.system.len > 0) {
        try w.writeAll(req.system);
        try w.writeAll("\n\n");
    }
    try w.writeAll(try apple.flatten(arena, req.messages));
    try w.writeByte('\n');
    try w.flush();
}

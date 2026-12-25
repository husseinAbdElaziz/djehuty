//! A program on this machine as the model, like `claude -p`.
//! It gets the prompt on its standard input and prints the answer.
//! The program does its own login, so djehuty needs no API key.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const llm = @import("../llm.zig");
const apple = @import("apple.zig");

pub fn generate(
    engine: *llm.Engine,
    arena: Allocator,
    p: *const config.Provider,
    req: llm.Request,
    sink: llm.Sink,
    diag: *llm.Diag,
) anyerror!void {
    const io = engine.io;
    // The shell splits the command, so quotes in it work as the user expects.
    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", p.command },
        .stdin = .pipe,
        .stdout = .pipe,
        // What the program says about itself is not part of the answer.
        .stderr = .ignore,
    }) catch |err| {
        diag.set("{s}: can not start the command: {s}", .{ p.name, @errorName(err) });
        return error.ProviderFailed;
    };
    // Also stops the program when the request is canceled.
    defer child.kill(io);

    // One text goes in: the instructions, then the conversation.
    var wbuf: [4096]u8 = undefined;
    var writer = child.stdin.?.writerStreaming(io, &wbuf);
    sendPrompt(&writer.interface, arena, req) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // A program that is not there, or does not read its input, closes the pipe.
        // Go on: its exit code says what happened.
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
        // The shell gives 127 when it can not find the program.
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

fn sendPrompt(w: *std.Io.Writer, arena: Allocator, req: llm.Request) !void {
    if (req.system.len > 0) {
        try w.writeAll(req.system);
        try w.writeAll("\n\n");
    }
    try w.writeAll(try apple.flatten(arena, req.messages));
    try w.writeByte('\n');
    try w.flush();
}

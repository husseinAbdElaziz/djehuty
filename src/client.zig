//! Talk to the daemon from the CLI.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;

pub const Error = error{ NotRunning, Timeout, BadReply, OutOfMemory, Canceled };

fn connect(io: Io, socket: []const u8) Error!net.Stream {
    const addr = net.UnixAddress.init(socket) catch return error.NotRunning;
    return addr.connect(io) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        else => error.NotRunning,
    };
}

const Outcome = union(enum) {
    line: anyerror!?[]u8,
    timeout: Io.Cancelable!void,
};

fn readLine(r: *Io.Reader) anyerror!?[]u8 {
    return r.takeDelimiter('\n');
}

fn readLineTimeout(io: Io, r: *Io.Reader, ms: i64) Error![]u8 {
    var queue: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &queue);
    defer select.cancelDiscard();
    select.concurrent(.line, readLine, .{r}) catch return error.BadReply;
    select.async(.timeout, Io.sleep, .{ io, .fromMilliseconds(ms), .awake });
    const first = select.await() catch return error.Canceled;
    return switch (first) {
        .line => |res| (res catch return error.BadReply) orelse error.BadReply,
        .timeout => error.Timeout,
    };
}

/// Send one line and wait for one line back. Caller frees the reply.
pub fn request(gpa: Allocator, io: Io, socket: []const u8, line: []const u8, timeout_ms: i64) Error![]u8 {
    const stream = try connect(io, socket);
    defer stream.close(io);
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(line) catch return error.NotRunning;
    w.interface.writeByte('\n') catch return error.NotRunning;
    w.interface.flush() catch return error.NotRunning;

    const rbuf = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(rbuf);
    var r = stream.reader(io, rbuf);
    const reply = try readLineTimeout(io, &r.interface, timeout_ms);
    return gpa.dupe(u8, reply);
}

pub fn isRunning(gpa: Allocator, io: Io, socket: []const u8) bool {
    const reply = request(gpa, io, socket, "v", 250) catch return false;
    gpa.free(reply);
    return true;
}

/// Start the daemon in the background and wait until it answers.
pub fn start(gpa: Allocator, io: Io, socket: []const u8) !void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const self = buf[0..try std.process.executablePath(io, &buf)];
    _ = try std.process.spawn(io, .{
        .argv = &.{ self, "daemon", "run", "--detach" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var waited: usize = 0;
    while (waited < 40) : (waited += 1) {
        if (isRunning(gpa, io, socket)) return;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.NotRunning;
}

/// Ask the daemon to stop and wait until the socket is quiet.
pub fn stop(gpa: Allocator, io: Io, socket: []const u8) !bool {
    const reply = request(gpa, io, socket, "q", 1000) catch return false;
    gpa.free(reply);
    var waited: usize = 0;
    while (waited < 40) : (waited += 1) {
        if (!isRunning(gpa, io, socket)) return true;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    return false;
}

//! Talk to the daemon from the CLI.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const timeout = @import("timeout.zig");
const owner = @import("owner.zig");
const socketAddress = @import("paths.zig").socketAddress;
const platform = @import("platform.zig");
const wire = @import("wire.zig");

pub const Error = error{ NotRunning, Timeout, BadReply, OutOfMemory, Canceled };

pub fn connect(io: Io, socket: []const u8) Error!net.Stream {
    // Don't trust a socket made by another user.
    if (!owner.isMine(socket)) return error.NotRunning;
    const addr = socketAddress(socket) catch return error.NotRunning;
    return addr.connect(io) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        else => error.NotRunning,
    };
}

fn readLine(r: *Io.Reader) anyerror!?[]u8 {
    return r.takeDelimiter('\n');
}

fn readLineTimeout(io: Io, r: *Io.Reader, ms: i64) Error![]u8 {
    const line = timeout.run(io, ms, readLine, .{r}) catch |err| return switch (err) {
        error.NotStarted => error.BadReply,
        error.Timeout => error.Timeout,
        error.Canceled => error.Canceled,
    };
    return (line catch return error.BadReply) orelse error.BadReply;
}

fn writeLine(io: Io, stream: net.Stream, line: []const u8) Error!void {
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(line) catch return error.NotRunning;
    w.interface.writeByte('\n') catch return error.NotRunning;
    w.interface.flush() catch return error.NotRunning;
}

/// Doesn't wait for an answer.
pub fn send(io: Io, socket: []const u8, line: []const u8) Error!void {
    const stream = try connect(io, socket);
    defer stream.close(io);
    try writeLine(io, stream, line);
}

/// Sends one line and waits for one line back. Caller frees the reply.
pub fn request(gpa: Allocator, io: Io, socket: []const u8, line: []const u8, timeout_ms: i64) Error![]u8 {
    const stream = try connect(io, socket);
    defer stream.close(io);
    try writeLine(io, stream, line);

    const rbuf = try gpa.alloc(u8, wire.max_line);
    defer gpa.free(rbuf);
    var r = stream.reader(io, rbuf);
    const reply = try readLineTimeout(io, &r.interface, timeout_ms);
    return gpa.dupe(u8, reply);
}

fn isRunning(gpa: Allocator, io: Io, socket: []const u8) bool {
    const reply = request(gpa, io, socket, "v", 250) catch return false;
    gpa.free(reply);
    return true;
}

/// Starts the daemon in the background and waits until it answers.
pub fn start(gpa: Allocator, io: Io, socket: []const u8) !void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const self = buf[0..try std.process.executablePath(io, &buf)];
    if (platform.is_windows) {
        try @import("windows.zig").startDaemon(self);
    } else {
        _ = try std.process.spawn(io, .{
            .argv = &.{ self, "daemon", "run", "--detach" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }
    // The old daemon can take 2 seconds to exit, and the new one waits for it.
    var waited: usize = 0;
    while (waited < 70) : (waited += 1) {
        if (isRunning(gpa, io, socket)) return;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.NotRunning;
}

/// Asks the daemon to stop and waits until the socket is quiet.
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

test "a unix socket works on Windows" {
    if (!platform.is_windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = platform.plainSlashes(buf[0..try tmp.dir.realPathFile(io, ".", &buf)]);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/d.sock", .{dir});
    defer testing.allocator.free(path);
    const addr = try Io.net.UnixAddress.init(path);
    // Wine and old versions of Windows don't have them.
    var server = addr.listen(io, .{}) catch |err| return if (err == error.AddressFamilyUnsupported) error.SkipZigTest else err;
    defer server.deinit(io);
    try testing.expect(owner.isMine(path));
    try send(io, path, "hello");
    const stream = try server.accept(io);
    defer stream.close(io);
    var rbuf: [64]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    try testing.expectEqualStrings("hello", (try r.interface.takeDelimiter('\n')).?);
}

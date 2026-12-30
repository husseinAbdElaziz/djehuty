//! The connection to the daemon. It never waits for an answer.

const std = @import("std");
const platform = @import("../platform.zig");
const State = @import("state.zig").State;
const sys = if (platform.is_mac) @import("sys_mac.zig") else @import("sys_linux.zig");
const wire = @import("../wire.zig");

var socket_buf: [107]u8 = undefined;
var socket: []const u8 = "";

/// -1 without a connection.
pub var conn: i32 = -1;
var in_buf: [2 * wire.max_line]u8 = undefined;
var in_len: usize = 0;
var out_buf: [wire.max_line]u8 = undefined;

/// The daemon answered for this command line.
pub var answered = false;

pub fn setSocket(path: []const u8) bool {
    if (path.len == 0 or path.len > socket_buf.len) return false;
    @memcpy(socket_buf[0..path.len], path);
    socket = socket_buf[0..path.len];
    return true;
}

pub fn disconnect() void {
    if (conn >= 0) sys.close(conn);
    conn = -1;
    in_len = 0;
}

fn connect() bool {
    if (conn < 0) conn = sys.connect(socket) orelse return false;
    return true;
}

/// One message per line: a letter, then the fields. False when there's no daemon.
pub fn send(op: []const u8, fields: []const []const u8) bool {
    var fba: std.heap.FixedBufferAllocator = .init(&out_buf);
    const gpa = fba.allocator();
    var line = std.ArrayList(u8).initCapacity(gpa, out_buf.len) catch return false;
    line.appendSliceBounded(op) catch return false;
    for (fields) |field| wire.field(gpa, &line, field) catch return false;
    line.appendBounded('\n') catch return false;
    // The daemon may have stopped since the last message, so try once more.
    return push(line.items) or push(line.items);
}

fn push(bytes: []const u8) bool {
    if (!connect()) return false;
    if (sys.send(conn, bytes)) return true;
    disconnect();
    return false;
}

/// True when there's something new to show.
pub fn receive(s: *State) bool {
    const n = sys.read(conn, in_buf[in_len..]) orelse return false;
    // The daemon is gone. The next line starts it again.
    if (n == 0) {
        disconnect();
        return false;
    }
    in_len += n;
    var new = false;
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, in_buf[0..in_len], from, '\n')) |end| {
        answered = true;
        if (s.answer(in_buf[from..end])) new = true;
        from = end + 1;
    }
    std.mem.copyForwards(u8, in_buf[0 .. in_len - from], in_buf[from..in_len]);
    in_len -= from;
    // Our daemon never sends a line this long.
    if (in_len == in_buf.len) disconnect();
    return new;
}

//! What the bash library needs from macOS. Same functions as in sys_linux.zig.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const Woke = @import("bash.zig").Woke;

extern "c" fn getpeereid(fd: c_int, uid: *c.uid_t, gid: *c.gid_t) c_int;

/// One bit per file number.
const FdSet = [32]u32;
const Pselect = fn (c_int, ?*FdSet, ?*FdSet, ?*FdSet, ?*const c.timespec, ?*const c.sigset_t) callconv(.c) c_int;
/// On Intel the plain name is an old version that can miss a signal.
const pselect = @extern(*const Pselect, .{ .name = if (builtin.cpu.arch == .x86_64) "pselect$1050" else "pselect" });

pub fn getpid() i32 {
    return c.getpid();
}

pub fn isTerminal(fd: i32) bool {
    return c.isatty(fd) != 0;
}

pub fn write(fd: i32, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        switch (c.errno(n)) {
            .SUCCESS => rest = rest[@intCast(n)..],
            .INTR => {},
            else => return,
        }
    }
}

/// Null when there's nothing to read yet, 0 when the other side is gone.
pub fn read(fd: i32, buf: []u8) ?usize {
    const n = c.read(fd, buf.ptr, buf.len);
    return switch (c.errno(n)) {
        .SUCCESS => @intCast(n),
        .INTR, .AGAIN => null,
        else => 0,
    };
}

pub fn close(fd: i32) void {
    _ = c.close(fd);
}

/// Sends all or nothing, and never waits.
pub fn send(fd: i32, bytes: []const u8) bool {
    return c.send(fd, bytes.ptr, bytes.len, 0) == bytes.len;
}

/// Waits for one of two files. Pass -1 as the second for only one.
/// `caught` is a signal that bash noted but didn't handle yet.
pub fn wait(first: i32, second: i32, ms: ?u32, caught: *const volatile c_int) Woke {
    var set: FdSet = @splat(0);
    for ([_]i32{ first, second }) |fd| {
        if (fd >= 32 * 32) return .failed;
        if (fd >= 0) set[@intCast(@divTrunc(fd, 32))] |= bit(fd);
    }
    var limit: c.timespec = undefined;
    if (ms) |m| limit = .{ .sec = m / 1000, .nsec = @as(isize, m % 1000) * 1_000_000 };

    // Hold signals back until pselect sleeps, or we miss a Ctrl-C that comes right before it.
    var old: c.sigset_t = undefined;
    const all: c.sigset_t = std.math.maxInt(c.sigset_t);
    _ = c.pthread_sigmask(c.SIG.BLOCK, &all, &old);
    const got = if (caught.* != 0) null else pselect(@max(first, second) + 1, &set, null, null, if (ms != null) &limit else null, &old);
    const why = c.errno(got orelse 0);
    var ignored: c.sigset_t = undefined;
    _ = c.pthread_sigmask(c.SIG.SETMASK, &old, &ignored);

    const rc = got orelse return .signal;
    // If a key and a Ctrl-C come together, the Ctrl-C goes first.
    if (caught.* != 0) return .signal;
    switch (why) {
        .SUCCESS => {},
        .INTR => return .signal,
        else => return .failed,
    }
    if (rc == 0) return .time;
    // Also when the terminal is gone. bash sees that when it reads.
    return if (set[@intCast(@divTrunc(first, 32))] & bit(first) != 0) .first else .second;
}

fn bit(fd: i32) u32 {
    return @as(u32, 1) << @intCast(@mod(fd, 32));
}

pub fn connect(path: []const u8) ?i32 {
    var addr: c.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or path.len >= addr.path.len) return null;
    @memcpy(addr.path[0..path.len], path);
    const made = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (made < 0) return null;
    // Scripts use small numbers for their own files, so take a high one.
    const fd = c.fcntl(made, c.F.DUPFD_CLOEXEC, @as(c_int, 100));
    close(made);
    if (fd < 0) return null;
    if (prepare(fd) and c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0 and isMine(fd)) return fd;
    close(fd);
    return null;
}

/// Never wait, no signal when the daemon is gone, and a bigger buffer, because a Mac only gives 8 KB.
fn prepare(fd: i32) bool {
    const yes: c_int = 1;
    const room: c_int = 128 * 1024;
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    return c.fcntl(fd, c.F.SETFL, nonblock) == 0 and
        c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &yes, @sizeOf(c_int)) == 0 and
        c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDBUF, &room, @sizeOf(c_int)) == 0;
}

/// Don't talk to a socket made by another user.
fn isMine(fd: i32) bool {
    var uid: c.uid_t = undefined;
    var gid: c.gid_t = undefined;
    return getpeereid(fd, &uid, &gid) == 0 and uid == c.geteuid();
}

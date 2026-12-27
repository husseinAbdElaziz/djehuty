//! What the bash library needs from Linux. No libc, because bash can have glibc or musl.

const std = @import("std");
const linux = std.os.linux;
const Woke = @import("bash.zig").Woke;

pub fn getpid() i32 {
    return linux.getpid();
}

pub fn isTerminal(fd: i32) bool {
    var size: std.posix.winsize = undefined;
    return linux.errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&size))) == .SUCCESS;
}

pub fn write(fd: i32, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => rest = rest[n..],
            .INTR => {},
            else => return,
        }
    }
}

/// Null when there's nothing to read yet, 0 when the other side is gone.
pub fn read(fd: i32, buf: []u8) ?usize {
    const n = linux.read(fd, buf.ptr, buf.len);
    return switch (linux.errno(n)) {
        .SUCCESS => n,
        .INTR, .AGAIN => null,
        else => 0,
    };
}

pub fn close(fd: i32) void {
    _ = linux.close(fd);
}

/// Sends all or nothing, and never waits.
pub fn send(fd: i32, bytes: []const u8) bool {
    const n = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
    return linux.errno(n) == .SUCCESS and n == bytes.len;
}

/// Waits for one of two files. Pass -1 as the second for only one.
/// `caught` is a signal that bash noted but didn't handle yet.
pub fn wait(first: i32, second: i32, ms: ?u32, caught: *const volatile c_int) Woke {
    var fds = [_]linux.pollfd{
        .{ .fd = first, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = second, .events = linux.POLL.IN, .revents = 0 },
    };
    const n: usize = if (second >= 0) 2 else 1;
    var limit: linux.timespec = undefined;
    if (ms) |m| limit = .{ .sec = m / 1000, .nsec = @as(isize, m % 1000) * 1_000_000 };

    // Hold signals back until poll sleeps, or we miss a Ctrl-C that comes right before it.
    var old: linux.sigset_t = undefined;
    const all: linux.sigset_t = @splat(std.math.maxInt(std.meta.Child(linux.sigset_t)));
    _ = linux.sigprocmask(linux.SIG.BLOCK, &all, &old);
    const got = if (caught.* != 0) null else linux.ppoll(&fds, n, if (ms != null) &limit else null, &old);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);

    const rc = got orelse return .signal;
    // If a key and a Ctrl-C come together, the Ctrl-C goes first.
    if (caught.* != 0) return .signal;
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => return .signal,
        else => return .failed,
    }
    if (rc == 0) return .time;
    // Also when the terminal is gone. bash sees that when it reads.
    return if (fds[0].revents != 0) .first else .second;
}

pub fn connect(path: []const u8) ?i32 {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or path.len >= addr.path.len) return null;
    @memcpy(addr.path[0..path.len], path);
    const made = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(made) != .SUCCESS) return null;
    var fd: i32 = @intCast(made);
    // Scripts use small numbers for their own files, so take a high one.
    const high = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 100);
    if (linux.errno(high) == .SUCCESS) {
        close(fd);
        fd = @intCast(high);
    }
    if (linux.errno(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un))) == .SUCCESS and isMine(fd)) return fd;
    close(fd);
    return null;
}

/// Don't talk to a socket made by another user.
fn isMine(fd: i32) bool {
    const Peer = extern struct { pid: i32, uid: u32, gid: u32 };
    var peer: Peer = undefined;
    var len: linux.socklen_t = @sizeOf(Peer);
    const rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&peer), &len);
    return linux.errno(rc) == .SUCCESS and len == @sizeOf(Peer) and peer.uid == linux.geteuid();
}

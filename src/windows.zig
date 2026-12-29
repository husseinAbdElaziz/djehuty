//! The calls to Windows that Zig's library doesn't have.
//! Nothing here is used on macOS and Linux.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

const Handle = *anyopaque;
const Sid = *anyopaque;

comptime {
    // Zig turns unix sockets off for an older Windows. Then the daemon can't start. See build.zig.
    if (@import("builtin").os.tag == .windows and !Io.net.has_unix_sockets)
        @compileError("build for Windows 10 version 1803 or newer");
}

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
extern "kernel32" fn CloseHandle(h: Handle) callconv(.winapi) i32;
extern "kernel32" fn SetCurrentDirectoryW(path: [*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: [*:0]const u16) callconv(.winapi) i32;
extern "advapi32" fn OpenProcessToken(process: Handle, access: u32, token: *Handle) callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(token: Handle, class: u32, info: *anyopaque, len: u32, need: *u32) callconv(.winapi) i32;
extern "advapi32" fn EqualSid(a: Sid, b: Sid) callconv(.winapi) i32;
extern "advapi32" fn IsWellKnownSid(sid: Sid, kind: u32) callconv(.winapi) i32;
extern "advapi32" fn GetNamedSecurityInfoW(
    name: [*:0]const u16,
    object: u32,
    info: u32,
    owner: *?Sid,
    group: ?*?Sid,
    dacl: ?*?*anyopaque,
    sacl: ?*?*anyopaque,
    descriptor: *?*anyopaque,
) callconv(.winapi) u32;

const token_query = 0x8;
const token_user = 1;
const file_object = 1;
const owner_info = 1;
const builtin_administrators = 26;

pub fn sleep(ms: u32) void {
    Sleep(ms);
}

const WideBuf = [Io.Dir.max_path_bytes]u16;

/// The path as Windows wants it, with a zero at the end. Null when it's too long or broken.
fn widePath(buf: *WideBuf, path: []const u8) ?[:0]const u16 {
    if (path.len >= buf.len) return null;
    const n = std.unicode.wtf8ToWtf16Le(buf, path) catch return null;
    buf[n] = 0;
    return buf[0..n :0];
}

/// The one in Zig's library forgets the zero at the end of the path.
pub fn setCurrentDir(path: []const u8) error{BadPath}!void {
    var buf: WideBuf = undefined;
    const wide = widePath(&buf, path) orelse return error.BadPath;
    if (SetCurrentDirectoryW(wide) == 0) return error.BadPath;
}

/// True when the file belongs to us, or to the Administrators group. What an
/// administrator makes belongs to that group, and those users can change our files anyway.
pub fn isMine(path: []const u8) bool {
    var buf: WideBuf = undefined;
    const wide = widePath(&buf, path) orelse return false;
    var owner: ?Sid = null;
    var descriptor: ?*anyopaque = null;
    if (GetNamedSecurityInfoW(wide, file_object, owner_info, &owner, null, null, null, &descriptor) != 0) return false;
    defer _ = LocalFree(descriptor);
    const sid = owner orelse return false;
    if (IsWellKnownSid(sid, builtin_administrators) != 0) return true;

    var token: Handle = undefined;
    if (OpenProcessToken(GetCurrentProcess(), token_query, &token) == 0) return false;
    defer _ = CloseHandle(token);
    // The struct starts with a pointer to our id, and the id comes after it.
    var user: [256]u8 align(8) = undefined;
    var need: u32 = 0;
    if (GetTokenInformation(token, token_user, &user, user.len, &need) == 0) return false;
    const me: *const Sid = @ptrCast(&user);
    return EqualSid(sid, me.*) != 0;
}

/// Programs that we start get this too.
pub fn setEnv(comptime name: []const u8, comptime value: []const u8) void {
    const w = std.unicode.utf8ToUtf16LeStringLiteral;
    _ = SetEnvironmentVariableW(w(name), w(value));
}

/// Starts the daemon without our console and our open files.
/// With the console, Ctrl-C in that window would stop the daemon too. With the files,
/// a program that reads our output would wait until the daemon ends.
pub fn startDaemon(program: []const u8) error{NotStarted}!void {
    const w = std.os.windows;
    var buf: WideBuf = undefined;
    const name = widePath(&buf, program) orelse return error.NotStarted;
    var startup = std.mem.zeroes(w.STARTUPINFOW);
    startup.cb = @sizeOf(w.STARTUPINFOW);
    // Without this it still gets our input and output.
    startup.dwFlags = w.STARTF_USESTDHANDLES;
    startup.hStdInput = w.INVALID_HANDLE_VALUE;
    startup.hStdOutput = w.INVALID_HANDLE_VALUE;
    startup.hStdError = w.INVALID_HANDLE_VALUE;
    var process: w.PROCESS.INFORMATION = undefined;
    // Windows writes into this text, so it can't be a constant.
    var line = std.unicode.utf8ToUtf16LeStringLiteral("djehuty daemon run --detach").*;
    const started = w.kernel32.CreateProcessW(name, &line, null, null, .FALSE, .{ .create_no_window = true }, null, null, &startup, &process);
    if (!started.toBool()) return error.NotStarted;
    w.CloseHandle(process.hThread);
    w.CloseHandle(process.hProcess);
}

/// The full path of a program in PATH, or null.
/// Windows also looks in the current folder, and that can be someone else's code.
pub fn findProgram(arena: Allocator, io: Io, env: *const EnvMap, name: []const u8) Allocator.Error!?[]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ';');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const path = try std.fs.path.join(arena, &.{ dir, name });
        // Not "open", because a program from the Windows store can't be opened like a file.
        if (Io.Dir.cwd().access(io, path, .{})) return path else |_| {}
    }
    return null;
}

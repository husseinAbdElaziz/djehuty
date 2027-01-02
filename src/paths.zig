//! Where djehuty keeps its files.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const Io = std.Io;
const Shell = @import("shell.zig").Shell;
const platform = @import("platform.zig");
const owner = @import("owner.zig");

/// Only the owner may read or write these.
/// On Windows the folders in your profile are already closed to other users.
pub const private_file: Io.File.Permissions = if (platform.is_windows) .default_file else @fromBackingInt(0o600);
const private_dir: Io.File.Permissions = if (platform.is_windows) .default_dir else @fromBackingInt(0o700);

pub const Paths = struct {
    home: []const u8,
    config_dir: []const u8,
    config_file: []const u8,
    state_dir: []const u8,
    socket: []const u8,
    history_file: []const u8,
    /// These hold the paths of the history files of zsh and bash. Only the plugins know them.
    zsh_histfile: []const u8,
    bash_histfile: []const u8,
    /// What the user accepted, per day. Only numbers.
    stats_file: []const u8,
    /// What we read from the help of each tool, one file per tool.
    specs_dir: []const u8,
    lock_file: []const u8,
    /// A copy of the zsh plugin. Sourcing a file is faster than running djehuty.
    plugin_file: []const u8,
    /// The same for bash.
    bash_plugin_file: []const u8,
    /// The library that bash loads for live suggestions.
    live_file: []const u8,

    /// Doesn't create anything. All paths are full paths, because the daemon
    /// doesn't stay in the folder it started in.
    pub fn init(arena: Allocator, env: *const EnvMap) Allocator.Error!Paths {
        if (platform.is_windows) return initWindows(arena, env);
        const home = absolute(env.get("HOME")) orelse "/";
        const join = std.fs.path.join;

        const config_dir = if (absolute(env.get("XDG_CONFIG_HOME"))) |x|
            try join(arena, &.{ x, "djehuty" })
        else
            try join(arena, &.{ home, ".config", "djehuty" });

        const state_dir = if (absolute(env.get("XDG_STATE_HOME"))) |x|
            try join(arena, &.{ x, "djehuty" })
        else
            try join(arena, &.{ home, ".local", "state", "djehuty" });

        // Keep this the same as _DJ_SOCK in shell/zsh/start.zsh.
        const socket = if (absolute(env.get("DJEHUTY_SOCKET"))) |s|
            try arena.dupe(u8, s)
        else
            try join(arena, &.{ state_dir, "daemon.sock" });

        return .{
            .home = home,
            .config_dir = config_dir,
            .config_file = try join(arena, &.{ config_dir, "config.yaml" }),
            .state_dir = state_dir,
            .socket = socket,
            .history_file = try join(arena, &.{ state_dir, "history.tsv" }),
            .zsh_histfile = try join(arena, &.{ state_dir, "zsh.histfile" }),
            .bash_histfile = try join(arena, &.{ state_dir, "bash.histfile" }),
            .stats_file = try join(arena, &.{ state_dir, "stats.tsv" }),
            .specs_dir = try join(arena, &.{ state_dir, "specs" }),
            .lock_file = try join(arena, &.{ state_dir, "daemon.lock" }),
            .plugin_file = try join(arena, &.{ state_dir, "plugin.zsh" }),
            .bash_plugin_file = try join(arena, &.{ state_dir, "plugin.bash" }),
            .live_file = try join(arena, &.{ state_dir, "live.so" }),
        };
    }

    /// Keep the state folder the same as in shell/djehuty.ps1.
    fn initWindows(arena: Allocator, env: *const EnvMap) Allocator.Error!Paths {
        const home = try windowsDir(arena, env, "USERPROFILE") orelse "C:/";
        const config_base = try windowsDir(arena, env, "APPDATA") orelse try std.fmt.allocPrint(arena, "{s}/AppData/Roaming", .{home});
        const state_base = try windowsDir(arena, env, "LOCALAPPDATA") orelse try std.fmt.allocPrint(arena, "{s}/AppData/Local", .{home});
        const config_dir = try std.fmt.allocPrint(arena, "{s}/djehuty", .{config_base});
        const state_dir = try std.fmt.allocPrint(arena, "{s}/djehuty", .{state_base});
        const plugin_file = try std.fmt.allocPrint(arena, "{s}/plugin.ps1", .{state_dir});
        return .{
            .home = home,
            .config_dir = config_dir,
            .config_file = try std.fmt.allocPrint(arena, "{s}/config.yaml", .{config_dir}),
            .state_dir = state_dir,
            .socket = try std.fmt.allocPrint(arena, "{s}/daemon.sock", .{state_dir}),
            .history_file = try std.fmt.allocPrint(arena, "{s}/history.tsv", .{state_dir}),
            // PowerShell's own history. Only the plugin knows where it is.
            .zsh_histfile = try std.fmt.allocPrint(arena, "{s}/powershell.histfile", .{state_dir}),
            .bash_histfile = "",
            .stats_file = try std.fmt.allocPrint(arena, "{s}/stats.tsv", .{state_dir}),
            .specs_dir = try std.fmt.allocPrint(arena, "{s}/specs", .{state_dir}),
            .lock_file = try std.fmt.allocPrint(arena, "{s}/daemon.lock", .{state_dir}),
            .plugin_file = plugin_file,
            .bash_plugin_file = "",
            .live_file = "",
        };
    }

    pub fn pluginFile(self: *const Paths, shell: Shell) []const u8 {
        if (platform.is_windows) return self.plugin_file;
        return switch (shell) {
            .zsh => self.plugin_file,
            .bash => self.bash_plugin_file,
        };
    }

    /// Creates the state folder and closes it to other users. The socket, the history and
    /// the plugin live there. Fails when the folder belongs to someone else.
    pub fn makeStateDir(self: *const Paths, io: Io) !void {
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, self.state_dir);
        if (!platform.is_windows) cwd.setFilePermissions(io, self.state_dir, private_dir, .{}) catch return error.UnsafeStateDir;
        // root can change any folder, so look at the owner too.
        if (!owner.isMine(self.state_dir)) return error.UnsafeStateDir;
    }
};

/// The address of the socket. Fails when the path is too long for the system.
pub fn socketAddress(path: []const u8) error{NameTooLong}!Io.net.UnixAddress {
    // Zig allows 108 bytes everywhere, but a Mac has room for 104, with the 0 at the end.
    if (!platform.is_windows and path.len >= @sizeOf(@FieldType(std.posix.sockaddr.un, "path"))) return error.NameTooLong;
    return Io.net.UnixAddress.init(path);
}

/// A folder from the environment, with "/" and without one at the end.
fn windowsDir(arena: Allocator, env: *const EnvMap, name: []const u8) Allocator.Error!?[]const u8 {
    const path = platform.plainSlashes(try arena.dupe(u8, env.get(name) orelse return null));
    if (!platform.isFullPath(path)) return null;
    return std.mem.trimEnd(u8, path, "/");
}

/// The XDG rules say to ignore relative paths.
fn absolute(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (std.fs.path.isAbsolute(s)) s else null;
}

test "default and xdg paths" {
    if (platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = EnvMap.init(arena);
    try env.put("HOME", "/Users/me");
    var p = try Paths.init(arena, &env);
    try std.testing.expectEqualStrings("/Users/me/.config/djehuty/config.yaml", p.config_file);
    try std.testing.expectEqualStrings("/Users/me/.local/state/djehuty/daemon.sock", p.socket);

    try env.put("XDG_CONFIG_HOME", "/cfg");
    try env.put("XDG_STATE_HOME", "/st");
    try env.put("DJEHUTY_SOCKET", "/tmp/x.sock");
    p = try Paths.init(arena, &env);
    try std.testing.expectEqualStrings("/cfg/djehuty/config.yaml", p.config_file);
    try std.testing.expectEqualStrings("/st/djehuty/history.tsv", p.history_file);
    try std.testing.expectEqualStrings("/st/djehuty/zsh.histfile", p.zsh_histfile);
    try std.testing.expectEqualStrings("/st/djehuty/bash.histfile", p.bash_histfile);
    try std.testing.expectEqualStrings("/tmp/x.sock", p.socket);

    // Relative paths are ignored.
    try env.put("XDG_CONFIG_HOME", "cfg");
    try env.put("XDG_STATE_HOME", "./st");
    try env.put("DJEHUTY_SOCKET", "x.sock");
    p = try Paths.init(arena, &env);
    try std.testing.expectEqualStrings("/Users/me/.config/djehuty/config.yaml", p.config_file);
    try std.testing.expectEqualStrings("/Users/me/.local/state/djehuty/daemon.sock", p.socket);
    try env.put("HOME", "");
    p = try Paths.init(arena, &env);
    try std.testing.expectEqualStrings("/.local/state/djehuty/history.tsv", p.history_file);
}

test "a socket path that doesn't fit is refused" {
    if (platform.is_windows) return error.SkipZigTest;
    const long: [@sizeOf(@FieldType(std.posix.sockaddr.un, "path"))]u8 = @splat('/');
    try testing.expectError(error.NameTooLong, socketAddress(&long));
    _ = try socketAddress(long[1..]);
}

test "the files live in the folders of the user" {
    if (!platform.is_windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(arena);
    try env.put("USERPROFILE", "C:\\Users\\me");
    var p = try Paths.init(arena, &env);
    try testing.expectEqualStrings("C:/Users/me", p.home);
    try testing.expectEqualStrings("C:/Users/me/AppData/Local/djehuty/daemon.sock", p.socket);
    try testing.expectEqualStrings("C:/Users/me/AppData/Roaming/djehuty/config.yaml", p.config_file);

    try env.put("LOCALAPPDATA", "D:\\data\\");
    // Another computer, so we don't use it.
    try env.put("APPDATA", "\\\\server\\share");
    p = try Paths.init(arena, &env);
    try testing.expectEqualStrings("D:/data/djehuty/plugin.ps1", p.plugin_file);
    try testing.expectEqualStrings("C:/Users/me/AppData/Roaming/djehuty/config.yaml", p.config_file);
}

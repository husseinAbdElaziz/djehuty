//! Where djehuty keeps its files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const Io = std.Io;
const Shell = @import("shell.zig").Shell;

/// Only the owner may read or write these.
pub const private_file: Io.File.Permissions = @fromBackingInt(0o600);
pub const private_dir: Io.File.Permissions = @fromBackingInt(0o700);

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

        // Keep this the same as _DJ_SOCK in shell/djehuty.zsh.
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
            .lock_file = try join(arena, &.{ state_dir, "daemon.lock" }),
            .plugin_file = try join(arena, &.{ state_dir, "plugin.zsh" }),
            .bash_plugin_file = try join(arena, &.{ state_dir, "plugin.bash" }),
            .live_file = try join(arena, &.{ state_dir, "live.so" }),
        };
    }

    pub fn pluginFile(self: *const Paths, shell: Shell) []const u8 {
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
        cwd.setFilePermissions(io, self.state_dir, private_dir, .{}) catch return error.UnsafeStateDir;
    }
};

/// The XDG rules say to ignore relative paths.
fn absolute(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (std.fs.path.isAbsolute(s)) s else null;
}

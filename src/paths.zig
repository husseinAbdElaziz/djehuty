//! Where djehuty keeps its files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

pub const Paths = struct {
    home: []const u8,
    config_dir: []const u8,
    config_file: []const u8,
    state_dir: []const u8,
    socket: []const u8,
    history_file: []const u8,
    lock_file: []const u8,
    /// A copy of the zsh plugin. Sourcing a file is faster than starting a program.
    plugin_file: []const u8,

    /// Work out all paths from the environment. Nothing is created here.
    pub fn init(arena: Allocator, env: *const EnvMap) Allocator.Error!Paths {
        const home = env.get("HOME") orelse "/";
        const join = std.fs.path.join;

        const config_dir = if (nonEmpty(env.get("XDG_CONFIG_HOME"))) |x|
            try join(arena, &.{ x, "djehuty" })
        else
            try join(arena, &.{ home, ".config", "djehuty" });

        const state_dir = if (nonEmpty(env.get("XDG_STATE_HOME"))) |x|
            try join(arena, &.{ x, "djehuty" })
        else
            try join(arena, &.{ home, ".local", "state", "djehuty" });

        // Keep this the same as _DJ_SOCK in shell/djehuty.zsh.
        const socket = if (nonEmpty(env.get("DJEHUTY_SOCKET"))) |s|
            try arena.dupe(u8, s)
        else
            try join(arena, &.{ state_dir, "daemon.sock" });

        return .{
            .home = home,
            .config_dir = config_dir,
            .config_file = try join(arena, &.{ config_dir, "config.toml" }),
            .state_dir = state_dir,
            .socket = socket,
            .history_file = try join(arena, &.{ state_dir, "history.tsv" }),
            .lock_file = try join(arena, &.{ state_dir, "daemon.lock" }),
            .plugin_file = try join(arena, &.{ state_dir, "plugin.zsh" }),
        };
    }
};

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len > 0) s else null;
}

test "default and xdg paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = EnvMap.init(arena);
    try env.put("HOME", "/Users/me");
    var p = try Paths.init(arena, &env);
    try std.testing.expectEqualStrings("/Users/me/.config/djehuty/config.toml", p.config_file);
    try std.testing.expectEqualStrings("/Users/me/.local/state/djehuty/daemon.sock", p.socket);

    try env.put("XDG_CONFIG_HOME", "/cfg");
    try env.put("XDG_STATE_HOME", "/st");
    try env.put("DJEHUTY_SOCKET", "/tmp/x.sock");
    p = try Paths.init(arena, &env);
    try std.testing.expectEqualStrings("/cfg/djehuty/config.toml", p.config_file);
    try std.testing.expectEqualStrings("/st/djehuty/history.tsv", p.history_file);
    try std.testing.expectEqualStrings("/tmp/x.sock", p.socket);
}

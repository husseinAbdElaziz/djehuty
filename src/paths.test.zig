const std = @import("std");
const testing = std.testing;
const platform = @import("platform.zig");
const paths = @import("paths.zig");
const Paths = paths.Paths;
const EnvMap = std.process.Environ.Map;

test "default and xdg paths" {
    // The folders in this test are Unix ones.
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

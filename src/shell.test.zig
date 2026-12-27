const std = @import("std");
const testing = std.testing;
const Shell = @import("shell.zig").Shell;
const platform = @import("platform.zig");
const EnvMap = std.process.Environ.Map;

test "the shell comes from DJEHUTY_SHELL, and is zsh when nothing is said" {
    if (platform.is_windows) return error.SkipZigTest;
    var env = EnvMap.init(testing.allocator);
    defer env.deinit();
    try testing.expect(Shell.named(&env) == null);
    try testing.expectEqual(Shell.zsh, Shell.of(&env));

    try env.put("DJEHUTY_SHELL", "bash");
    try testing.expectEqual(Shell.bash, Shell.named(&env).?);
    try testing.expectEqual(Shell.bash, Shell.of(&env));

    try env.put("DJEHUTY_SHELL", "fish");
    try testing.expect(Shell.named(&env) == null);
    try testing.expectEqual(Shell.zsh, Shell.of(&env));
}

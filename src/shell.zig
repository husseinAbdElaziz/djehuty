//! The shells djehuty supports.

const std = @import("std");
const testing = std.testing;
const EnvMap = std.process.Environ.Map;
const platform = @import("platform.zig");

pub const Shell = if (platform.is_windows) WindowsShell else UnixShell;

const WindowsShell = enum {
    powershell,

    pub fn parse(name: []const u8) ?Shell {
        return std.meta.stringToEnum(Shell, name);
    }

    pub fn named(env: *const EnvMap) ?Shell {
        return parse(env.get("DJEHUTY_SHELL") orelse return null);
    }

    pub fn of(_: *const EnvMap) Shell {
        return .powershell;
    }
};

const UnixShell = enum {
    zsh,
    bash,

    /// Null for a shell we don't know.
    pub fn parse(name: []const u8) ?Shell {
        return std.meta.stringToEnum(Shell, name);
    }

    /// The shell that called us, from DJEHUTY_SHELL. Null when not set.
    pub fn named(env: *const EnvMap) ?Shell {
        return parse(env.get("DJEHUTY_SHELL") orelse return null);
    }

    /// Same, but zsh when not set. The zsh plugin never sets it.
    pub fn of(env: *const EnvMap) Shell {
        return named(env) orelse .zsh;
    }

    /// Where an "export" line goes.
    pub fn envFile(self: Shell) []const u8 {
        return switch (self) {
            .zsh => "~/.zshenv",
            .bash => "~/.bashrc",
        };
    }
};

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

//! The shells djehuty supports.

const std = @import("std");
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

//! The shells djehuty works in.

const std = @import("std");
const EnvMap = std.process.Environ.Map;

pub const Shell = enum {
    zsh,
    bash,

    /// The shell with this name. Null for one we do not know.
    pub fn parse(name: []const u8) ?Shell {
        return std.meta.stringToEnum(Shell, name);
    }

    /// The shell whose plugin called us. The plugin says so in DJEHUTY_SHELL.
    /// Null when nothing is said.
    pub fn named(env: *const EnvMap) ?Shell {
        return parse(env.get("DJEHUTY_SHELL") orelse return null);
    }

    /// Like `named`, with zsh when nothing is said.
    /// The zsh plugin does not set the variable.
    pub fn of(env: *const EnvMap) Shell {
        return named(env) orelse .zsh;
    }

    /// The file where an "export" line is kept.
    pub fn envFile(self: Shell) []const u8 {
        return switch (self) {
            .zsh => "~/.zshenv",
            .bash => "~/.bashrc",
        };
    }
};

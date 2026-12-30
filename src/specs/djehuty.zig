const specs = @import("../specs.zig");
const Cmd = specs.Cmd;

pub const cmd: Cmd = .{ .name = "djehuty", .desc = "AI autocomplete for your terminal", .subs = &.{
    .{ .name = "ask", .desc = "Ask a question" },
    .{ .name = "cmd", .desc = "Turn plain words into a command" },
    .{ .name = "explain", .desc = "Explain why the last command failed", .opts = &.{
        .{ .names = &.{"--rerun"}, .desc = "Run the command again to read its output" },
    } },
    .{ .name = "chat", .desc = "Start a chat" },
    .{ .name = "config", .desc = "Read and change settings", .subs = &.{
        .{ .name = "get", .desc = "Show one setting" },
        .{ .name = "set", .desc = "Change one setting" },
        .{ .name = "path", .desc = "Show the config file path" },
        .{ .name = "edit", .desc = "Open the config file in your editor" },
    } },
    .{ .name = "key", .desc = "Manage API keys", .subs = &.{
        .{ .name = "set", .desc = "Save an API key" },
        .{ .name = "delete", .desc = "Remove a saved API key" },
        .{ .name = "status", .desc = "Show which keys are saved" },
    } },
    .{ .name = "daemon", .desc = "Control the background service", .subs = &.{
        .{ .name = "start", .desc = "Start the daemon" },
        .{ .name = "stop", .desc = "Stop the daemon" },
        .{ .name = "status", .desc = "Show if the daemon is running" },
        .{ .name = "run", .desc = "Run the daemon in this terminal" },
    } },
    .{ .name = "init", .desc = "Print the shell setup script" },
    .{ .name = "doctor", .desc = "Check that everything is set up" },
    .{ .name = "version", .desc = "Show the version" },
    .{ .name = "help", .desc = "Show help" },
} };

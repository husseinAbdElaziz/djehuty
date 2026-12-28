//! The list of unit tests. A name.test.zig that isn't here never runs.
//! Run them with: zig build test

comptime {
    _ = @import("llm/anthropic.test.zig");
    _ = @import("llm/apple.test.zig");
    _ = @import("cli/screen.test.zig");
    _ = @import("cli/setup.test.zig");
    _ = @import("config.test.zig");
    _ = @import("daemon/branch.test.zig");
    _ = @import("daemon/check.test.zig");
    _ = @import("daemon/commit.test.zig");
    _ = @import("daemon/git_status.test.zig");
    _ = @import("daemon/learn.test.zig");
    _ = @import("daemon/sessions.test.zig");
    _ = @import("daemon/store.test.zig");
    _ = @import("daemon/suggest.test.zig");
    _ = @import("daemon/tab.test.zig");
    _ = @import("fscache.test.zig");
    _ = @import("history.test.zig");
    _ = @import("keychain.test.zig");
    // Only for bash.
    if (!@import("platform.zig").is_windows) _ = @import("live/state.test.zig");
    _ = @import("llm.test.zig");
    _ = @import("menu.test.zig");
    _ = @import("llm/http.test.zig");
    _ = @import("llm/openai.test.zig");
    _ = @import("notes.test.zig");
    _ = @import("paths.test.zig");
    _ = @import("prompt.test.zig");
    _ = @import("redact.test.zig");
    _ = @import("redact_powershell.test.zig");
    _ = @import("sanitize.test.zig");
    _ = @import("shell.test.zig");
    _ = @import("specs.test.zig");
    _ = @import("sse.test.zig");
    _ = @import("stats.test.zig");
    _ = @import("timeout.test.zig");
    _ = @import("windows.test.zig");
    _ = @import("wire.test.zig");
}

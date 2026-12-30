//! The list of unit tests. A name.zig that isn't here never runs.
//! Run them with: zig build test

comptime {
    _ = @import("llm/anthropic.zig");
    _ = @import("llm/apple.zig");
    _ = @import("cli/powershell.zig");
    _ = @import("cli/screen.zig");
    _ = @import("cli/settings.zig");
    _ = @import("cli/setup.zig");
    _ = @import("client.zig");
    _ = @import("config.zig");
    _ = @import("config/edit.zig");
    _ = @import("config/parse.zig");
    _ = @import("daemon/branch.zig");
    _ = @import("daemon/check.zig");
    _ = @import("daemon/commit.zig");
    _ = @import("daemon/commit/diff.zig");
    _ = @import("daemon/commit/line.zig");
    _ = @import("daemon/commit/ready.zig");
    _ = @import("daemon/commit/subject.zig");
    _ = @import("daemon/git_status.zig");
    _ = @import("daemon/learn.zig");
    _ = @import("daemon/learn/help_text.zig");
    _ = @import("daemon/learn/spec_file.zig");
    _ = @import("daemon/sessions.zig");
    _ = @import("daemon/store.zig");
    _ = @import("daemon/suggest.zig");
    _ = @import("daemon/tab.zig");
    _ = @import("fscache.zig");
    _ = @import("history.zig");
    _ = @import("history/import.zig");
    _ = @import("history/predict.zig");
    _ = @import("history/readers.zig");
    _ = @import("history/reuse.zig");
    _ = @import("history/trim.zig");
    _ = @import("history/words.zig");
    _ = @import("keychain.zig");
    // Only for bash.
    if (!@import("platform.zig").is_windows) {
        _ = @import("live/keys.zig");
        _ = @import("live/paint.zig");
        _ = @import("live/state.zig");
    }
    _ = @import("llm.zig");
    _ = @import("menu.zig");
    _ = @import("menu/commands.zig");
    _ = @import("menu/files.zig");
    _ = @import("menu/git.zig");
    _ = @import("menu/history_rows.zig");
    _ = @import("menu/project.zig");
    _ = @import("menu/shell_words.zig");
    _ = @import("owner.zig");
    _ = @import("llm/http.zig");
    _ = @import("llm/openai.zig");
    _ = @import("notes.zig");
    _ = @import("paths.zig");
    _ = @import("plugin.zig");
    _ = @import("prompt.zig");
    _ = @import("redact.zig");
    _ = @import("redact/names.zig");
    _ = @import("redact/powershell.zig");
    _ = @import("sanitize.zig");
    _ = @import("shell.zig");
    _ = @import("specs.zig");
    _ = @import("sse.zig");
    _ = @import("stats.zig");
    _ = @import("timeout.zig");
    _ = @import("wire.zig");
}

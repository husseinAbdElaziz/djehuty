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
    _ = @import("daemon/safe_git.zig");
    _ = @import("daemon/learn.zig");
    _ = @import("daemon/learn/help_text.zig");
    _ = @import("daemon/learn/spec_file.zig");
    _ = @import("daemon/sessions.zig");
    _ = @import("daemon/store.zig");
    _ = @import("daemon/suggest.zig");
    _ = @import("daemon/tab.zig");
    _ = @import("files.zig");
    _ = @import("fscache.zig");
    _ = @import("history.zig");
    _ = @import("history/import.zig");
    _ = @import("history/lines.zig");
    _ = @import("history/places.zig");
    _ = @import("history/predict.zig");
    _ = @import("history/readers.zig");
    _ = @import("history/reuse.zig");
    _ = @import("history/table.zig");
    _ = @import("history/trim.zig");
    _ = @import("history/weights.zig");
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
    _ = @import("owner.zig");
    _ = @import("llm/http.zig");
    _ = @import("llm/key.zig");
    _ = @import("llm/openai.zig");
    _ = @import("notes.zig");
    _ = @import("paths.zig");
    _ = @import("platform.zig");
    _ = @import("plugin.zig");
    _ = @import("prompt.zig");
    _ = @import("redact.zig");
    _ = @import("redact/flags.zig");
    _ = @import("redact/names.zig");
    _ = @import("redact/powershell.zig");
    _ = @import("redact/tokens.zig");
    _ = @import("redact/urls.zig");
    _ = @import("redact/values.zig");
    _ = @import("sanitize.zig");
    _ = @import("shell.zig");
    _ = @import("shell_words.zig");
    _ = @import("specs.zig");
    _ = @import("sse.zig");
    _ = @import("stats.zig");
    _ = @import("timeout.zig");
    _ = @import("wire.zig");
}

const std = @import("std");

test "every file with tests is in the list above" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // Only when the tests run from the project folder.
    var src = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch return error.SkipZigTest;
    defer src.close(io);
    const list = @embedFile("tests.zig");

    var walker = try src.walk(gpa);
    defer walker.deinit();
    var missing: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        if (std.mem.eql(u8, entry.path, "tests.zig")) continue;
        const text = try src.readFileAlloc(io, entry.path, gpa, .limited(4 << 20));
        defer gpa.free(text);
        if (std.mem.indexOf(u8, text, "\ntest \"") == null) continue;
        const line = try std.fmt.allocPrint(gpa, "@import(\"{s}\")", .{entry.path});
        defer gpa.free(line);
        if (std.mem.indexOf(u8, list, line) != null) continue;
        std.debug.print("src/{s} has tests, but it's not in src/tests.zig\n", .{entry.path});
        missing += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}

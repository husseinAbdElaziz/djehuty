//! Prompts for the model, and cleanup of what it sends back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const redact = @import("redact.zig");
const sanitize = @import("sanitize.zig");
const Shell = @import("shell.zig").Shell;

const own_tools = if (platform.is_windows)
    "Use PowerShell cmdlets (Get-ChildItem, Select-String, Where-Object) unless the request names another tool."
else
    std.fmt.comptimePrint("Use the tools that ship with {s} ({s} ls, sed, find, grep) unless the request names another tool.", .{ platform.name, platform.tools });

// The prompts name the system, because a command for a Mac can fail on Linux.
// Some also name the shell. There's one text per shell, made at build time.

pub fn systemCmd(shell: Shell) []const u8 {
    return switch (shell) {
        inline else => |s| comptime std.fmt.comptimePrint(
            \\You turn a request into one shell command for {s} on {s}.
            \\Reply with the command only. One line. No explanation, no markdown, no backticks.
            \\{s}
            \\Never invent flags. If you are not sure a flag exists, pick a simpler command.
            \\Write "." for the current folder, not its full path.
            \\If the request can not be done with a command, reply with one line that starts with "# " and says why.
        , .{ @tagName(s), platform.name, own_tools }),
    };
}

pub fn systemSuggest(shell: Shell) []const u8 {
    return switch (shell) {
        inline else => |s| comptime std.fmt.comptimePrint(
            \\You complete a {s} command line on {s}.
            \\Reply with the full finished command line. One line. Nothing else.
            \\It must start with exactly the text the user typed.
            \\Keep it short and likely. Never invent flags.
        , .{ @tagName(s), platform.name }),
    };
}

pub const system_commit =
    \\You write the subject line of a git commit message.
    \\Reply with the subject line only. One line. No quotes, no markdown, no period at the end.
    \\Say what the change does, not which lines changed. At most 60 letters.
;

/// Added to `system_commit` when the project uses "fix: text".
/// We don't show the model old subjects, because a small model copies their words.
pub const commit_with_type =
    \\This project writes subjects like "type: short phrase". The type is one of: feat (something new), fix (a bug fix), docs, test, refactor, chore. Lower case.
;
pub const commit_with_verb =
    \\Start with one verb and no colon: Add (something new), Fix (a bug), Remove, Rename or Update.
;
/// Goes before the project's own rules for commit messages.
/// They work here in the system prompt. Next to the changes, the Apple model ignored them.
pub const commit_rules =
    \\The author of this project also asks:
;
/// Has to be the last line of the prompt. Further up, the Apple model gave "added"
/// and wrong types.
pub const commit_order =
    \\Write it as an order: "add", not "added" or "adds".
;

pub fn systemAsk(shell: Shell) []const u8 {
    return switch (shell) {
        inline else => |s| comptime std.fmt.comptimePrint(
            \\You are Djehuty, a terminal assistant on {s} with {s}.
            \\Answer in a few short lines. Lead with the answer.
            \\Put commands on their own lines. Plain text only, no markdown headers.
        , .{ platform.name, @tagName(s) }),
    };
}

pub fn systemExplain(shell: Shell) []const u8 {
    return switch (shell) {
        inline else => |s| comptime std.fmt.comptimePrint(
            \\A shell command failed on {s} with {s}.
            \\Line 1: the cause, in simple words.
            \\Then: the fixed command on its own line, if there is one.
            \\Be brief. Plain text only.
        , .{ platform.name, @tagName(s) }),
    };
}

/// Max length of a folder path. We keep the end, because it says the most.
const max_folder = 200;

/// Adds "Folder: <path>" as one line.
/// A folder name can have a line break, and then it could add its own lines to the prompt.
/// So we remove control characters.
fn addFolder(gpa: Allocator, out: *std.ArrayList(u8), cwd: []const u8) Allocator.Error!void {
    var from = cwd.len -| max_folder;
    // Don't start in the middle of a letter.
    while (from < cwd.len and cwd[from] & 0xC0 == 0x80) from += 1;
    try out.appendSlice(gpa, "Folder: ");
    const at = out.items.len;
    try out.appendSlice(gpa, cwd[from..]);
    const clean = sanitize.inPlace(out.items[at..]);
    std.mem.replaceScalar(u8, clean, '\t', ' ');
    std.mem.replaceScalar(u8, clean, '\n', ' ');
    out.items.len = at + clean.len;
    try out.append(gpa, '\n');
}

/// `cwd` is empty when the model shouldn't know the folder.
pub fn userCmd(gpa: Allocator, request: []const u8, cwd: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (cwd.len > 0) try addFolder(gpa, &out, cwd);
    try out.appendSlice(gpa, "Request: ");
    try out.appendSlice(gpa, request);
    return out.toOwnedSlice(gpa);
}

/// `around` has more lines about the folder. It can be empty.
pub fn userSuggest(
    gpa: Allocator,
    buffer: []const u8,
    cwd: []const u8,
    recent: []const []const u8,
    around: []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (recent.len > 0) {
        try out.appendSlice(gpa, "Recent commands:\n");
        for (recent) |cmd| {
            // One line each, and not too long.
            const one = cmd[0 .. std.mem.indexOfScalar(u8, cmd, '\n') orelse cmd.len];
            try out.appendSlice(gpa, sanitize.cut(one, 160));
            try out.append(gpa, '\n');
        }
    }
    try addFolder(gpa, &out, cwd);
    try out.appendSlice(gpa, around);
    try out.appendSlice(gpa, "Typed: ");
    try out.appendSlice(gpa, buffer);
    return out.toOwnedSlice(gpa);
}

/// Puts the notes of the project before `text`. They can be empty.
pub fn withNotes(gpa: Allocator, notes: []const u8, text: []const u8) Allocator.Error![]const u8 {
    if (notes.len == 0) return text;
    return std.fmt.allocPrint(gpa, "Notes about this project, from its author:\n{s}\nEnd of the notes.\n\n{s}", .{ notes, text });
}

/// `changes` is what git is about to commit.
/// `typed` is the start of the message, and can be empty.
pub fn userCommit(gpa: Allocator, changes: []const u8, typed: []const u8) Allocator.Error![]u8 {
    if (typed.len == 0) return std.fmt.allocPrint(gpa, "The changes to commit:\n{s}", .{changes});
    return std.fmt.allocPrint(gpa, "The changes to commit:\n{s}\nThe subject line must start with: {s}", .{ changes, typed });
}

/// `hide` removes secrets from the text.
pub fn userExplain(
    gpa: Allocator,
    cmd: []const u8,
    exit_code: []const u8,
    output: []const u8,
    hide: bool,
) Allocator.Error![]u8 {
    // Hide secrets before the cut. The cut can remove the start of a secret, like the
    // BEGIN line of a key, and then we don't find the rest.
    const clean = if (hide) try redact.redact(gpa, output) else output;
    defer if (hide) gpa.free(clean);
    // The error is at the end of the output, so keep only that, from a full line on.
    const max_output = 6000;
    var tail = clean;
    if (tail.len > max_output) {
        tail = tail[tail.len - max_output ..];
        if (std.mem.indexOfScalar(u8, tail, '\n')) |nl| {
            if (nl + 1 < tail.len) tail = tail[nl + 1 ..];
        }
    }
    return std.fmt.allocPrint(gpa, "Command: {s}\nExit code: {s}\nOutput:\n{s}", .{
        cmd,
        if (exit_code.len > 0) exit_code else "unknown",
        if (tail.len > 0) tail else "(not captured)",
    });
}

/// Models like to wrap the command in ``` or `. Returns the command inside, as a slice of `text`.
pub fn cleanCommand(text: []const u8) []const u8 {
    var t = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, t, "```")) {
        // Drop the fence line and keep what's inside.
        const first_nl = std.mem.indexOfScalar(u8, t, '\n') orelse return "";
        t = t[first_nl + 1 ..];
        if (std.mem.indexOf(u8, t, "```")) |end| t = t[0..end];
        t = std.mem.trim(u8, t, " \t\r\n");
    }
    // The first line with text.
    var lines = std.mem.splitScalar(u8, t, '\n');
    var line: []const u8 = "";
    while (lines.next()) |l| {
        line = std.mem.trim(u8, l, " \t\r");
        if (line.len > 0) break;
    }
    if (line.len >= 2 and line[0] == '`' and line[line.len - 1] == '`') {
        line = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
    }
    if (std.mem.startsWith(u8, line, "$ ")) line = line[2..];
    return line;
}

/// The model returns a full line, and this gives the part after `buffer`.
/// Null when the answer doesn't continue what the user typed.
pub fn suffixFor(buffer: []const u8, completion_raw: []const u8) ?[]const u8 {
    const completion = cleanCommand(completion_raw);
    if (completion.len <= buffer.len or completion.len > 400) return null;
    if (!std.mem.startsWith(u8, completion, buffer)) {
        // Some models drop the space at the end of the input. That's fine.
        const trimmed = std.mem.trimEnd(u8, buffer, " ");
        if (trimmed.len == buffer.len or !std.mem.startsWith(u8, completion, trimmed)) return null;
        const rest = completion[trimmed.len..];
        const cut = std.mem.trimStart(u8, rest, " ");
        return if (cut.len > 0) cut else null;
    }
    const suffix = completion[buffer.len..];
    if (std.mem.trim(u8, suffix, " ").len == 0) return null;
    return suffix;
}

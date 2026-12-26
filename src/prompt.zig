//! Prompts for the model, and cleanup of what it sends back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const redact = @import("redact.zig");
const sanitize = @import("sanitize.zig");
const Shell = @import("shell.zig").Shell;

// The prompts name the system: a command for a Mac can fail on Linux.
// Some name the shell too. One text per shell, made at build time.

pub fn systemCmd(shell: Shell) []const u8 {
    return switch (shell) {
        inline else => |s| comptime std.fmt.comptimePrint(
            \\You turn a request into one shell command for {s} on {s}.
            \\Reply with the command only. One line. No explanation, no markdown, no backticks.
            \\Use the tools that ship with {s} ({s} ls, sed, find, grep) unless the request names another tool.
            \\Never invent flags. If you are not sure a flag exists, pick a simpler command.
            \\Write "." for the current folder, not its full path.
            \\If the request can not be done with a command, reply with one line that starts with "# " and says why.
        , .{ @tagName(s), platform.name, platform.name, platform.tools }),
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

/// One more line for `system_commit`: how the project starts a subject.
/// The model is not shown old subjects: a small model copies their words.
pub const commit_with_type =
    \\This project writes subjects like "type: short phrase". The type is one of: feat (something new), fix (a bug fix), docs, test, refactor, chore. Lower case.
;
pub const commit_with_verb =
    \\Start with one verb and no colon: Add (something new), Fix (a bug), Remove, Rename or Update.
;
/// The last line of the prompt for a commit message.
/// It must come last: tests with the Apple model gave "added" and wrong types with it further up.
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

/// A folder path in a prompt is at most this long. The end of a path says the most.
const max_folder = 200;

/// Add "Folder: <path>" as one line.
/// A folder name can hold anything, also a line break. With one, the name could
/// add lines of its own to the prompt. So control bytes are taken out.
fn addFolder(gpa: Allocator, out: *std.ArrayList(u8), cwd: []const u8) Allocator.Error!void {
    var from = cwd.len -| max_folder;
    // Not in the middle of a letter.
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

/// Build the user message for a "cmd" request.
/// `cwd` is empty when the model must not know the folder.
pub fn userCmd(gpa: Allocator, request: []const u8, cwd: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (cwd.len > 0) try addFolder(gpa, &out, cwd);
    try out.appendSlice(gpa, "Request: ");
    try out.appendSlice(gpa, request);
    return out.toOwnedSlice(gpa);
}

/// Build the user message for an inline suggestion.
/// `around` is more about the folder, as ready-made lines. It may be empty.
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

/// Build the user message for a commit message.
/// `changes` is what git is about to commit.
/// `typed` is the start of the message that is on the line already. It may be empty.
pub fn userCommit(gpa: Allocator, changes: []const u8, typed: []const u8) Allocator.Error![]u8 {
    if (typed.len == 0) return std.fmt.allocPrint(gpa, "The changes to commit:\n{s}", .{changes});
    return std.fmt.allocPrint(gpa, "The changes to commit:\n{s}\nThe subject line must start with: {s}", .{ changes, typed });
}

/// `hide`: the text goes to a cloud, so secrets are hidden.
pub fn userExplain(
    gpa: Allocator,
    cmd: []const u8,
    exit_code: []const u8,
    output: []const u8,
    hide: bool,
) Allocator.Error![]u8 {
    // Secrets are hidden before the cut. A cut can take away the start of a secret,
    // like the BEGIN line of a key, and then the rest of it is not found any more.
    const clean = if (hide) try redact.redact(gpa, output) else output;
    defer if (hide) gpa.free(clean);
    // The end of the output has the error. Keep only that, from the start of a line.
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

/// Models like to wrap the command in ``` or `. Take the real command out.
/// Returns a slice of `text`.
pub fn cleanCommand(text: []const u8) []const u8 {
    var t = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, t, "```")) {
        // Drop the fence line, keep what is inside.
        const first_nl = std.mem.indexOfScalar(u8, t, '\n') orelse return "";
        t = t[first_nl + 1 ..];
        if (std.mem.indexOf(u8, t, "```")) |end| t = t[0..end];
        t = std.mem.trim(u8, t, " \t\r\n");
    }
    // First line that has text.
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

/// The model returned a full line. Give back only the part after `buffer`.
/// Null when the answer does not continue what the user typed.
pub fn suffixFor(buffer: []const u8, completion_raw: []const u8) ?[]const u8 {
    const completion = cleanCommand(completion_raw);
    if (completion.len <= buffer.len or completion.len > 400) return null;
    if (!std.mem.startsWith(u8, completion, buffer)) {
        // Some models drop a trailing space of the input. Allow that.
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

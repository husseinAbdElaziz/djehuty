//! Prompts for the model, and cleanup of what it sends back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sanitize = @import("sanitize.zig");

pub const system_cmd =
    \\You turn a request into one shell command for zsh on macOS.
    \\Reply with the command only. One line. No explanation, no markdown, no backticks.
    \\Use the tools that ship with macOS (BSD ls, sed, find, grep) unless the request names another tool.
    \\Never invent flags. If you are not sure a flag exists, pick a simpler command.
    \\Write "." for the current folder, not its full path.
    \\If the request can not be done with a command, reply with one line that starts with "# " and says why.
;

pub const system_suggest =
    \\You complete a zsh command line on macOS.
    \\Reply with the full finished command line. One line. Nothing else.
    \\It must start with exactly the text the user typed.
    \\Keep it short and likely. Never invent flags.
;

pub const system_ask =
    \\You are Djehuty, a terminal assistant on macOS with zsh.
    \\Answer in a few short lines. Lead with the answer.
    \\Put commands on their own lines. Plain text only, no markdown headers.
;

pub const system_explain =
    \\A shell command failed on macOS with zsh.
    \\Line 1: the cause, in simple words.
    \\Then: the fixed command on its own line, if there is one.
    \\Be brief. Plain text only.
;

/// Build the user message for a "cmd" request.
pub fn userCmd(gpa: Allocator, request: []const u8, cwd: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "Folder: {s}\nRequest: {s}", .{ cwd, request });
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
    try out.appendSlice(gpa, "Folder: ");
    try out.appendSlice(gpa, cwd);
    try out.append(gpa, '\n');
    try out.appendSlice(gpa, around);
    try out.appendSlice(gpa, "Typed: ");
    try out.appendSlice(gpa, buffer);
    return out.toOwnedSlice(gpa);
}

pub fn userExplain(
    gpa: Allocator,
    cmd: []const u8,
    exit_code: []const u8,
    output: []const u8,
) Allocator.Error![]u8 {
    // The end of the output has the error. Keep only that.
    const max_output = 6000;
    const tail = if (output.len > max_output) output[output.len - max_output ..] else output;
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

//! Completion specs: the sub-commands and flags of each tool.
//! The data is in specs_data.zig, and this file does the lookup.
//! It runs on every key press, so no allocation and no I/O.

const std = @import("std");
const platform = @import("platform.zig");

pub const Opt = struct {
    /// All spellings, for example "-m" and "--message".
    names: []const []const u8,
    desc: []const u8 = "",
    /// True when the next word belongs to this flag.
    takes_arg: bool = false,
};

pub const Cmd = struct {
    name: []const u8,
    desc: []const u8 = "",
    /// Most used first. The first match becomes the grey text.
    subs: []const Cmd = &.{},
    opts: []const Opt = &.{},
};

pub const commands: []const Cmd = @import("specs_data.zig").commands;

pub const max_hints = 5;

pub const Hint = struct {
    name: []const u8,
    desc: []const u8,
};

pub const Result = struct {
    /// Text to add after the cursor, or empty.
    ghost: []const u8 = "",
    hints: [max_hints]Hint = undefined,
    hint_count: usize = 0,

    fn addHint(self: *Result, name: []const u8, desc: []const u8) void {
        if (self.hint_count < max_hints) {
            self.hints[self.hint_count] = .{ .name = name, .desc = desc };
            self.hint_count += 1;
        }
    }
};

fn findCmd(list: []const Cmd, name: []const u8) ?*const Cmd {
    for (list) |*c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
}

fn findOpt(list: []const Opt, name: []const u8) ?*const Opt {
    for (list) |*o| {
        for (o.names) |n| {
            if (std.mem.eql(u8, n, name)) return o;
        }
    }
    return null;
}

/// Start of the command the cursor is in: after the last | ; & or newline.
fn lastSegment(buffer: []const u8) ?[]const u8 {
    var start: usize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < buffer.len) : (i += 1) {
        const c = buffer[i];
        if (quote != 0) {
            if (c == platform.escape and quote == '"') {
                i += 1;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        switch (c) {
            '\'', '"' => quote = c,
            platform.escape => i += 1,
            '|', ';', '\n', '(' => start = i + 1,
            // "foreach { git st" in PowerShell.
            '{' => if (platform.is_windows) {
                start = i + 1;
            },
            // The "&" in "2>&1" and "&>file" is a redirect, so the command goes on.
            '&' => {
                const after_arrow = i > 0 and (buffer[i - 1] == '>' or buffer[i - 1] == '<');
                const before_arrow = i + 1 < buffer.len and buffer[i + 1] == '>';
                if (!after_arrow and !before_arrow) start = i + 1;
            },
            else => {},
        }
    }
    // We can't suggest anything inside an open quote.
    if (quote != 0) return null;
    if (start > buffer.len) return null;
    return buffer[start..];
}

pub const Where = enum {
    /// An empty line or an open quote.
    nothing,
    /// The command name itself is being typed.
    command,
    /// A sub-command, a flag or a plain argument comes next.
    argument,
    /// The value of a flag comes next.
    flag_value,
};

/// Where the cursor is, in terms of the command being typed.
pub const Context = struct {
    where: Where = .nothing,
    /// First word of the command, for example "git".
    root: []const u8 = "",
    /// Deepest sub-command we know. Null when the tool has no spec.
    cmd: ?*const Cmd = null,
    /// The word under the cursor. Empty right after a space.
    partial: []const u8 = "",
    /// How many plain words came after the deepest sub-command.
    /// "git push origin " has one: "origin".
    args: usize = 0,
};

/// The last word of `segment`. A space after a backslash doesn't end a word.
fn trailingWord(segment: []const u8) []const u8 {
    var start = segment.len;
    while (start > 0) : (start -= 1) {
        const c = segment[start - 1];
        if ((c == ' ' or c == '\t') and !(start >= 2 and segment[start - 2] == platform.escape)) break;
    }
    return segment[start..];
}

/// Words that go before the real command, like "sudo".
fn isWrapper(word: []const u8) bool {
    const list = [_][]const u8{ "sudo", "doas", "env", "time", "nohup", "exec", "command", "builtin", "noglob", "nocorrect" };
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

/// Redirects like ">out.txt", "2>&1", "<in" and "&>log". Null for a normal word.
/// True when the file name is the next word, like after a lone ">".
fn redirect(word: []const u8) ?bool {
    var i: usize = 0;
    while (i < word.len and std.ascii.isDigit(word[i])) i += 1;
    if (i + 1 < word.len and word[i] == '&' and word[i + 1] == '>') i += 1;
    if (i == word.len or (word[i] != '>' and word[i] != '<')) return null;
    while (i < word.len and std.mem.indexOfScalar(u8, "<>&|", word[i]) != null) i += 1;
    return i == word.len;
}

pub fn context(buffer: []const u8) Context {
    return contextIn(commands, buffer);
}

pub fn contextIn(list: []const Cmd, buffer: []const u8) Context {
    var ctx: Context = .{};
    const segment = lastSegment(buffer) orelse return ctx;
    // The word under the cursor. "my\ file" is one word.
    const tail = trailingWord(segment);
    const ends_with_space = segment.len > 0 and tail.len == 0;

    var words = std.mem.tokenizeAny(u8, segment, " \t");
    var first = words.next() orelse return ctx;
    // Skip what comes before the command: "sudo", "time", "VAR=value".
    // While you type one of these, it's a command name like any other.
    while (std.mem.indexOfScalar(u8, first, '=') != null or
        (isWrapper(first) and (words.peek() != null or ends_with_space)))
    {
        first = words.next() orelse return ctx;
    }
    ctx.root = first;
    if (words.peek() == null and !ends_with_space) {
        ctx.where = .command;
        // Not `first`, because "./My\ " is one word that continues after the space.
        ctx.partial = tail;
        return ctx;
    }

    ctx.cmd = findCmd(list, first);
    ctx.where = .argument;
    var skip_next = false;
    while (words.next()) |word| {
        const is_last = words.peek() == null and !ends_with_space;
        if (is_last) {
            ctx.partial = tail;
            if (skip_next) ctx.where = .flag_value;
            return ctx;
        }
        if (skip_next) {
            skip_next = false;
            continue;
        }
        // A redirect isn't an argument. After a lone ">" the next word is its file.
        if (redirect(word)) |file_is_next| {
            skip_next = file_is_next;
            continue;
        }
        const cmd = ctx.cmd orelse {
            if (word.len > 0 and word[0] != '-') ctx.args += 1;
            continue;
        };
        if (word.len > 0 and word[0] == '-') {
            // "--flag=value" has its value inside.
            if (std.mem.indexOfScalar(u8, word, '=') != null) continue;
            if (findOpt(cmd.opts, word)) |o| skip_next = o.takes_arg;
            continue;
        }
        if (findCmd(cmd.subs, word)) |sub| {
            ctx.cmd = sub;
            ctx.args = 0;
        } else {
            ctx.args += 1;
        }
    }
    if (skip_next) ctx.where = .flag_value;
    return ctx;
}

pub fn complete(buffer: []const u8) Result {
    return completeIn(commands, buffer);
}

pub fn completeIn(list: []const Cmd, buffer: []const u8) Result {
    var result: Result = .{};
    const ctx = contextIn(list, buffer);
    if (ctx.where != .argument) return result;
    const cmd = ctx.cmd orelse return result;
    const partial = ctx.partial;

    if (partial.len > 0 and partial[0] == '-') {
        for (cmd.opts) |*o| {
            for (o.names) |n| {
                if (n.len > partial.len and std.mem.startsWith(u8, n, partial)) {
                    if (result.ghost.len == 0 and partial.len >= 2) result.ghost = n[partial.len..];
                    result.addHint(n, o.desc);
                    break;
                }
            }
        }
        return result;
    }

    // A sub-command comes first. After another word it's free text: "claude fix the lo".
    if (ctx.args > 0) return result;
    for (cmd.subs) |*s| {
        if (!std.mem.startsWith(u8, s.name, partial)) continue;
        if (s.name.len == partial.len) {
            // Already complete.
            result.ghost = "";
            result.hint_count = 0;
            return result;
        }
        if (result.ghost.len == 0 and partial.len >= 1) result.ghost = s.name[partial.len..];
        result.addHint(s.name, s.desc);
    }
    return result;
}

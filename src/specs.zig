//! Completion specs: what sub-commands and flags a tool has.
//! The data lives in specs_data.zig. This file is the lookup engine.
//! No allocation, no I/O. It runs on every key press.

const std = @import("std");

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
    /// Most used first. The first match becomes the ghost text.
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
    /// Text to add after the cursor. Empty when there is nothing good.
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
            if (c == '\\' and quote == '"') {
                i += 1;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        switch (c) {
            '\'', '"' => quote = c,
            '\\' => i += 1,
            '|', ';', '&', '\n', '(' => start = i + 1,
            else => {},
        }
    }
    // Inside an open quote we know nothing useful.
    if (quote != 0) return null;
    if (start > buffer.len) return null;
    return buffer[start..];
}

pub const Where = enum {
    /// Nothing useful is known (empty line, open quote).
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

/// The last word of `segment`. A space after a backslash does not end a word.
fn trailingWord(segment: []const u8) []const u8 {
    var start = segment.len;
    while (start > 0) : (start -= 1) {
        const c = segment[start - 1];
        if ((c == ' ' or c == '\t') and !(start >= 2 and segment[start - 2] == '\\')) break;
    }
    return segment[start..];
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
    // Skip "sudo" and "VAR=value" in front of the command.
    while (std.mem.eql(u8, first, "sudo") or std.mem.indexOfScalar(u8, first, '=') != null) {
        first = words.next() orelse return ctx;
    }
    ctx.root = first;
    if (words.peek() == null and !ends_with_space) {
        ctx.where = .command;
        ctx.partial = first;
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

/// Look at the line so far and say what could come next.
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

    for (cmd.subs) |*s| {
        if (!std.mem.startsWith(u8, s.name, partial)) continue;
        if (s.name.len == partial.len) {
            // Already complete. Nothing to add.
            result.ghost = "";
            result.hint_count = 0;
            return result;
        }
        if (result.ghost.len == 0 and partial.len >= 1) result.ghost = s.name[partial.len..];
        result.addHint(s.name, s.desc);
    }
    return result;
}

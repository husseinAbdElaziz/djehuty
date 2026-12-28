//! Ways to write a secret in PowerShell that redact.zig doesn't know. Only used on Windows.
//! The secret can be anywhere in the command, so this hides the whole command.

const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("redact.zig");

/// Returns a copy of `text` without these commands. Caller frees.
pub fn redact(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var start: usize = 0;
    while (true) {
        const end = commandEnd(text, start);
        const command = std.mem.trimEnd(u8, text[start..end], "\r");
        try out.appendSlice(gpa, if (hasSecret(command) or holdsPassword(text, command)) base.mask else command);
        try out.appendSlice(gpa, text[start + command.len .. end]);
        if (end == text.len) break;
        try out.append(gpa, '\n');
        start = end + 1;
    }
    return out.toOwnedSlice(gpa);
}

/// A line that ends with a backtick or "|" goes on in the next one.
/// A text block that starts with @' or @" goes on until '@ or "@.
fn commandEnd(text: []const u8, start: usize) usize {
    var from = start;
    while (std.mem.indexOfScalarPos(u8, text, from, '\n')) |end| {
        const line = std.mem.trimEnd(u8, text[from..end], " \t\r");
        if (opensBlock(line)) {
            const close = std.mem.indexOfPos(u8, text, end, &.{ '\n', line[line.len - 1], '@' }) orelse return text.len;
            from = close + 1;
            continue;
        }
        if (!std.mem.endsWith(u8, line, "`") and !std.mem.endsWith(u8, line, "|")) return end;
        from = end + 1;
    }
    return text.len;
}

fn opensBlock(line: []const u8) bool {
    return std.mem.endsWith(u8, line, "@'") or std.mem.endsWith(u8, line, "@\"");
}

/// "$p = 'hunter2'", when another line gives $p to ConvertTo-SecureString.
fn holdsPassword(text: []const u8, command: []const u8) bool {
    const line = std.mem.trimStart(u8, command, " \t");
    if (line.len < 2 or line[0] != '$') return false;
    var end: usize = 1;
    while (end < line.len and isNameChar(line[end])) end += 1;
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, line[end..], " \t"), "=")) return false;
    const name = line[0..end];
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |other| {
        if (!has(other, "ConvertTo-SecureString")) continue;
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(other, from, name)) |at| : (from = at + 1) {
            const after = at + name.len;
            if (after == other.len or !isNameChar(other[after])) return true;
        }
    }
    return false;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// True when a value starts with "(" or "@". The other filter can't tell where it ends.
fn hasOddValue(command: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, command, i, '=')) |eq| : (i = eq + 1) {
        // "==", "!=" and "<=" compare, they don't set a value.
        if (eq > 0 and std.mem.indexOfScalar(u8, "=!<>", command[eq - 1]) != null) continue;
        const value = std.mem.trimStart(u8, command[eq + 1 ..], " \t");
        if (value.len > 0 and (value[0] == '(' or value[0] == '@')) return true;
    }
    return false;
}

/// "Server=db;User Id=sa;Pwd=hunter2"
fn hasConnectionPassword(command: []const u8) bool {
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(command, from, "pwd=")) |at| : (from = at + 1) {
        if (at > 0 and std.mem.indexOfScalar(u8, ";\"' ", command[at - 1]) != null) return true;
    }
    return false;
}

fn hasSecret(command: []const u8) bool {
    if (has(command, "ConvertTo-SecureString") or has(command, "/pass:") or has(command, "/password:")) return true;
    if (has(command, "NetworkCredential") or hasConnectionPassword(command)) return true;
    if (setsWithBraces(command) or givesNetPassword(command)) return true;

    var secret_name = false;
    var sets = has(command, "SetEnvironmentVariable");
    const env = has(command, "env:");
    var i: usize = 0;
    while (i < command.len) {
        const from = i;
        while (i < command.len and (std.ascii.isAlphanumeric(command[i]) or command[i] == '_' or command[i] == '-')) i += 1;
        const word = command[from..i];
        i += 1;
        if (word.len == 0) continue;
        if (base.classifyName(word).kind != .none) secret_name = true;
        if (isAny(word, &.{ "Set-Variable", "New-Variable", "sv", "nv" })) sets = true;
        if (env and isAny(word, &.{ "Set-Item", "New-Item", "Set-Content", "si", "ni", "sc" })) sets = true;
        // PowerShell also takes "-Val" for "-Value".
        if (word.len >= 3 and std.ascii.startsWithIgnoreCase("-Value", word)) sets = true;
        // The password of "schtasks /create".
        if (from > 0 and command[from - 1] == '/' and isAny(word, &.{"rp"})) return true;
    }
    if (!secret_name) return false;
    // The value is on the next line.
    const more_lines = has(command, "`\n") or has(command, "`\r\n");
    return sets or more_lines or hasOddValue(command);
}

/// ${env:API_TOKEN} = "..."
fn setsWithBraces(command: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, command, i, "${")) |open| {
        const close = std.mem.indexOfScalarPos(u8, command, open, '}') orelse return false;
        i = close + 1;
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, command[i..], " \t"), "=")) continue;
        const full = command[open + 2 .. close];
        const name = if (std.mem.lastIndexOfScalar(u8, full, ':')) |colon| full[colon + 1 ..] else full;
        if (base.classifyName(name).kind != .none) return true;
    }
    return false;
}

/// "net user bob <password>" and "net use Z: \\server\share <password>"
fn givesNetPassword(command: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, command, " \t\r\n;|&()");
    while (words.next()) |word| {
        if (!isAny(word, &.{ "net", "net.exe", "net1" })) continue;
        const sub = words.next() orelse return false;
        const user = isAny(sub, &.{"user"});
        if (!user and !isAny(sub, &.{"use"})) continue;
        var plain: usize = 0;
        while (words.next()) |arg| {
            if (arg[0] == '/' or std.mem.eql(u8, arg, "*")) continue;
            // The drive and the share.
            if (!user and (std.mem.startsWith(u8, arg, "\\\\") or (arg.len == 2 and arg[1] == ':'))) continue;
            plain += 1;
        }
        // With "net user" the first one is the name.
        return plain > @intFromBool(user);
    }
    return false;
}

fn has(text: []const u8, part: []const u8) bool {
    return std.ascii.findIgnoreCase(text, part) != null;
}

fn isAny(word: []const u8, list: []const []const u8) bool {
    for (list) |one| if (std.ascii.eqlIgnoreCase(word, one)) return true;
    return false;
}

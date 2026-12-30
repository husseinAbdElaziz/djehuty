const std = @import("std");
const rl = @import("readline.zig");

/// Replaces aliases, so the daemon sees "git checkout " for "gco ". Empty without an alias.
pub fn expand(buf: []u8, line: []const u8) []const u8 {
    var seen: [8][64]u8 = undefined;
    var len: usize = 0;
    var full = line;
    // An alias can use another alias. Stop at one that uses itself, like the shell.
    for (0..seen.len) |i| {
        const end = std.mem.indexOfAny(u8, full, " \t\n") orelse break;
        if (end == 0 or end >= seen[0].len) break;
        const name = full[0..end];
        const known = for (seen[0..i]) |*old| {
            if (std.mem.eql(u8, std.mem.sliceTo(old, 0), name)) break true;
        } else false;
        if (known) break;
        @memcpy(seen[i][0..end], name);
        seen[i][end] = 0;
        const alias = rl.find_alias(seen[i][0..end :0]) orelse break;
        const value = std.mem.span(alias.value orelse break);
        const rest = full.len - end;
        if (value.len + rest > buf.len) break;
        @memmove(buf[value.len..][0..rest], full[end..]);
        @memcpy(buf[0..value.len], value);
        len = value.len + rest;
        full = buf[0..len];
    }
    return buf[0..len];
}

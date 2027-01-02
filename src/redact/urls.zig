//! Passwords and tokens in a URL.

const std = @import("std");
const helpers = @import("test_helpers.zig");
const expectRedacted = helpers.expectRedacted;
const Allocator = std.mem.Allocator;
const Output = @import("output.zig").Output;
const mask = @import("output.zig").mask;
const scan = @import("scan.zig");
const openQuote = scan.openQuote;
const isSpace = scan.isSpace;
const tokenAt = @import("tokens.zig").tokenAt;

/// Hides the password in the URL that has its "://" at `i`.
/// Returns where to continue, or null when there's nothing to hide.
pub fn hide(out: *Output, i: usize) Allocator.Error!?usize {
    const rest = out.input[i..];
    // In JSON it can be ":\/\/".
    for ([_][]const u8{ "://", ":\\/\\/" }) |slashes| {
        if (std.mem.startsWith(u8, rest, slashes)) return hidePlain(out, i, i + slashes.len);
    }
    if (std.ascii.startsWithIgnoreCase(rest, "%3A%2F%2F")) return hideEncoded(out, i);
    return null;
}

/// "://user:password@host" and "://longtoken@host".
/// `i` is at the ":", `start` is after the slashes.
fn hidePlain(out: *Output, i: usize, start: usize) Allocator.Error!?usize {
    const input = out.input;
    // The URL ends at a space. In quotes or in <...> it ends where they close.
    // A quote inside a password doesn't end it.
    var closer = openQuote(input, i);
    if (closer == 0 and inAngleBrackets(input, i)) closer = '>';
    var end = start;
    while (end < input.len) : (end += 1) {
        const c = input[end];
        if (isSpace(c) or c == '\n' or c == '\r') break;
        if (closer != 0 and c == closer) break;
    }
    // In JSON inside a shell string, \" closes it.
    if (closer != 0 and end > start and end < input.len and input[end - 1] == '\\') end -= 1;

    const url = input[start..end];
    var first_slash = std.mem.indexOfScalar(u8, url, '/') orelse url.len;
    if (first_slash > 0 and first_slash < url.len and url[first_slash - 1] == '\\') first_slash -= 1;
    const first_at = std.mem.indexOfScalar(u8, url, '@') orelse return null;
    const head = url[0..@min(first_slash, first_at)];

    if (std.mem.indexOfScalar(u8, head, ':')) |c| {
        if (isNumber(head[c + 1 ..]) and first_at > first_slash) {
            // "host:8080/path?mail=a@b" is a port. "bob:123/abc@host" is a password.
            // A host has a dot or is "localhost". Or the "@" comes after the "?".
            const host = url[0..c];
            const query = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
            if (query < first_at or std.mem.indexOfScalar(u8, host, '.') != null or std.ascii.eqlIgnoreCase(host, "localhost")) return null;
        }
        // A password can have "@" and "/" in it, so hide up to the last "@".
        const last_at = std.mem.lastIndexOfScalar(u8, url, '@').?;
        const user = url[0..c];
        // A token can be the user name: "https://ghp_...:x-oauth-basic@github.com".
        const user_is_token = user.len >= 20 or tokenAt(url, 0, 0) != null;
        if (last_at <= c + 1 and !user_is_token) return null;
        try out.keep(i, start);
        try out.add(if (user_is_token) mask else user);
        try out.add(":");
        if (last_at > c + 1) try out.add(mask);
        return start + last_at;
    }
    // No colon: "https://ghp_xxx@github.com". Short names like "git@" stay.
    if (first_at < first_slash and (first_at >= 20 or tokenAt(url, 0, 0) != null)) {
        try out.keepThenMask(i, start);
        return start + first_at;
    }
    return null;
}

/// A URL inside another URL: "%3A%2F%2Fuser%3Apassword%40host". `i` is at the "%3A".
fn hideEncoded(out: *Output, i: usize) Allocator.Error!?usize {
    const input = out.input;
    const start = i + "%3A%2F%2F".len;
    var end = start;
    while (end < input.len) : (end += 1) {
        switch (input[end]) {
            ' ', '\t', '\n', '\r', '"', '\'', '`', '&', '#' => break,
            else => {},
        }
    }
    const url = input[start..end];
    const at = std.ascii.findIgnoreCase(url, "%40") orelse return null;
    const slash = std.ascii.findIgnoreCase(url, "%2F") orelse url.len;
    if (at > slash) return null;
    const colon = std.ascii.findIgnoreCase(url[0..at], "%3A") orelse return null;
    if (at <= colon + 3) return null;
    try out.keepThenMask(i, start + colon + 3);
    return start + at;
}

/// True for a URL like <https://...>. `i` is at its "://".
fn inAngleBrackets(input: []const u8, i: usize) bool {
    var k = i;
    while (k > 0 and (std.ascii.isAlphanumeric(input[k - 1]) or input[k - 1] == '+' or input[k - 1] == '.' or input[k - 1] == '-')) k -= 1;
    return k > 0 and input[k - 1] == '<';
}

fn isNumber(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return text.len > 0;
}

test "url credentials" {
    try expectRedacted(
        "git clone https://bob:hunter2@github.com/a/b.git",
        "git clone https://bob:[REDACTED]@github.com/a/b.git",
    );
    try expectRedacted("curl http://localhost:8080/x", "curl http://localhost:8080/x");
}

test "scan: passwords in URLs" {
    try expectRedacted("psql postgres://admin:123/abc@db/app", "psql postgres://admin:[REDACTED]@db/app");
    try expectRedacted("psql \"postgres://bob:pa'ss@db.example.com/app\"", "psql \"postgres://bob:[REDACTED]@db.example.com/app\"");
    try expectRedacted("psql postgres://bob:pa<ss@host/db", "psql postgres://bob:[REDACTED]@host/db");
    try expectRedacted(
        "\"dsn\":\"postgres:\\/\\/bob:hunter2@db.internal\\/app\"",
        "\"dsn\":\"postgres:\\/\\/bob:[REDACTED]@db.internal\\/app\"",
    );
    try expectRedacted("next=https%3A%2F%2Fbob%3Ahunter2%40host%2Fdb", "next=https%3A%2F%2Fbob%3A[REDACTED]%40host%2Fdb");
}

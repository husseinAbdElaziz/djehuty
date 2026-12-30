//! Names that say "the value after me is a secret": DB_PASSWORD, --api-key, Authorization.

const std = @import("std");
const testing = std.testing;
const inList = @import("scan.zig").inList;

/// Parts of a name that mean a secret: DB_PASSWORD, client-secret, auth.token
const secret_words = [_][]const u8{
    "password", "passwd",     "passphrase",  "secret", "token",
    "apikey",   "credential", "credentials", "passin", "passout",
};

/// A part that ends like this is a secret too: PGPASSWORD, authtoken, secretKey.
const secret_ends = [_][]const u8{
    "password", "passwd", "passphrase", "secret", "token", "apikey", "secretkey", "privatekey", "accesskey",
};

/// Words that end with "pass" but aren't a password.
const pass_words = [_][]const u8{ "compass", "bypass", "trespass", "surpass", "overpass", "underpass", "encompass" };

/// "<this>_key" isn't a secret.
const plain_keys = [_][]const u8{
    "primary",   "foreign", "public", "sort", "partition", "cache",     "map",
    "dict",      "object",  "row",    "hash", "range",     "index",     "unique",
    "composite", "group",   "order",  "join", "lookup",    "translate",
};

/// Names that end like this say where the secret is, or what kind it is:
/// "--passphrase-file x", "secret-id", "token_type"
const plain_ends = [_][]const u8{
    "file",   "path",   "dir",     "url",     "uri",    "type",    "id",       "ids",      "name",
    "names",  "stdin",  "arn",     "size",    "length", "len",     "count",    "prefix",   "suffix",
    "format", "expiry", "expires", "ttl",     "policy", "header",  "env",      "endpoint", "mode",
    "limit",  "limits", "timeout", "version", "scope",  "enabled", "required",
};

fn endsWithAny(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.endsWith(u8, word, w)) return true;
    }
    return false;
}

pub const NameKind = enum {
    /// Not a secret name.
    none,
    /// The next value is the secret.
    value,
    /// Everything up to the end of the line is the secret (HTTP headers).
    line,
};

pub const Name = struct {
    kind: NameKind = .none,
    /// More than one part, like aws_secret_access_key. Normal text never has such a name.
    multi: bool = false,
    /// The secret word is the last part: DB_PASSWORD yes, DB_PASSWORD_PROD no.
    last: bool = true,
};

/// True when one part of a name says "secret": password, authtoken, sshpass.
fn isSecretPart(part: []const u8) bool {
    if (inList(&secret_words, part)) return true;
    if (endsWithAny(&secret_ends, part)) return true;
    return part.len > 4 and std.mem.endsWith(u8, part, "pass") and !inList(&pass_words, part);
}

/// Only looks at the name. `word` can start with dashes (a flag).
pub fn classifyName(word: []const u8) Name {
    var buf: [80]u8 = undefined;
    const trimmed = std.mem.trimStart(u8, word, "-");
    if (trimmed.len == 0 or trimmed.len > buf.len) return .{};
    const is_flag = trimmed.len < word.len;

    // camelCase: accessToken, clientSecret, apiKey
    for ([_][]const u8{ "Token", "Secret", "Password", "Passwd", "Passphrase", "ApiKey", "SecretKey", "PrivateKey", "AccessKey" }) |suffix| {
        if (trimmed.len > suffix.len and std.mem.endsWith(u8, trimmed, suffix) and
            std.ascii.isLower(trimmed[trimmed.len - suffix.len - 1]))
            return .{ .kind = .value, .multi = true };
    }
    if (std.mem.eql(u8, trimmed, "apiKey")) return .{ .kind = .value, .multi = true };

    const lower = std.ascii.lowerString(&buf, trimmed);
    var first: []const u8 = "";
    var last: []const u8 = "";
    var before: []const u8 = "";
    var count: usize = 0;
    // The last part that says "secret", or 0.
    var hit: usize = 0;
    var parts = std.mem.tokenizeAny(u8, lower, "_-");
    while (parts.next()) |part| {
        before = last;
        last = part;
        count += 1;
        if (count == 1) first = part;
        if (isSecretPart(part)) hit = count;
        // "api_key" and "client-key-data", but not "primary_key".
        if (std.mem.eql(u8, part, "key") and count >= 2 and !inList(&plain_keys, before)) hit = count;
    }
    if (count == 0) return .{};
    const multi = count >= 2;

    if (std.mem.eql(u8, last, "authorization") or std.mem.eql(u8, last, "cookie")) return .{ .kind = .line, .multi = multi };
    // "MYSQL_PWD", "--pass x", "DB_PASS". Alone, "pwd" and "pass" are normal words.
    if (multi and (std.mem.eql(u8, last, "pwd") or std.mem.eql(u8, last, "auth"))) hit = count;
    if (std.mem.eql(u8, last, "pass") and (multi or is_flag)) hit = count;
    if (hit == 0) return .{};
    // "--no-password" takes no value.
    if (multi and std.mem.eql(u8, first, "no")) return .{};
    if (hit < count and inList(&plain_ends, last)) return .{};
    return .{ .kind = .value, .multi = multi, .last = hit == count };
}

test "classifyName" {
    try testing.expectEqual(NameKind.value, classifyName("DB_PASSWORD").kind);
    try testing.expectEqual(NameKind.value, classifyName("--api-key").kind);
    try testing.expectEqual(NameKind.value, classifyName("aws_secret_access_key").kind);
    try testing.expectEqual(NameKind.line, classifyName("Authorization").kind);
    try testing.expectEqual(NameKind.line, classifyName("Set-Cookie").kind);
    try testing.expectEqual(NameKind.none, classifyName("max_tokens").kind);
    try testing.expectEqual(NameKind.none, classifyName("tokenizer").kind);
    try testing.expectEqual(NameKind.none, classifyName("secret-id").kind);
    try testing.expectEqual(NameKind.none, classifyName("PWD").kind);
    try testing.expectEqual(NameKind.none, classifyName("key").kind);
    try testing.expectEqual(NameKind.none, classifyName("public_key").kind);
    try testing.expectEqual(NameKind.none, classifyName("--").kind);
}

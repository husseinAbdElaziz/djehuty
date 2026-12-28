//! Hides secrets before text leaves this machine.
//! Used for requests to a model, and to decide what the history can keep.
//!
//! It must not let a real secret through, and it shouldn't break normal code and
//! error messages. When it can't do both, it hides the text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");

pub const mask = "[REDACTED]";

const Body = enum {
    /// Letters and digits only.
    solid,
    /// Letters, digits, "_", "-" and ".".
    dashed,
};

const Need = enum {
    /// A digit, so words like "sk-toggle-button-group" stay.
    digit,
    /// A digit, or upper and lower case mixed.
    digit_or_case,
    /// The prefix and the length are enough.
    nothing,
};

const Prefix = struct {
    text: []const u8,
    /// The whole token length.
    min_len: usize,
    body: Body = .dashed,
    need: Need = .digit,
};

/// Well known token shapes.
const prefixes = [_]Prefix{
    .{ .text = "sk-ant-", .min_len = 20 },
    .{ .text = "sk-proj-", .min_len = 20 },
    .{ .text = "sk-", .min_len = 20 },
    .{ .text = "sk_live_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "sk_test_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "rk_live_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "rk_test_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "pk_live_", .min_len = 16, .body = .solid, .need = .digit_or_case },
    .{ .text = "ghp_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "gho_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "ghu_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "ghs_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "ghr_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "github_pat_", .min_len = 20, .need = .digit_or_case },
    .{ .text = "glpat-", .min_len = 16, .need = .digit_or_case },
    .{ .text = "glptt-", .min_len = 16, .need = .digit_or_case },
    .{ .text = "glrt-", .min_len = 16, .need = .digit_or_case },
    .{ .text = "gldt-", .min_len = 16, .need = .digit_or_case },
    .{ .text = "xoxb-", .min_len = 16 },
    .{ .text = "xoxp-", .min_len = 16 },
    .{ .text = "xoxa-", .min_len = 16 },
    .{ .text = "xoxs-", .min_len = 16 },
    .{ .text = "xoxe-", .min_len = 16 },
    .{ .text = "xoxr-", .min_len = 16 },
    .{ .text = "xapp-", .min_len = 16 },
    // An AWS key id is 20 capital letters and digits. Some have no digit at all.
    .{ .text = "AKIA", .min_len = 20, .body = .solid, .need = .nothing },
    .{ .text = "ASIA", .min_len = 20, .body = .solid, .need = .nothing },
    .{ .text = "AIza", .min_len = 30, .need = .digit_or_case },
    // Hugging Face: "hf_" and 34 letters, without digits.
    .{ .text = "hf_", .min_len = 30, .body = .solid, .need = .digit_or_case },
    .{ .text = "npm_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "pypi-", .min_len = 20, .need = .digit_or_case },
    .{ .text = "dop_v1_", .min_len = 20, .body = .solid },
    .{ .text = "doo_v1_", .min_len = 20, .body = .solid },
    .{ .text = "dor_v1_", .min_len = 20, .body = .solid },
    .{ .text = "SG.", .min_len = 20 },
    .{ .text = "hvs.", .min_len = 20, .need = .digit_or_case },
    .{ .text = "hvb.", .min_len = 20, .need = .digit_or_case },
    .{ .text = "ya29.", .min_len = 20, .need = .digit_or_case },
    .{ .text = "GOCSPX-", .min_len = 20, .need = .digit_or_case },
    .{ .text = "dckr_pat_", .min_len = 20, .need = .digit_or_case },
    .{ .text = "shpat_", .min_len = 20, .body = .solid },
    .{ .text = "shpss_", .min_len = 20, .body = .solid },
    .{ .text = "shpca_", .min_len = 20, .body = .solid },
    .{ .text = "shppa_", .min_len = 20, .body = .solid },
    .{ .text = "gsk_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "xai-", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "r8_", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "pplx-", .min_len = 20, .body = .solid, .need = .digit_or_case },
    .{ .text = "whsec_", .min_len = 20, .need = .digit_or_case },
    .{ .text = "tskey-", .min_len = 20, .need = .digit_or_case },
    .{ .text = "dapi", .min_len = 36, .body = .solid },
};

/// True for a byte that can start a known token, so we skip the search on most bytes.
const token_start: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for (prefixes) |p| table[p.text[0]] = true;
    // "eyJ...": a JWT.
    table['e'] = true;
    break :blk table;
};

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

/// Values that are never the secret itself.
const plain_values = [_][]const u8{ "true", "false", "null", "none", "nil", "undefined", "required", "optional" };

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isQuote(c: u8) bool {
    return c == '"' or c == '\'';
}

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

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

fn tokenEnd(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and isTokenChar(s[i])) i += 1;
    return i;
}

fn alnumEnd(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and std.ascii.isAlphanumeric(s[i])) i += 1;
    return i;
}

fn hasDigit(s: []const u8) bool {
    for (s) |c| {
        if (std.ascii.isDigit(c)) return true;
    }
    return false;
}

fn hasBothCases(s: []const u8) bool {
    var lower = false;
    var upper = false;
    for (s) |c| {
        if (std.ascii.isLower(c)) lower = true;
        if (std.ascii.isUpper(c)) upper = true;
    }
    return lower and upper;
}

fn lineStart(s: []const u8, pos: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, s[0..pos], '\n')) |nl| nl + 1 else 0;
}

fn lineEnd(s: []const u8, start: usize) usize {
    return std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len;
}

/// Where the command around `pos` starts. A backslash at the end of a line continues it.
fn commandStart(s: []const u8, pos: usize) usize {
    var start = lineStart(s, pos);
    while (start >= 2 and s[start - 2] == '\\') start = lineStart(s, start - 2);
    return start;
}

fn lineHas(s: []const u8, pos: usize, needle: []const u8) bool {
    return std.mem.indexOf(u8, s[lineStart(s, pos)..lineEnd(s, pos)], needle) != null;
}

/// True when only punctuation is left on this line after `pos`.
fn lastOnLine(s: []const u8, pos: usize) bool {
    const rest = std.mem.trim(u8, s[pos..lineEnd(s, pos)], " \t\r,;\"')}]");
    return rest.len == 0;
}

/// "$NAME", "${NAME}" and "$(command)" only point to a secret.
fn isVarRef(v: []const u8) bool {
    if (v.len < 2 or v[0] != '$') return false;
    if (v[1] == '(') return v[v.len - 1] == ')';
    var name = v[1..];
    if (name[0] == '{') {
        if (name[name.len - 1] != '}') return false;
        name = name[1 .. name.len - 1];
    }
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

/// "eyJ..." with two dots is a JWT.
fn jwtEnd(s: []const u8, start: usize) ?usize {
    if (!std.mem.startsWith(u8, s[start..], "eyJ")) return null;
    var i = start;
    var dots: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '.') {
            dots += 1;
        } else if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '=')) {
            break;
        }
    }
    if (dots >= 2 and i - start >= 30) return i;
    return null;
}

/// A token can't start in the middle of a word, but it can come right after an escape
/// like "\n" or "%20". `fresh` is the place after a color code.
fn tokenBoundary(s: []const u8, i: usize, fresh: usize) bool {
    if (i == 0 or i == fresh) return true;
    const p = s[i - 1];
    if (!std.ascii.isAlphanumeric(p)) return true;
    if (i >= 2 and s[i - 2] == '\\' and (p == 'n' or p == 't' or p == 'r')) return true;
    return i >= 3 and s[i - 3] == '%' and std.ascii.isHex(s[i - 2]) and std.ascii.isHex(p);
}

/// The end of the token or JWT that starts at `i`, or null.
fn tokenAt(s: []const u8, i: usize, fresh: usize) ?usize {
    if (!token_start[s[i]] or !tokenBoundary(s, i, fresh)) return null;
    for (prefixes) |p| {
        if (!std.mem.startsWith(u8, s[i..], p.text)) continue;
        const from = i + p.text.len;
        const end = if (p.body == .solid) alnumEnd(s, from) else tokenEnd(s, from);
        const body = s[from..end];
        const fits = switch (p.need) {
            .digit => hasDigit(body),
            .digit_or_case => hasDigit(body) or hasBothCases(body),
            .nothing => true,
        };
        if (end - i >= p.min_len and fits) return end;
        break;
    }
    return jwtEnd(s, i);
}

/// True when a backslash at `i` escapes the next byte inside a quote `q`.
/// In the shell '...' has no escapes, but Python and JavaScript use "\'" there.
/// So "\'" counts when there's one more quote later on the line.
fn hides(s: []const u8, i: usize, q: u8, line_end: usize) bool {
    if (q != '\'') return true;
    if (i + 1 >= line_end or s[i + 1] != '\'') return false;
    return std.mem.indexOfScalarPos(u8, s[0..line_end], i + 2, '\'') != null;
}

/// The closing quote for the one at `open`, before `limit`. Null when it never closes.
fn quoteEnd(s: []const u8, open: usize, limit: usize) ?usize {
    const q = s[open];
    var i = open + 1;
    while (i < limit) : (i += 1) {
        if (s[i] == '\\' and hides(s, i, q, lineEnd(s, i))) {
            i += 1;
        } else if (s[i] == q) {
            return i;
        }
    }
    return null;
}

/// The closing bracket for "$(" or "${". `open` is at the bracket.
fn groupEnd(s: []const u8, open: usize, limit: usize) ?usize {
    const a = s[open];
    const b: u8 = if (a == '(') ')' else '}';
    var depth: usize = 0;
    var i = open;
    while (i < limit) : (i += 1) {
        if (s[i] == a) depth += 1;
        if (s[i] == b) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// The quote that's open at `pos`, counting from the start of the line, or 0.
fn openQuote(s: []const u8, pos: usize) u8 {
    var q: u8 = 0;
    var i = lineStart(s, pos);
    while (i < pos) : (i += 1) {
        const c = s[i];
        if (c == '\\' and q != '\'') {
            i += 1;
        } else if (q == 0) {
            if (isQuote(c) or c == '`') q = c;
        } else if (c == q) {
            q = 0;
        }
    }
    return q;
}

/// The end of the secret that starts at `start`. It's one word, like the shell reads it,
/// so quoted and escaped parts belong to it: abc"d e"'f', ab\ cd, $'x', $(cmd).
/// The secret can have ";" or "&" in it. It ends at a space, at the end of the line,
/// at the quote around it (`outer`), or at a byte of `stop`.
fn secretEnd(s: []const u8, start: usize, outer: u8, stop: []const u8) usize {
    const limit = lineEnd(s, start);
    var i = start;
    while (i < limit) {
        const c = s[i];
        if (isSpace(c) or c == '\r') break;
        if (outer != 0 and c == outer) break;
        if (std.mem.indexOfScalar(u8, stop, c) != null) break;
        if (c == '\\') {
            i = if (outer == 0 or hides(s, i, outer, limit)) @min(i + 2, limit) else i + 1;
            continue;
        }
        if (isQuote(c) or c == '`') {
            if (quoteEnd(s, i, limit)) |close| {
                i = close + 1;
                continue;
            }
        }
        if (c == '$' and i + 1 < limit and (s[i + 1] == '(' or s[i + 1] == '{')) {
            if (groupEnd(s, i + 1, limit)) |close| {
                i = close + 1;
                continue;
            }
        }
        i += 1;
    }
    return i;
}

/// "getToken()" and "os.environ[...]" are code, a call or a lookup.
fn looksLikeCode(s: []const u8, start: usize, end: usize) bool {
    const value = s[start..end];
    const open = std.mem.indexOfAny(u8, value, "([") orelse return false;
    if (open == 0 or std.ascii.isDigit(value[0])) return false;
    for (value[0..open]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.')) return false;
    }
    const closer: u8 = if (value[open] == '(') ')' else ']';
    return std.mem.indexOfScalarPos(u8, s[0..lineEnd(s, start)], start + open, closer) != null;
}

/// Returns a copy of `input` with the secrets replaced. Caller frees.
pub fn redact(gpa: Allocator, input: []const u8) Allocator.Error![]u8 {
    if (!platform.is_windows) return redactPlain(gpa, input);
    // PowerShell goes first, because it looks for words that the other filter would hide.
    const text = try @import("redact_powershell.zig").redact(gpa, input);
    defer gpa.free(text);
    return redactPlain(gpa, text);
}

/// Without the PowerShell ways to write a secret.
pub fn redactPlain(gpa: Allocator, input: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, input.len + 16);

    // A new word starts here, even if the byte before looks like a part of it.
    var fresh: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        // Private key blocks: hide everything up to the END line.
        if (c == '-' and std.mem.startsWith(u8, input[i..], "-----BEGIN ")) {
            const first_line = input[i..lineEnd(input, i)];
            if (std.mem.indexOf(u8, first_line, "PRIVATE KEY") != null) {
                var end = input.len;
                if (std.mem.indexOfPos(u8, input, i + 11, "-----END ")) |e| {
                    end = lineEnd(input, e);
                }
                try out.appendSlice(gpa, mask);
                i = end;
                continue;
            }
        }

        if (c == ':') {
            // "://", or ":\/\/" in JSON.
            const skip: usize = if (std.mem.startsWith(u8, input[i..], "://"))
                3
            else if (std.mem.startsWith(u8, input[i..], ":\\/\\/"))
                5
            else
                0;
            if (skip > 0) {
                if (try redactUrl(gpa, &out, input, i, i + skip)) |next| {
                    i = next;
                    continue;
                }
            }
        }
        if (c == '%' and std.ascii.startsWithIgnoreCase(input[i..], "%3A%2F%2F")) {
            if (try redactEncodedUrl(gpa, &out, input, i)) |next| {
                i = next;
                continue;
            }
        }

        // A color code like ESC[32m. The text after it is a new word.
        if (c == 0x1b and i + 1 < input.len and input[i + 1] == '[') {
            var e = i + 2;
            while (e < input.len and (std.ascii.isDigit(input[e]) or input[e] == ';' or input[e] == ':' or input[e] == '?')) e += 1;
            if (e < input.len and std.ascii.isAlphabetic(input[e])) e += 1;
            try out.appendSlice(gpa, input[i..e]);
            i = e;
            fresh = e;
            continue;
        }
        // A line break written as "\n". The text after it is a new word.
        if (c == '\\' and i + 1 < input.len and (input[i + 1] == 'n' or input[i + 1] == 't' or input[i + 1] == 'r')) {
            try out.appendSlice(gpa, input[i .. i + 2]);
            i += 2;
            fresh = i;
            continue;
        }

        if (tokenAt(input, i, fresh)) |end| {
            try out.appendSlice(gpa, mask);
            i = end;
            continue;
        }

        const word_start = isWordChar(c) and (i == 0 or i == fresh or !isWordChar(input[i - 1]));
        if (!word_start) {
            try out.append(gpa, c);
            i += 1;
            continue;
        }

        // The word. Stop where a token or a key block starts, like "-ghp_..." in a diff.
        var w = i + 1;
        while (w < input.len and isWordChar(input[w])) : (w += 1) {
            if (tokenAt(input, w, fresh) != null) break;
            if (input[w] == '-' and std.mem.startsWith(u8, input[w..], "-----BEGIN ")) break;
        }
        const word = input[i..w];

        if (try redactShortFlag(gpa, &out, input, i, w)) |next| {
            i = next;
            continue;
        }

        var name = classifyName(word);
        // "?key=..." in a URL.
        if (name.kind == .none and std.ascii.eqlIgnoreCase(word, "key") and i > 0 and
            (input[i - 1] == '?' or input[i - 1] == '&') and w < input.len and input[w] == '=')
        {
            name = .{ .kind = .value, .multi = true };
        }
        if (name.kind != .none) {
            if (try redactAfterName(gpa, &out, input, i, w, name)) |next| {
                i = next;
                continue;
            }
        }
        try out.appendSlice(gpa, word);
        i = w;
    }
    return out.toOwnedSlice(gpa);
}

/// "://user:password@host" and "://longtoken@host".
/// `i` is at the ":", `start` is after the slashes.
fn redactUrl(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8, i: usize, start: usize) Allocator.Error!?usize {
    // The URL ends at a space. In quotes or in <...> it ends where they close.
    // A quote inside a password doesn't end it.
    var closer = openQuote(input, i);
    if (closer == 0) {
        var k = i;
        while (k > 0 and (std.ascii.isAlphanumeric(input[k - 1]) or input[k - 1] == '+' or input[k - 1] == '.' or input[k - 1] == '-')) k -= 1;
        if (k > 0 and input[k - 1] == '<') closer = '>';
    }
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
        const after = head[c + 1 ..];
        var all_digits = after.len > 0;
        for (after) |ch| {
            if (!std.ascii.isDigit(ch)) all_digits = false;
        }
        if (all_digits and first_at > first_slash) {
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
        try out.appendSlice(gpa, input[i..start]);
        try out.appendSlice(gpa, if (user_is_token) mask else user);
        try out.append(gpa, ':');
        if (last_at > c + 1) try out.appendSlice(gpa, mask);
        return start + last_at;
    }
    // No colon: "https://ghp_xxx@github.com". Short names like "git@" stay.
    if (first_at < first_slash and (first_at >= 20 or tokenAt(url, 0, 0) != null)) {
        try out.appendSlice(gpa, input[i..start]);
        try out.appendSlice(gpa, mask);
        return start + first_at;
    }
    return null;
}

/// A URL inside another URL: "%3A%2F%2Fuser%3Apassword%40host". `i` is at the "%3A".
fn redactEncodedUrl(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8, i: usize) Allocator.Error!?usize {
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
    try out.appendSlice(gpa, input[i .. start + colon + 3]);
    try out.appendSlice(gpa, mask);
    return start + at;
}

const Form = enum {
    /// "-p value"
    next,
    /// "-pvalue"
    attached,
    /// Both ways.
    both,
    /// "user:password", as the next word or attached.
    userpass,
};

const ShortFlag = struct {
    tool: []const u8,
    /// One more word that must be in the command, like "login".
    sub: []const u8 = "",
    flag: []const u8,
    form: Form,
    /// False: longer names count too. "mysql" then also finds "mysqldump".
    whole: bool = true,
};

/// Flags that carry a password in well known tools.
const short_flags = [_]ShortFlag{
    .{ .tool = "curl", .flag = "-u", .form = .userpass },
    .{ .tool = "curl", .flag = "--user", .form = .userpass },
    .{ .tool = "curl", .flag = "-U", .form = .userpass },
    .{ .tool = "curl", .flag = "--proxy-user", .form = .userpass },
    .{ .tool = "http", .flag = "-a", .form = .userpass },
    .{ .tool = "http", .flag = "--auth", .form = .userpass },
    .{ .tool = "https", .flag = "-a", .form = .userpass },
    .{ .tool = "https", .flag = "--auth", .form = .userpass },
    .{ .tool = "xh", .flag = "-a", .form = .userpass },
    .{ .tool = "xh", .flag = "--auth", .form = .userpass },
    .{ .tool = "docker", .sub = "login", .flag = "-p", .form = .both },
    .{ .tool = "podman", .sub = "login", .flag = "-p", .form = .both },
    .{ .tool = "nerdctl", .sub = "login", .flag = "-p", .form = .both },
    .{ .tool = "buildah", .sub = "login", .flag = "-p", .form = .both },
    .{ .tool = "skopeo", .sub = "login", .flag = "-p", .form = .both },
    .{ .tool = "helm", .sub = "login", .flag = "-p", .form = .both },
    .{ .tool = "oc", .sub = "login", .flag = "-p", .form = .both },
    .{ .tool = "az", .sub = "login", .flag = "-p", .form = .both },
    .{ .tool = "sshpass", .flag = "-p", .form = .both },
    // "mysql -p mydb" asks for the password. Only "-pPASSWORD" holds one.
    .{ .tool = "mysql", .flag = "-p", .form = .attached, .whole = false },
    .{ .tool = "mariadb", .flag = "-p", .form = .attached, .whole = false },
    .{ .tool = "mongo", .flag = "-p", .form = .next, .whole = false },
    .{ .tool = "redis-cli", .flag = "-a", .form = .next },
    .{ .tool = "sqlcmd", .flag = "-P", .form = .both },
    .{ .tool = "bcp", .flag = "-P", .form = .both },
    .{ .tool = "plink", .flag = "-pw", .form = .both },
    .{ .tool = "pscp", .flag = "-pw", .form = .both },
    .{ .tool = "psftp", .flag = "-pw", .form = .both },
    .{ .tool = "ldap", .flag = "-w", .form = .both, .whole = false },
    .{ .tool = "7z", .flag = "-p", .form = .attached, .whole = false },
    .{ .tool = "rar", .flag = "-p", .form = .attached },
    .{ .tool = "unrar", .flag = "-p", .form = .attached },
    .{ .tool = "zip", .flag = "-P", .form = .both },
    .{ .tool = "unzip", .flag = "-P", .form = .both },
};

/// True when `name` is a word of this command, before `pos`.
/// A command can have several lines, or be a list: ["mysql", "-uroot", "-pX"].
fn toolBefore(s: []const u8, pos: usize, name: []const u8, whole: bool) bool {
    const region = s[commandStart(s, pos)..pos];
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, region, from, name)) |at| : (from = at + 1) {
        const ok_start = at == 0 or std.mem.indexOfScalar(u8, " \t\n/\\\"'`;|&([,=", region[at - 1]) != null;
        var end = at + name.len;
        // On Windows the name can be "curl.exe".
        for ([_][]const u8{ ".exe", ".cmd", ".bat" }) |ext| {
            if (std.ascii.startsWithIgnoreCase(region[end..], ext)) end += ext.len;
        }
        const ok_end = !whole or end == region.len or std.mem.indexOfScalar(u8, " \t\n\"'`,\\", region[end]) != null;
        if (ok_start and ok_end) return true;
    }
    return false;
}

/// Checks if input[start..w] is a flag with a password.
fn redactShortFlag(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8, start: usize, w: usize) Allocator.Error!?usize {
    const word = input[start..w];
    if (word.len < 2 or word[0] != '-') return null;

    for (short_flags) |f| {
        const long = f.flag.len > 2;
        // Where the value starts.
        var v: usize = undefined;
        if (std.mem.eql(u8, word, f.flag)) {
            if (w >= input.len) continue;
            if (isSpace(input[w])) {
                if (f.form == .attached) continue;
                v = w;
                while (v < input.len and isSpace(input[v])) v += 1;
                // The next flag isn't a value.
                if (v >= input.len or input[v] == '-') continue;
            } else if (long and input[w] == '=') {
                v = w + 1;
            } else if (!long and f.form != .next) {
                // -p'hunter2': the value doesn't start with a letter.
                v = w;
            } else continue;
        } else if (!long and f.form != .next and std.mem.startsWith(u8, word, f.flag)) {
            v = start + 2;
        } else continue;

        if (!toolBefore(input, start, f.tool, f.whole)) continue;
        if (f.sub.len > 0 and !toolBefore(input, start, f.sub, true)) continue;
        if (try maskFlagValue(gpa, out, input, start, v, f.form == .userpass)) |next| return next;
    }
    return null;
}

/// Hide the flag value that starts at `v`. `start` is where the flag starts.
fn maskFlagValue(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8, start: usize, v: usize, userpass: bool) Allocator.Error!?usize {
    if (v >= input.len) return null;
    const outer = openQuote(input, v);
    switch (input[v]) {
        ';', '&', '|', '<', '>', ')', ']', ',', '\n', '\r' => return null,
        else => {},
    }
    const end = secretEnd(input, v, outer, "");
    if (end == v) return null;

    // Drop the quotes when one pair goes around all of it.
    var from = v;
    var to = end;
    var q: u8 = 0;
    if (isQuote(input[v]) and quoteEnd(input, v, end) == end - 1) {
        q = input[v];
        from += 1;
        to -= 1;
    }
    const body = input[from..to];
    if (body.len == 0) return null;

    if (!userpass) {
        // Text in '...' is the password itself, even when it starts with "$".
        if (q != '\'' and isVarRef(body)) return null;
        try out.appendSlice(gpa, input[start..from]);
        try out.appendSlice(gpa, mask);
        return to;
    }

    const colon = std.mem.indexOfScalar(u8, body, ':') orelse return null;
    const user = body[0..colon];
    const pass = body[colon + 1 ..];
    // The user part can be a key itself: "curl -u sk_live_...:"
    const clean_user = try redact(gpa, user);
    defer gpa.free(clean_user);
    const hide_pass = pass.len > 0 and !(q != '\'' and isVarRef(std.mem.trim(u8, pass, "\"")));
    if (!hide_pass and std.mem.eql(u8, clean_user, user)) return null;
    try out.appendSlice(gpa, input[start..from]);
    try out.appendSlice(gpa, clean_user);
    try out.append(gpa, ':');
    try out.appendSlice(gpa, if (hide_pass) mask else pass);
    return to;
}

/// input[start..w] is a secret name, so hide the value after it.
/// Returns where to continue, or null when there's no value.
fn redactAfterName(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    input: []const u8,
    start: usize,
    w: usize,
    name: Name,
) Allocator.Error!?usize {
    const word = input[start..w];
    var j = w;
    // A closing quote right after the name: "password": "x". Also as \"password\".
    var json_key = false;
    if (j < input.len and isQuote(input[j])) {
        json_key = true;
        j += 1;
    } else if (j + 1 < input.len and input[j] == '\\' and isQuote(input[j + 1])) {
        json_key = true;
        j += 2;
    }
    const gap_start = j;
    while (j < input.len and isSpace(input[j])) j += 1;
    if (j >= input.len) return null;
    const space_before = j > gap_start;
    const is_flag = word[0] == '-';

    const Sep = enum { equals, colon, space };
    var sep: Sep = undefined;
    // PHP, Ruby and Perl write settings with "=>". Only text in quotes counts there.
    var arrow = false;
    const rest = input[j..];
    if (rest[0] == '>' and !json_key and !space_before and start > 0 and input[start - 1] == '<') {
        // XML: <password>hunter2</password>
        const from = j + 1;
        const to = std.mem.indexOfAnyPos(u8, input, from, "<\n") orelse input.len;
        const value = std.mem.trim(u8, input[from..to], " \t\r");
        if (value.len == 0 or isVarRef(value)) return null;
        try out.appendSlice(gpa, input[start..from]);
        try out.appendSlice(gpa, mask);
        return to;
    } else if (std.mem.startsWith(u8, rest, "=>")) {
        arrow = true;
        sep = .equals;
        j += 2;
    } else if (std.mem.startsWith(u8, rest, "==") or std.mem.startsWith(u8, rest, "::")) {
        // "==" is code, "::" is a namespace.
        return null;
    } else if (std.mem.startsWith(u8, rest, "||=")) {
        sep = .equals;
        j += 3;
    } else if (std.mem.startsWith(u8, rest, "?=") or std.mem.startsWith(u8, rest, "+=") or std.mem.startsWith(u8, rest, ":=")) {
        sep = .equals;
        j += 2;
    } else if (rest[0] == '=' or rest[0] == ':') {
        sep = if (rest[0] == '=') .equals else .colon;
        j += 1;
    } else if (space_before and !json_key) {
        // In "tool fix-token-refresh origin/main" the name is just a word.
        if (!name.last) return null;
        // netrc: "login bob password hunter2"
        const netrc = std.ascii.eqlIgnoreCase(word, "password") and lineHas(input, start, "login ");
        if (!is_flag and !name.multi and !netrc) return null;
        sep = .space;
    } else {
        return null;
    }
    const sep_end = j;
    while (j < input.len and isSpace(input[j])) j += 1;
    if (j >= input.len or input[j] == '\n' or input[j] == '\r') return null;
    const spaced = space_before or j > sep_end;
    const limit = lineEnd(input, j);
    const outer = openQuote(input, j);

    // A value in \"...\": JSON inside a shell string.
    if (j + 1 < input.len and input[j] == '\\' and isQuote(input[j + 1])) {
        const q = input[j + 1];
        var close = j + 2;
        while (close + 1 < limit and !(input[close] == '\\' and input[close + 1] == q)) close += 1;
        if (close + 1 >= limit) close = limit;
        if (close == j + 2) return null;
        try out.appendSlice(gpa, input[start .. j + 2]);
        try out.appendSlice(gpa, mask);
        return close;
    }

    if (name.kind == .line and sep != .space) {
        if (isQuote(input[j])) {
            // "Authorization": "Bearer abc"
            const close = quoteEnd(input, j, limit) orelse limit;
            try out.appendSlice(gpa, input[start .. j + 1]);
            try out.appendSlice(gpa, mask);
            return close;
        }
        var end = j;
        while (end < limit) : (end += 1) {
            const c = input[end];
            if (c == '\r') break;
            if (if (outer != 0) c == outer else isQuote(c)) break;
        }
        try out.appendSlice(gpa, input[start..j]);
        try out.appendSlice(gpa, mask);
        return end;
    }

    if (isQuote(input[j])) {
        const q = input[j];
        // A quoted value can have more lines. If it never closes, stop at the end of its line.
        const close = quoteEnd(input, j, input.len) orelse {
            try out.appendSlice(gpa, input[start .. j + 1]);
            try out.appendSlice(gpa, mask);
            return limit;
        };
        const value = input[j + 1 .. close];
        if (value.len == 0) return null;
        // The word can have more parts: 'ab'\''cd', "ab"'cd'. JSON doesn't have that.
        var end = close + 1;
        if (!json_key and end < input.len and (isQuote(input[end]) or input[end] == '\\' or std.ascii.isAlphanumeric(input[end]))) {
            end = secretEnd(input, end, outer, "");
        }
        if (end > close + 1) {
            try out.appendSlice(gpa, input[start..j]);
            try out.appendSlice(gpa, mask);
            return end;
        }
        // The shell expands "$NAME" in double quotes: PASSWORD="$DB_PASS".
        // In '...', in JSON and in a config line the text is the secret itself.
        const braces = value.len > 1 and (value[1] == '{' or value[1] == '(');
        const shell = !json_key and sep != .colon and !spaced;
        if (q == '"' and isVarRef(value) and !json_key and (shell or braces or sep == .space)) {
            try out.appendSlice(gpa, input[start..close]);
            return close;
        }
        try out.appendSlice(gpa, input[start .. j + 1]);
        try out.appendSlice(gpa, mask);
        return close;
    }
    if (arrow) return null;

    // In a URL the next "&" ends the value: "?token=abc&page=2".
    const in_query = start > 0 and (input[start - 1] == '?' or input[start - 1] == '&');
    const end = secretEnd(input, j, outer, if (in_query) "&#" else "");
    const value = input[j..end];
    if (value.len == 0) return null;
    switch (value[0]) {
        // "--with-token < file": no value here.
        ';', '&', '|', '<', '>', ')' => return null,
        else => {},
    }
    // After a colon only "${NAME}" is a reference. YAML doesn't expand "$name".
    if (isVarRef(value) and !(sep == .colon and value[1] != '{' and value[1] != '(')) return null;
    // The next flag isn't a value.
    if (sep == .space and value[0] == '-') return null;
    var lower_buf: [16]u8 = undefined;
    const bare = std.mem.trimEnd(u8, value, ",");
    if (bare.len <= lower_buf.len and inList(&plain_values, std.ascii.lowerString(&lower_buf, bare))) return null;
    // Skip code and lists: getToken(), os.environ[...], "tokens: [".
    // "NAME=value" without spaces and flag values are always text.
    if (sep == .colon or (sep == .equals and spaced)) {
        if (value[0] == '[' or value[0] == '{' or value[0] == '(') return null;
        if (looksLikeCode(input, j, end)) return null;
    }
    switch (sep) {
        .colon => {
            // Skip normal text like "Unexpected token: punc (})". A real value ends the line, or the
            // quotes around it: -H "X-Token: abc". Normal text never has a name with more parts.
            const whole = lastOnLine(input, end) or (outer != 0 and end < input.len and input[end] == outer);
            if (!whole and !(name.multi and name.last)) return null;
        },
        // "token = await getToken();" is code. "password = hunter2" is a config line.
        .equals => if (space_before and !lastOnLine(input, end)) return null,
        // "api_key is missing" is prose. A pasted key is long.
        .space => if (!is_flag and !std.ascii.eqlIgnoreCase(word, "password") and value.len < 8) return null,
    }
    try out.appendSlice(gpa, input[start..j]);
    try out.appendSlice(gpa, mask);
    return end;
}

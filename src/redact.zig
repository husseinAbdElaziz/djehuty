//! Hide secrets before text leaves this machine.
//! It is used for every request to a cloud provider, and to decide what history may keep.
//!
//! Two goals pull against each other:
//!   1. never let a real secret through,
//!   2. do not wreck normal code and error messages.
//! When they clash, goal 1 wins.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const mask = "[REDACTED]";

const Prefix = struct { text: []const u8, min_len: usize };

/// Well known token shapes. `min_len` is the whole token length.
/// A match also needs a digit, so words like "sk-toggle-button-group" stay.
const prefixes = [_]Prefix{
    .{ .text = "sk-ant-", .min_len = 20 },
    .{ .text = "sk-proj-", .min_len = 20 },
    .{ .text = "sk-", .min_len = 20 },
    .{ .text = "sk_live_", .min_len = 16 },
    .{ .text = "sk_test_", .min_len = 16 },
    .{ .text = "rk_live_", .min_len = 16 },
    .{ .text = "rk_test_", .min_len = 16 },
    .{ .text = "pk_live_", .min_len = 16 },
    .{ .text = "ghp_", .min_len = 20 },
    .{ .text = "gho_", .min_len = 20 },
    .{ .text = "ghu_", .min_len = 20 },
    .{ .text = "ghs_", .min_len = 20 },
    .{ .text = "ghr_", .min_len = 20 },
    .{ .text = "github_pat_", .min_len = 20 },
    .{ .text = "glpat-", .min_len = 16 },
    .{ .text = "glrt-", .min_len = 16 },
    .{ .text = "gldt-", .min_len = 16 },
    .{ .text = "xoxb-", .min_len = 16 },
    .{ .text = "xoxp-", .min_len = 16 },
    .{ .text = "xoxa-", .min_len = 16 },
    .{ .text = "xoxs-", .min_len = 16 },
    .{ .text = "xoxe-", .min_len = 16 },
    .{ .text = "xapp-", .min_len = 16 },
    .{ .text = "AKIA", .min_len = 20 },
    .{ .text = "ASIA", .min_len = 20 },
    .{ .text = "AIza", .min_len = 30 },
    .{ .text = "hf_", .min_len = 20 },
    .{ .text = "npm_", .min_len = 20 },
    .{ .text = "pypi-", .min_len = 20 },
    .{ .text = "dop_v1_", .min_len = 20 },
    .{ .text = "SG.", .min_len = 20 },
};

/// The last part of a name says if it holds a secret: DB_PASSWORD, client-secret, auth.token
const secret_words = [_][]const u8{
    "password", "passwd",     "passphrase",  "secret",        "token",
    "apikey",   "credential", "credentials", "authorization", "cookie",
};

/// "<this>_key" is not a secret.
const plain_keys = [_][]const u8{
    "primary",   "foreign", "public", "sort", "partition", "cache",     "map",
    "dict",      "object",  "row",    "hash", "range",     "index",     "unique",
    "composite", "group",   "order",  "join", "lookup",    "translate",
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

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

const NameKind = enum {
    /// Not a secret name.
    none,
    /// The next value is the secret.
    value,
    /// Everything up to the end of the line is the secret (HTTP headers).
    line,
};

const Name = struct {
    kind: NameKind = .none,
    /// More than one part, like aws_secret_access_key. Such a name is never normal prose.
    multi: bool = false,
};

/// Decide from the name alone. `word` may start with dashes (a flag).
fn classifyName(word: []const u8) Name {
    var buf: [80]u8 = undefined;
    const trimmed = std.mem.trimStart(u8, word, "-");
    if (trimmed.len == 0 or trimmed.len > buf.len) return .{};

    // camelCase: accessToken, clientSecret, apiKey
    for ([_][]const u8{ "Token", "Secret", "Password", "Passwd", "Passphrase", "ApiKey", "SecretKey", "PrivateKey", "AccessKey" }) |suffix| {
        if (trimmed.len > suffix.len and std.mem.endsWith(u8, trimmed, suffix) and
            std.ascii.isLower(trimmed[trimmed.len - suffix.len - 1]))
            return .{ .kind = .value, .multi = true };
    }
    if (std.mem.eql(u8, trimmed, "apiKey")) return .{ .kind = .value, .multi = true };

    const lower = std.ascii.lowerString(&buf, trimmed);
    var last: []const u8 = "";
    var before: []const u8 = "";
    var count: usize = 0;
    var parts = std.mem.tokenizeAny(u8, lower, "_-");
    while (parts.next()) |part| {
        before = last;
        last = part;
        count += 1;
    }
    if (count == 0) return .{};
    const multi = count >= 2;

    if (std.mem.eql(u8, last, "authorization") or std.mem.eql(u8, last, "cookie")) return .{ .kind = .line, .multi = multi };
    if (inList(&secret_words, last)) return .{ .kind = .value, .multi = multi };
    if (multi) {
        if (std.mem.eql(u8, last, "pwd") or std.mem.eql(u8, last, "auth")) return .{ .kind = .value, .multi = true };
        if (std.mem.eql(u8, last, "key") and !inList(&plain_keys, before)) return .{ .kind = .value, .multi = true };
    }
    return .{};
}

fn tokenEnd(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and isTokenChar(s[i])) i += 1;
    return i;
}

fn hasDigit(s: []const u8) bool {
    for (s) |c| {
        if (std.ascii.isDigit(c)) return true;
    }
    return false;
}

/// End of a value without quotes. A comma does not end it: "PASSWORD=abc,def" is one value.
fn valueEnd(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            ' ', '\t', '\n', '\r', '"', '\'', '`', ';', '&', '|', '<', '>' => break,
            else => {},
        }
    }
    return i;
}

fn lineStart(s: []const u8, pos: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, s[0..pos], '\n')) |nl| nl + 1 else 0;
}

fn lineEnd(s: []const u8, start: usize) usize {
    return std.mem.indexOfScalarPos(u8, s, start, '\n') orelse s.len;
}

fn lineHas(s: []const u8, pos: usize, needle: []const u8) bool {
    return std.mem.indexOf(u8, s[lineStart(s, pos)..lineEnd(s, pos)], needle) != null;
}

/// Is only punctuation left on this line after `pos`?
fn lastOnLine(s: []const u8, pos: usize) bool {
    const rest = std.mem.trim(u8, s[pos..lineEnd(s, pos)], " \t\r,;\"')}]");
    return rest.len == 0;
}

/// "$NAME", "${NAME}" and "$(command)" point to a secret. They are not the secret.
fn isVarRef(v: []const u8) bool {
    if (v.len < 2 or v[0] != '$') return false;
    if (v[1] == '(') return true;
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

/// Closing quote for a value that opens at `open`. A backslash hides the next byte in "...".
fn closingQuote(s: []const u8, open: usize) usize {
    const q = s[open];
    var i = open + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and q == '"') {
            i += 1;
        } else if (s[i] == q) {
            return i;
        }
    }
    return s.len;
}

/// Return a copy of `input` with secrets replaced. Caller frees.
pub fn redact(gpa: Allocator, input: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, input.len + 16);

    var i: usize = 0;
    while (i < input.len) {
        // Private key blocks: hide everything up to the END line.
        if (std.mem.startsWith(u8, input[i..], "-----BEGIN ")) {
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

        if (std.mem.startsWith(u8, input[i..], "://")) {
            if (try redactUrl(gpa, &out, input, i)) |next| {
                i = next;
                continue;
            }
        }

        const word_start = isWordChar(input[i]) and (i == 0 or !isWordChar(input[i - 1]));
        if (!word_start) {
            try out.append(gpa, input[i]);
            i += 1;
            continue;
        }

        // Known token shapes. Not in the middle of a dotted name.
        if (i == 0 or input[i - 1] != '.') {
            var hit = false;
            for (prefixes) |p| {
                if (std.mem.startsWith(u8, input[i..], p.text)) {
                    const end = tokenEnd(input, i);
                    if (end - i >= p.min_len and hasDigit(input[i..end])) {
                        try out.appendSlice(gpa, mask);
                        i = end;
                        hit = true;
                    }
                    break;
                }
            }
            if (hit) continue;

            if (jwtEnd(input, i)) |end| {
                try out.appendSlice(gpa, mask);
                i = end;
                continue;
            }
        }

        var w = i;
        while (w < input.len and isWordChar(input[w])) w += 1;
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

/// "://user:password@host" and "://longtoken@host". `i` is at "://".
fn redactUrl(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8, i: usize) Allocator.Error!?usize {
    const start = i + 3;
    // The whole URL, up to a space or quote.
    var end = start;
    while (end < input.len) : (end += 1) {
        switch (input[end]) {
            ' ', '\t', '\n', '\r', '"', '\'', '`', '<', '>' => break,
            else => {},
        }
    }
    const url = input[start..end];
    const first_slash = std.mem.indexOfScalar(u8, url, '/') orelse url.len;
    const first_at = std.mem.indexOfScalar(u8, url, '@') orelse return null;

    const colon = std.mem.indexOfScalar(u8, url[0..@min(first_slash, first_at)], ':');
    if (colon) |c| {
        // "host:8080/path?mail=a@b" is a port, not a password.
        const after = url[c + 1 .. @min(first_slash, first_at)];
        var all_digits = after.len > 0;
        for (after) |ch| {
            if (!std.ascii.isDigit(ch)) all_digits = false;
        }
        if (all_digits and first_at > first_slash) return null;
        // A password may hold "@" and "/". Hide up to the last "@".
        const last_at = std.mem.lastIndexOfScalar(u8, url, '@').?;
        if (last_at <= c + 1) return null;
        try out.appendSlice(gpa, input[i .. start + c + 1]);
        try out.appendSlice(gpa, mask);
        return start + last_at;
    }
    // No colon: "https://ghp_xxx@github.com". Short names like "git@" stay.
    if (first_at < first_slash and first_at >= 20) {
        try out.appendSlice(gpa, "://");
        try out.appendSlice(gpa, mask);
        return start + first_at;
    }
    return null;
}

/// One-letter flags that carry a password in well known tools.
/// The word input[start..w] is the flag.
fn redactShortFlag(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8, start: usize, w: usize) Allocator.Error!?usize {
    const word = input[start..w];
    if (word.len < 2 or word[0] != '-') return null;
    // A flag starts after a space.
    if (start > 0 and !isSpace(input[start - 1])) return null;

    // curl -u user:password
    if ((std.mem.eql(u8, word, "-u") or std.mem.eql(u8, word, "--user")) and lineHas(input, start, "curl")) {
        var j = w;
        while (j < input.len and isSpace(input[j])) j += 1;
        if (j == w or j >= input.len) return null;
        const quoted = input[j] == '"' or input[j] == '\'';
        const v_start = if (quoted) j + 1 else j;
        const v_end = if (quoted) closingQuote(input, j) else valueEnd(input, j);
        const colon = std.mem.indexOfScalarPos(u8, input[0..v_end], v_start, ':') orelse return null;
        if (isVarRef(input[colon + 1 .. v_end])) return null;
        try out.appendSlice(gpa, input[start .. colon + 1]);
        try out.appendSlice(gpa, mask);
        return v_end;
    }

    const takes_next = std.mem.eql(u8, word, "-p") and
        (lineHas(input, start, "docker login") or lineHas(input, start, "sshpass") or lineHas(input, start, "podman login"));
    if (takes_next) {
        var j = w;
        while (j < input.len and isSpace(input[j])) j += 1;
        if (j == w or j >= input.len or input[j] == '-') return null;
        const quoted = input[j] == '"' or input[j] == '\'';
        const v_start = if (quoted) j + 1 else j;
        const v_end = if (quoted) closingQuote(input, j) else valueEnd(input, j);
        if (v_end == v_start or isVarRef(input[v_start..v_end])) return null;
        try out.appendSlice(gpa, input[start..v_start]);
        try out.appendSlice(gpa, mask);
        return v_end;
    }

    // mysql -pPASSWORD (no space)
    if (word.len > 2 and word[1] == 'p' and
        (lineHas(input, start, "mysql") or lineHas(input, start, "mariadb") or lineHas(input, start, "sshpass")))
    {
        const v_end = valueEnd(input, start + 2);
        if (isVarRef(input[start + 2 .. v_end])) return null;
        try out.appendSlice(gpa, "-p");
        try out.appendSlice(gpa, mask);
        return v_end;
    }
    return null;
}

/// The word input[start..w] is a secret name. Hide the value after it.
/// Returns where to continue, or null when no value follows.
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
    // A closing quote right after the name: "password": "x"
    var json_key = false;
    if (j < input.len and (input[j] == '"' or input[j] == '\'')) {
        json_key = true;
        j += 1;
    }
    const gap_start = j;
    while (j < input.len and isSpace(input[j])) j += 1;
    if (j >= input.len) return null;
    const space_before = j > gap_start;

    const Sep = enum { equals, colon, space };
    var sep: Sep = undefined;
    if (input[j] == '=' or input[j] == ':') {
        // "==" and "=>" are code, "::" is a namespace.
        if (j + 1 < input.len and (input[j + 1] == '=' or input[j + 1] == '>' or (input[j] == ':' and input[j + 1] == ':'))) return null;
        sep = if (input[j] == '=') .equals else .colon;
        j += 1;
        while (j < input.len and isSpace(input[j])) j += 1;
    } else if (space_before and !json_key) {
        const is_flag = std.mem.startsWith(u8, word, "--");
        // netrc: "login bob password hunter2"
        const netrc = std.ascii.eqlIgnoreCase(word, "password") and lineHas(input, start, "login ");
        if (!is_flag and !name.multi and !netrc) return null;
        sep = .space;
    } else {
        return null;
    }
    if (j >= input.len or input[j] == '\n' or input[j] == '\r') return null;

    if (name.kind == .line and sep != .space) {
        var end = j;
        while (end < input.len) : (end += 1) {
            switch (input[end]) {
                '\n', '\r', '"', '\'' => break,
                else => {},
            }
        }
        try out.appendSlice(gpa, input[start..j]);
        try out.appendSlice(gpa, mask);
        return end;
    }

    if (input[j] == '"' or input[j] == '\'') {
        const close = closingQuote(input, j);
        const value = input[j + 1 .. close];
        try out.appendSlice(gpa, input[start .. j + 1]);
        if (value.len == 0 or isVarRef(value)) {
            try out.appendSlice(gpa, value);
        } else {
            try out.appendSlice(gpa, mask);
        }
        return close;
    }

    const end = valueEnd(input, j);
    const value = input[j..end];
    if (value.len == 0) return null;
    if (isVarRef(value)) return null;
    // The next flag is not a value.
    if (sep == .space and value[0] == '-') return null;
    // Code, not a stored secret: getToken(), os.environ[...]
    if (std.mem.indexOfAny(u8, value, "([{") != null) return null;
    var lower_buf: [16]u8 = undefined;
    const bare = std.mem.trimEnd(u8, value, ",");
    if (bare.len <= lower_buf.len and inList(&plain_values, std.ascii.lowerString(&lower_buf, bare))) return null;
    switch (sep) {
        // Prose and error messages: "Unexpected token: punc (})". A real value ends the line.
        .colon => if (!lastOnLine(input, end)) return null,
        // "token = await getToken();" is code. "password = hunter2" is a config line.
        .equals => if (space_before and !lastOnLine(input, end)) return null,
        // "api_key is missing" is prose. A pasted key is long.
        .space => if (!std.mem.startsWith(u8, word, "--") and !std.ascii.eqlIgnoreCase(word, "password") and value.len < 8) return null,
    }
    try out.appendSlice(gpa, input[start..j]);
    try out.appendSlice(gpa, mask);
    return end;
}

fn expectRedacted(input: []const u8, want: []const u8) !void {
    const gpa = std.testing.allocator;
    const got = try redact(gpa, input);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "known token prefixes" {
    try expectRedacted(
        "curl -H x-api-key:sk-ant-api03-abcdefghijklmnopqrstuvwxyz https://x",
        "curl -H x-api-key:[REDACTED] https://x",
    );
    try expectRedacted("export GH=ghp_0123456789abcdefghijklmnopqrstuvwxyz", "export GH=[REDACTED]");
    try expectRedacted("AKIAIOSFODNN7EXAMPLE is my key", "[REDACTED] is my key");
}

test "short look-alikes are kept" {
    try expectRedacted("sk-learn is a library", "sk-learn is a library");
    try expectRedacted("ls ghp_", "ls ghp_");
}

test "name=value pairs" {
    try expectRedacted("DB_PASSWORD=hunter2 ./run.sh", "DB_PASSWORD=[REDACTED] ./run.sh");
    try expectRedacted("export API_KEY=\"abc def\"", "export API_KEY=\"[REDACTED]\"");
    try expectRedacted("password: s3cret\nuser: bob", "password: [REDACTED]\nuser: bob");
    try expectRedacted("{\"client_secret\": \"xyz\"}", "{\"client_secret\": \"[REDACTED]\"}");
}

test "variable references are kept" {
    try expectRedacted("TOKEN=$GITHUB_TOKEN gh api", "TOKEN=$GITHUB_TOKEN gh api");
}

test "flags" {
    try expectRedacted("mysql --password hunter2 -u bob", "mysql --password [REDACTED] -u bob");
    try expectRedacted("tool --token=abc123 run", "tool --token=[REDACTED] run");
    try expectRedacted("tool --token --verbose", "tool --token --verbose");
}

test "authorization header" {
    try expectRedacted(
        "curl -H \"Authorization: Bearer abc.def\" https://x",
        "curl -H \"Authorization: [REDACTED]\" https://x",
    );
}

test "url credentials" {
    try expectRedacted(
        "git clone https://bob:hunter2@github.com/a/b.git",
        "git clone https://bob:[REDACTED]@github.com/a/b.git",
    );
    try expectRedacted("curl http://localhost:8080/x", "curl http://localhost:8080/x");
}

test "jwt" {
    try expectRedacted(
        "t eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcDEF123_-x end",
        "t [REDACTED] end",
    );
}

test "private key block" {
    try expectRedacted(
        "before\n-----BEGIN RSA PRIVATE KEY-----\nMIIabc\n-----END RSA PRIVATE KEY-----\nafter",
        "before\n[REDACTED]\nafter",
    );
}

test "plain text is unchanged" {
    const text = "how do I get a token for github? list files by size; author=me";
    try expectRedacted(text, text);
}

test "review: secrets that used to get through" {
    try expectRedacted("curl -u admin:hunter2 https://api.example.com/v1/users", "curl -u admin:[REDACTED] https://api.example.com/v1/users");
    try expectRedacted("docker login -u bob -p hunter2 registry.example.com", "docker login -u bob -p [REDACTED] registry.example.com");
    try expectRedacted("sshpass -p hunter2 ssh bob@host", "sshpass -p [REDACTED] ssh bob@host");
    try expectRedacted("mysql -uroot -phunter2 mydb", "mysql -uroot -p[REDACTED] mydb");
    try expectRedacted("export STRIPE_KEY=sk_live_51H8xQ2eZvKYlo2C0aBcDeFgHiJkLmNoP", "export STRIPE_KEY=[REDACTED]");
    try expectRedacted("pay sk_live_51H8xQ2eZvKYlo2C0aBcDeFgHiJkLmNoP now", "pay [REDACTED] now");
    try expectRedacted(
        "tool configure set aws_secret_access_key wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
        "tool configure set aws_secret_access_key [REDACTED]",
    );
    try expectRedacted("spring.datasource.password=hunter2", "spring.datasource.password=[REDACTED]");
    try expectRedacted("db.password: hunter2", "db.password: [REDACTED]");
    try expectRedacted("mvn deploy -Dgpg.passphrase=hunter2", "mvn deploy -Dgpg.passphrase=[REDACTED]");
    try expectRedacted("DB_PASSWORD='$up3rS3cret!'", "DB_PASSWORD='[REDACTED]'");
    try expectRedacted("MYSQL_PWD=hunter2 mysqldump db", "MYSQL_PWD=[REDACTED] mysqldump db");
    try expectRedacted("machine api.github.com login bob password hunter2", "machine api.github.com login bob password [REDACTED]");
    try expectRedacted("Cookie: sessionid=abc123; csrftoken=xyz", "Cookie: [REDACTED]");
    try expectRedacted("curl 'https://x.io/v1?key=abcd1234&page=2'", "curl 'https://x.io/v1?key=[REDACTED]&page=2'");
    try expectRedacted("xapp-1-A0123456789-abcdef", "[REDACTED]");
    try expectRedacted(
        "git clone https://0123456789abcdef0123456789abcdef01234567@github.com/a/b.git",
        "git clone https://[REDACTED]@github.com/a/b.git",
    );
    try expectRedacted("{\"password\": \"ab\\\"cdSECRETTAIL\"}", "{\"password\": \"[REDACTED]\"}");
    try expectRedacted("PASSWORD=abc,defSECRETTAIL next", "PASSWORD=[REDACTED] next");
    try expectRedacted("psql https://bob:p@ss/w0rd@host/db", "psql https://bob:[REDACTED]@host/db");
    try expectRedacted("accessToken: abc123def", "accessToken: [REDACTED]");
    try expectRedacted("clientSecret=abc123", "clientSecret=[REDACTED]");
}

test "review: harmless text that used to be damaged" {
    const keep = [_][]const u8{
        "resp = client.create(max_tokens=800, model=m)",
        "llama-cli --max-tokens 100 -p hi",
        "\"Action\": \"secretsmanager:GetSecretValue\"",
        "tool lookup --secret-id prod/db",
        "gpg --passphrase-file x --decrypt y",
        "gh auth login --with-token < file",
        "SyntaxError: Unexpected token: punc (})",
        "error: password: field is required",
        "passwordless: true",
        "grant_type=x&token_type=bearer&expires_in=3600",
        "const token = await getToken();",
        "+    api_key = os.environ[\"OPENAI_API_KEY\"]",
        "echo $npm_config_user_agent",
        "hf_hub_download_with_progress(repo)",
        "<div class=\"sk-toggle-button-group\">",
        "primary_key=id sort_key=ts",
        "git@github.com:a/b.git",
        "ssh bob@host -p 2222",
        "curl http://host:8080/path?mail=a@b.com",
        "if (token == null) return;",
        "std::token::Kind",
        "the password is wrong and the api_key is missing",
        "export TOKEN=${GITHUB_TOKEN}",
        "export TOKEN=$(pass show gh)",
        "mysql -u root -p mydb",
    };
    for (keep) |text| try expectRedacted(text, text);
}

test "classifyName" {
    try std.testing.expectEqual(NameKind.value, classifyName("DB_PASSWORD").kind);
    try std.testing.expectEqual(NameKind.value, classifyName("--api-key").kind);
    try std.testing.expectEqual(NameKind.value, classifyName("aws_secret_access_key").kind);
    try std.testing.expectEqual(NameKind.line, classifyName("Authorization").kind);
    try std.testing.expectEqual(NameKind.line, classifyName("Set-Cookie").kind);
    try std.testing.expectEqual(NameKind.none, classifyName("max_tokens").kind);
    try std.testing.expectEqual(NameKind.none, classifyName("tokenizer").kind);
    try std.testing.expectEqual(NameKind.none, classifyName("secret-id").kind);
    try std.testing.expectEqual(NameKind.none, classifyName("PWD").kind);
    try std.testing.expectEqual(NameKind.none, classifyName("key").kind);
    try std.testing.expectEqual(NameKind.none, classifyName("public_key").kind);
    try std.testing.expectEqual(NameKind.none, classifyName("--").kind);
}

test "fuzz redact" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var buf: [512]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    const got = try redact(gpa, buf[0..n]);
    gpa.free(got);
}

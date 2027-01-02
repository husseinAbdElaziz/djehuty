//! Hides secrets before text leaves this machine.
//! Used for requests to a model, and to decide what the history can keep.
//!
//! It must not let a real secret through, and it shouldn't break normal code and
//! error messages. When it can't do both, it hides the text.
//! The rules are in src/redact/.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const flags = @import("redact/flags.zig");
const names = @import("redact/names.zig");
const Output = @import("redact/output.zig").Output;
const mask = @import("redact/output.zig").mask;
const powershell = @import("redact/powershell.zig");
const scan = @import("redact/scan.zig");
const isWordChar = scan.isWordChar;
const lineEnd = scan.lineEnd;
const tokenAt = @import("redact/tokens.zig").tokenAt;
const urls = @import("redact/urls.zig");
const values = @import("redact/values.zig");
const expectRedacted = @import("redact/test_helpers.zig").expectRedacted;

/// Returns a copy of `input` with the secrets replaced. Caller frees.
pub fn redact(gpa: Allocator, input: []const u8) Allocator.Error![]u8 {
    if (!platform.is_windows) return redactPlain(gpa, input);
    // PowerShell goes first, because it looks for words that the other filter would hide.
    const text = try powershell.redact(gpa, input);
    defer gpa.free(text);
    return redactPlain(gpa, text);
}

/// Without the PowerShell ways to write a secret.
pub fn redactPlain(gpa: Allocator, input: []const u8) Allocator.Error![]u8 {
    var out: Output = .{ .gpa = gpa, .input = input };
    errdefer out.text.deinit(gpa);
    try out.text.ensureTotalCapacity(gpa, input.len + 16);

    // A new word starts here, even if the byte before looks like a part of it.
    var fresh: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        const hidden = switch (input[i]) {
            '-' => try hideKeyBlock(&out, i),
            ':', '%' => try urls.hide(&out, i),
            else => null,
        };
        if (hidden) |next| {
            i = next;
            continue;
        }
        if (escapeEnd(input, i)) |end| {
            try out.keep(i, end);
            i = end;
            fresh = end;
            continue;
        }
        if (tokenAt(input, i, fresh)) |end| {
            try out.add(mask);
            i = end;
            // What's glued to the token can be a name: "<token>_password=x".
            fresh = end;
            continue;
        }

        const word_start = isWordChar(input[i]) and (i == 0 or i == fresh or !isWordChar(input[i - 1]));
        if (!word_start) {
            try out.text.append(gpa, input[i]);
            i += 1;
            continue;
        }
        const w = wordEnd(input, i, fresh);
        if (try hideAfterWord(&out, i, w)) |next| {
            i = next;
            continue;
        }
        try out.keep(i, w);
        i = w;
    }
    return out.text.toOwnedSlice(gpa);
}

/// Hides a private key, up to the end of its END line.
fn hideKeyBlock(out: *Output, i: usize) Allocator.Error!?usize {
    const input = out.input;
    if (!scan.isKeyStart(input, i)) return null;
    try out.add(mask);
    const last_line = std.mem.indexOfPos(u8, input, i + scan.key_start.len, "-----END ") orelse return input.len;
    return lineEnd(input, last_line);
}

/// The end of a color code like ESC[32m, or of a line break written as "\n".
/// The text after it is a new word. Null when there's none at `i`.
fn escapeEnd(input: []const u8, i: usize) ?usize {
    if (i + 1 >= input.len) return null;
    const next = input[i + 1];
    if (input[i] == '\\' and (next == 'n' or next == 't' or next == 'r')) return i + 2;
    if (input[i] != 0x1b or next != '[') return null;
    var end = i + 2;
    while (end < input.len and (std.ascii.isDigit(input[end]) or input[end] == ';' or input[end] == ':' or input[end] == '?')) end += 1;
    if (end < input.len and std.ascii.isAlphabetic(input[end])) end += 1;
    return end;
}

/// Stops where a token or a key block starts, like "-ghp_..." in a diff.
fn wordEnd(input: []const u8, start: usize, fresh: usize) usize {
    var w = start + 1;
    while (w < input.len and isWordChar(input[w])) : (w += 1) {
        if (tokenAt(input, w, fresh) != null) break;
        if (std.mem.startsWith(u8, input[w..], scan.key_start)) break;
    }
    return w;
}

/// Hides the value after input[start..w], when that's a flag or a name for a secret.
fn hideAfterWord(out: *Output, start: usize, w: usize) Allocator.Error!?usize {
    if (try flags.hide(out, start, w)) |next| return next;
    const input = out.input;
    const word = input[start..w];
    var name = names.classifyName(word);
    // "?key=..." in a URL.
    if (name.kind == .none and std.ascii.eqlIgnoreCase(word, "key") and start > 0 and
        (input[start - 1] == '?' or input[start - 1] == '&') and w < input.len and input[w] == '=')
    {
        name = .{ .kind = .value, .multi = true };
    }
    return if (name.kind == .none) null else values.hide(out, start, w, name);
}

/// True when `text` has a secret in it. The history never keeps such a command.
pub fn hasSecret(gpa: Allocator, text: []const u8) Allocator.Error!bool {
    const clean = try redact(gpa, text);
    defer gpa.free(clean);
    return !std.mem.eql(u8, clean, text);
}

test "private key block" {
    try expectRedacted(
        "before\n-----BEGIN RSA PRIVATE KEY-----\nMIIabc\n-----END RSA PRIVATE KEY-----\nafter",
        "before\n[REDACTED]\nafter",
    );
}

test "a private key after a name is hidden to its last line" {
    const key = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk\n-----END OPENSSH PRIVATE KEY-----";
    // What `printenv` prints.
    try expectRedacted("DEPLOY_KEY=" ++ key ++ "\nHOME=/home/bob", "DEPLOY_KEY=[REDACTED]\nHOME=/home/bob");
    try expectRedacted("private_key: " ++ key, "private_key: [REDACTED]");
    try expectRedacted("+DEPLOY_KEY=" ++ key, "+DEPLOY_KEY=[REDACTED]");
    // The quote doesn't close on its line. The last line of the key is hidden whole.
    try expectRedacted("SSH_KEY=\"" ++ key ++ "\"", "SSH_KEY=\"[REDACTED]");
    // A certificate is no secret, but after such a name we still hide its first word.
    try expectRedacted("TLS_KEY=-----BEGIN CERTIFICATE-----", "TLS_KEY=[REDACTED] CERTIFICATE-----");
}

test "a name that is glued to a token is still a name" {
    try expectRedacted("AKIAIOSFODNN7EXAMPLE_password=hunter2", "[REDACTED]_password=[REDACTED]");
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

test "scan: a private key that a diff removes" {
    try expectRedacted(
        "-before\n------BEGIN RSA PRIVATE KEY-----\n-MIIabc\n------END RSA PRIVATE KEY-----\n-after",
        "-before\n-[REDACTED]\n-after",
    );
}

test "scan: harmless text stays as it is" {
    const keep = [_][]const u8{
        "curl http://localhost:3000/users/bob@example.com",
        "curl https://api.example.com:8443/users/bob@example.com",
        "<a href=\"https://x.com/a\">mail a@b.com</a>",
        "git commit -m \"fix token: handle expiry\"",
        "git switch -c fix-token-refresh origin/main",
        "docker run -p 3306:3306 mysql:8",
        "sshpass -e ssh bob@host",
        "ls -a http",
        "tar -pcf archive.7z dir",
        "psql --no-password -h host mydb",
        "token := getToken()",
        "password: getPassword()",
        "PASSWORD=\"$DB_PASS\" ./run.sh",
        "password: \"${DB_PASSWORD}\"",
        "djehuty config set providers.x.api_key_env MY_API_KEY",
        "compass: north",
        "bypass=true",
        "echo \"password: field is required\"",
        "tokens: [a, b]",
        "vim src/token_store.zig",
        "kubectl get secret x -o jsonpath={.data.password}",
        "curl -u \"$USER:$PASS\" https://x",
        "pass show github",
        "cd ~/work && git pull",
    };
    for (keep) |text| try expectRedacted(text, text);
}

test "random text never breaks the filter" {
    const gpa = testing.allocator;
    // Characters the rules look for, so most random texts reach a rule.
    const alphabet = "ab-p_u:/@=\"'\\ $({[<>%.\n\x1b;&|,?token password curl mysql -----BEGIN ";
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var buf: [96]u8 = undefined;
    for (0..4000) |_| {
        const n = random.uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const got = try redact(gpa, buf[0..n]);
        gpa.free(got);
    }
}

test "fuzz redact" {
    try testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *testing.Smith) !void {
    const gpa = testing.allocator;
    var buf: [512]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    const got = try redact(gpa, buf[0..n]);
    gpa.free(got);
}

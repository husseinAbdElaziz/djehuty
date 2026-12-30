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

const key_start = "-----BEGIN ";

/// Hides a private key, up to the end of its END line.
fn hideKeyBlock(out: *Output, i: usize) Allocator.Error!?usize {
    const input = out.input;
    if (!std.mem.startsWith(u8, input[i..], key_start)) return null;
    if (std.mem.indexOf(u8, input[i..lineEnd(input, i)], "PRIVATE KEY") == null) return null;
    try out.add(mask);
    const last_line = std.mem.indexOfPos(u8, input, i + key_start.len, "-----END ") orelse return input.len;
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
        if (std.mem.startsWith(u8, input[w..], key_start)) break;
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

fn expectRedacted(input: []const u8, want: []const u8) !void {
    const gpa = testing.allocator;
    const got = try redact(gpa, input);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
    // Running it twice changes nothing.
    const again = try redact(gpa, got);
    defer gpa.free(again);
    try testing.expectEqualStrings(want, again);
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

const gh_token = "ghp_0123456789abcdefghijklmnopqrstuvwxyz";
const stripe_key = "sk_live_51H8xQ2eZvKYlo2C0aBcDeFgHiJkLmNoP";
const jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcDEF123_-x";

test "scan: a key as the user name" {
    try expectRedacted("curl https://api.stripe.com/v1/charges -u " ++ stripe_key ++ ":", "curl https://api.stripe.com/v1/charges -u [REDACTED]:");
    try expectRedacted("curl -u " ++ gh_token ++ ":x-oauth-basic https://x", "curl -u [REDACTED]:[REDACTED] https://x");
    try expectRedacted("git clone https://" ++ gh_token ++ ":x-oauth-basic@github.com/a/b.git", "git clone https://[REDACTED]:[REDACTED]@github.com/a/b.git");
    try expectRedacted(
        "git clone https://0123456789abcdef0123456789abcdef01234567:@github.com/a/b.git",
        "git clone https://[REDACTED]:@github.com/a/b.git",
    );
}

test "scan: password flags of well known tools" {
    try expectRedacted("curl https://api.example.com/v1 \\\n  -u admin:hunter2", "curl https://api.example.com/v1 \\\n  -u admin:[REDACTED]");
    try expectRedacted("mysql -uroot -p'hunter2' shop", "mysql -uroot -p'[REDACTED]' shop");
    try expectRedacted("sshpass -p\"hunter2\" ssh bob@host", "sshpass -p\"[REDACTED]\" ssh bob@host");
    try expectRedacted("curl -uadmin:hunter2 https://x", "curl -uadmin:[REDACTED] https://x");
    try expectRedacted("curl -u bob:'hunter2 x' https://x", "curl -u bob:[REDACTED] https://x");
    try expectRedacted("curl -u bob:\"hunter2\" https://x", "curl -u bob:[REDACTED] https://x");
    try expectRedacted("curl -u \"bob:hunter2\" https://x", "curl -u \"bob:[REDACTED]\" https://x");
    try expectRedacted(
        "test: [\"CMD\", \"mysqladmin\", \"ping\", \"-uroot\", \"-phunter2\"]",
        "test: [\"CMD\", \"mysqladmin\", \"ping\", \"-uroot\", \"-p[REDACTED]\"]",
    );
    try expectRedacted("mongosh -u admin -p hunter2", "mongosh -u admin -p [REDACTED]");
    try expectRedacted("redis-cli -h cache.prod -a hunter2 ping", "redis-cli -h cache.prod -a [REDACTED] ping");
    try expectRedacted("http -a bob:hunter2 https://x", "http -a bob:[REDACTED] https://x");
    try expectRedacted("oc login -u kubeadmin -p hunter2 https://api:6443", "oc login -u kubeadmin -p [REDACTED] https://api:6443");
    try expectRedacted("docker login -u bob -phunter2", "docker login -u bob -p[REDACTED]");
    try expectRedacted("docker --config ./ci login -u bob -p hunter2", "docker --config ./ci login -u bob -p [REDACTED]");
    try expectRedacted("sqlcmd -U sa -P hunter2", "sqlcmd -U sa -P [REDACTED]");
    try expectRedacted("ldapsearch -D cn=admin -w hunter2", "ldapsearch -D cn=admin -w [REDACTED]");
    try expectRedacted("curl -U bob:hunter2 https://x", "curl -U bob:[REDACTED] https://x");
    try expectRedacted("curl --proxy-user bob:hunter2 https://x", "curl --proxy-user bob:[REDACTED] https://x");
    try expectRedacted("tool -password hunter2 run", "tool -password [REDACTED] run");
    try expectRedacted("consul acl token list -token abc12345", "consul acl token list -token [REDACTED]");
}

test "scan: a secret with odd characters is hidden to its end" {
    try expectRedacted("DB_PASSWORD=ab&cd;efSECRETTAIL", "DB_PASSWORD=[REDACTED]");
    try expectRedacted("password: ab'cdSECRETTAIL", "password: [REDACTED]");
    try expectRedacted("export PASSWORD=ab\\ cdSECRETTAIL", "export PASSWORD=[REDACTED]");
    try expectRedacted("password=$'ab\\'cdSECRETTAIL'", "password=[REDACTED]");
    try expectRedacted("DB_PASSWORD=ab(cd ./deploy.sh", "DB_PASSWORD=[REDACTED] ./deploy.sh");
    try expectRedacted("tool --password=ab[cd{ef run", "tool --password=[REDACTED] run");
    try expectRedacted("export DB_PASSWORD='ab'\\''cdSECRETTAIL'", "export DB_PASSWORD=[REDACTED]");
    try expectRedacted("password = 'ab\\'cdSECRETTAIL'", "password = '[REDACTED]'");
    try expectRedacted("password: 'ab''cdSECRETTAIL'", "password: [REDACTED]");
}

test "scan: a text in quotes that starts with $ is the secret itself" {
    try expectRedacted("PASSWORD='$ecret123'", "PASSWORD='[REDACTED]'");
    try expectRedacted("sshpass -p '$ecret123' ssh bob@host", "sshpass -p '[REDACTED]' ssh bob@host");
    try expectRedacted("{\"password\": \"$ecret123\"}", "{\"password\": \"[REDACTED]\"}");
    try expectRedacted("curl -u 'bob:$ecret123' https://x", "curl -u 'bob:[REDACTED]' https://x");
    try expectRedacted("password: $ecret123", "password: [REDACTED]");
}

test "scan: more names that hold a secret" {
    try expectRedacted("PGPASSWORD=hunter2 psql -h db -U admin", "PGPASSWORD=[REDACTED] psql -h db -U admin");
    try expectRedacted("SSHPASS=hunter2 sshpass -e ssh bob@host", "SSHPASS=[REDACTED] sshpass -e ssh bob@host");
    try expectRedacted("DB_PASS=hunter2 ./run.sh", "DB_PASS=[REDACTED] ./run.sh");
    try expectRedacted("tool --pass hunter2", "tool --pass [REDACTED]");
    try expectRedacted("ngrok config add-authtoken 2abcDEF3ghiJKL4", "ngrok config add-authtoken [REDACTED]");
    try expectRedacted("secretKey: abc123", "secretKey: [REDACTED]");
    try expectRedacted("export SECRET_KEY_BASE=abc123def", "export SECRET_KEY_BASE=[REDACTED]");
    try expectRedacted("DB_PASSWORD_PROD=hunter2 ./deploy.sh", "DB_PASSWORD_PROD=[REDACTED] ./deploy.sh");
    try expectRedacted("client-key-data: LS0tLS1CRUdJTg==", "client-key-data: [REDACTED]");
    try expectRedacted("API_TOKEN_2=abc123", "API_TOKEN_2=[REDACTED]");
}

test "scan: more ways to write name and value" {
    try expectRedacted(
        "curl -H \"X-API-Key: 0123abcd4567\" https://api.example.com/v1/users",
        "curl -H \"X-API-Key: [REDACTED]\" https://api.example.com/v1/users",
    );
    try expectRedacted("{\"Authorization\": \"Bearer abc.def\"}", "{\"Authorization\": \"[REDACTED]\"}");
    try expectRedacted("Cookie: 'sid=abc123'", "Cookie: '[REDACTED]'");
    try expectRedacted(
        "curl -d \"{\\\"user\\\":\\\"bob\\\",\\\"password\\\":\\\"hunter2\\\"}\" https://x/login",
        "curl -d \"{\\\"user\\\":\\\"bob\\\",\\\"password\\\":\\\"[REDACTED]\\\"}\" https://x/login",
    );
    try expectRedacted("'password' => 'hunter2',", "'password' => '[REDACTED]',");
    try expectRedacted(":password => \"hunter2\"", ":password => \"[REDACTED]\"");
    try expectRedacted("<password>hunter2</password>", "<password>[REDACTED]</password>");
    try expectRedacted("PASSWORD ?= hunter2", "PASSWORD ?= [REDACTED]");
    try expectRedacted("password ||= \"hunter2\"", "password ||= \"[REDACTED]\"");
}

test "scan: known tokens in odd places" {
    try expectRedacted("login('hf_AbCdEfGhIjKlMnOpQrStUvWxYzAbCdEfGh')", "login('[REDACTED]')");
    try expectRedacted("-" ++ gh_token, "-[REDACTED]");
    try expectRedacted("\x1b[32m" ++ gh_token ++ "\x1b[0m", "\x1b[32m[REDACTED]\x1b[0m");
    try expectRedacted("\x1b[31mpassword=hunter2", "\x1b[31mpassword=[REDACTED]");
    try expectRedacted("a\\nsk-ant-api03-abcdefghijklmnopqrstuvwxyz", "a\\n[REDACTED]");
    try expectRedacted("x%20" ++ jwt, "x%20[REDACTED]");
    try expectRedacted("xoxe.xoxp-1-abcdef0123456789", "xoxe.[REDACTED]");
    try expectRedacted("vault login hvs.CAESIabcdefghij0123456789", "vault login [REDACTED]");
    try expectRedacted("echo dckr_pat_abcDEF0123456789xyz | docker login -u bob --password-stdin", "echo [REDACTED] | docker login -u bob --password-stdin");
    try expectRedacted("Bearer ya29.a0AbCdEf0123456789-xyz", "Bearer [REDACTED]");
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

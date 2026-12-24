const std = @import("std");
const testing = std.testing;
const redact = @import("redact.zig");
const classifyName = redact.classifyName;
const NameKind = redact.NameKind;

fn expectRedacted(input: []const u8, want: []const u8) !void {
    const gpa = std.testing.allocator;
    const got = try redact.redact(gpa, input);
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
    const got = try redact.redact(gpa, buf[0..n]);
    gpa.free(got);
}

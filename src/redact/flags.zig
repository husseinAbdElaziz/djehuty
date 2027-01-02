//! Flags that hold a password in well known tools: "mysql -pX", "curl -u user:X".

const std = @import("std");
const helpers = @import("test_helpers.zig");
const expectRedacted = helpers.expectRedacted;
const gh_token = helpers.gh_token;
const stripe_key = helpers.stripe_key;
const Allocator = std.mem.Allocator;
const redact = @import("../redact.zig").redact;
const Output = @import("output.zig").Output;
const mask = @import("output.zig").mask;
const scan = @import("scan.zig");
const platform = @import("../platform.zig");
const isQuote = scan.isQuote;
const isSpace = scan.isSpace;
const isVarRef = scan.isVarRef;
const lineStart = scan.lineStart;
const openQuote = scan.openQuote;
const quoteEnd = scan.quoteEnd;
const secretEnd = scan.secretEnd;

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
        const ok_start = at == 0 or !isNameChar(region[at - 1]) or
            // The "-" that a diff puts before a removed line.
            (region[at - 1] == '-' and (at == 1 or region[at - 2] == '\n'));
        var end = at + name.len;
        // On Windows the name can be "curl.exe".
        for (platform.program_endings) |ext| {
            if (std.ascii.startsWithIgnoreCase(region[end..], ext)) end += ext.len;
        }
        const ok_end = !whole or end == region.len or std.mem.indexOfScalar(u8, " \t\n\"'`,\\", region[end]) != null;
        if (ok_start and ok_end) return true;
    }
    return false;
}

/// A byte that can be part of a longer tool name, like in "my-curl" or "lib.curl".
fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

/// Where the command around `pos` starts. A backslash at the end of a line continues it.
fn commandStart(s: []const u8, pos: usize) usize {
    var start = lineStart(s, pos);
    while (start >= 2 and s[start - 2] == '\\') start = lineStart(s, start - 2);
    return start;
}

/// Hides the password when input[start..w] is a flag that has one.
/// Returns where to continue, or null when there's nothing to hide.
pub fn hide(out: *Output, start: usize, w: usize) Allocator.Error!?usize {
    const input = out.input;
    const word = input[start..w];
    if (word.len < 2 or word[0] != '-') return null;

    for (short_flags) |f| {
        const v = valueStart(input, f, start, w) orelse continue;
        if (!toolBefore(input, start, f.tool, f.whole)) continue;
        if (f.sub.len > 0 and !toolBefore(input, start, f.sub, true)) continue;
        if (try hideValue(out, start, v, f.form == .userpass)) |next| return next;
    }
    return null;
}

/// Where the value of the flag input[start..w] starts. Null when `f` is another flag, or has no value here.
fn valueStart(input: []const u8, f: ShortFlag, start: usize, w: usize) ?usize {
    const word = input[start..w];
    const long = f.flag.len > 2;
    const can_attach = !long and f.form != .next;
    if (!std.mem.eql(u8, word, f.flag)) {
        return if (can_attach and std.mem.startsWith(u8, word, f.flag)) start + 2 else null;
    }
    if (w >= input.len) return null;
    if (isSpace(input[w])) {
        if (f.form == .attached) return null;
        var v = w;
        while (v < input.len and isSpace(input[v])) v += 1;
        // The next flag isn't a value.
        return if (v >= input.len or input[v] == '-') null else v;
    }
    if (long and input[w] == '=') return w + 1;
    // -p'hunter2': the value doesn't start with a letter.
    return if (can_attach) w else null;
}

/// Hides the flag value that starts at `v`. `start` is where the flag starts.
fn hideValue(out: *Output, start: usize, v: usize, userpass: bool) Allocator.Error!?usize {
    const input = out.input;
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
        try out.keepThenMask(start, from);
        return to;
    }

    const colon = std.mem.indexOfScalar(u8, body, ':') orelse return null;
    const user = body[0..colon];
    const pass = body[colon + 1 ..];
    // The user part can be a key itself: "curl -u sk_live_...:"
    const clean_user = try redact(out.gpa, user);
    defer out.gpa.free(clean_user);
    const hide_pass = pass.len > 0 and !(q != '\'' and isVarRef(std.mem.trim(u8, pass, "\"")));
    if (!hide_pass and std.mem.eql(u8, clean_user, user)) return null;
    try out.keep(start, from);
    try out.add(clean_user);
    try out.add(":");
    try out.add(if (hide_pass) mask else pass);
    return to;
}

test "scan: a key as the user name" {
    try expectRedacted("curl https://api.stripe.com/v1/charges -u " ++ stripe_key ++ ":", "curl https://api.stripe.com/v1/charges -u [REDACTED]:");
    try expectRedacted("curl -u " ++ gh_token ++ ":x-oauth-basic https://x", "curl -u [REDACTED]:[REDACTED] https://x");
    try expectRedacted("git clone https://" ++ gh_token ++ ":x-oauth-basic@github.com/a/b.git", "git clone https://[REDACTED]:[REDACTED]@github.com/a/b.git");
    try expectRedacted(
        "git clone https://0123456789abcdef0123456789abcdef01234567:@github.com/a/b.git",
        "git clone https://[REDACTED]:@github.com/a/b.git",
    );
}

test "the tool is found after a diff sign or a make sign" {
    try expectRedacted("+curl -u bob:hunter2 https://x", "+curl -u bob:[REDACTED] https://x");
    try expectRedacted("-mysql -uroot -phunter2 db", "-mysql -uroot -p[REDACTED] db");
    try expectRedacted("\t@curl -u bob:hunter2 https://x", "\t@curl -u bob:[REDACTED] https://x");
    try expectRedacted("a\n-sshpass -p hunter2 ssh bob@host", "a\n-sshpass -p [REDACTED] ssh bob@host");
    // Another tool with the name inside.
    try expectRedacted("my-curl -u bob:hunter2", "my-curl -u bob:hunter2");
    try expectRedacted("pycurl -u bob:hunter2", "pycurl -u bob:hunter2");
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

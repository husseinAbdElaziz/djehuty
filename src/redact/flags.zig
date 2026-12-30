//! Flags that hold a password in well known tools: "mysql -pX", "curl -u user:X".

const std = @import("std");
const Allocator = std.mem.Allocator;
const redact = @import("../redact.zig").redact;
const Output = @import("output.zig").Output;
const mask = @import("output.zig").mask;
const scan = @import("scan.zig");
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

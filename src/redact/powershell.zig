//! Ways to write a secret in PowerShell that the other rules don't know. Only used on Windows.
//! The secret can be anywhere in the command, so this hides the whole command.

const std = @import("std");
const Allocator = std.mem.Allocator;
const classifyName = @import("names.zig").classifyName;
const mask = @import("output.zig").mask;
const redactPlain = @import("../redact.zig").redactPlain;

/// Returns a copy of `text` without these commands. Caller frees.
pub fn redact(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var start: usize = 0;
    while (true) {
        const end = commandEnd(text, start);
        const command = std.mem.trimEnd(u8, text[start..end], "\r");
        try out.appendSlice(gpa, if (hasSecret(command) or holdsPassword(text, command)) mask else command);
        try out.appendSlice(gpa, text[start + command.len .. end]);
        if (end == text.len) break;
        try out.append(gpa, '\n');
        start = end + 1;
    }
    return out.toOwnedSlice(gpa);
}

/// A line that ends with a backtick or "|" goes on in the next one.
/// A text block that starts with @' or @" goes on until '@ or "@.
fn commandEnd(text: []const u8, start: usize) usize {
    var from = start;
    while (std.mem.indexOfScalarPos(u8, text, from, '\n')) |end| {
        const line = std.mem.trimEnd(u8, text[from..end], " \t\r");
        if (opensBlock(line)) {
            const close = std.mem.indexOfPos(u8, text, end, &.{ '\n', line[line.len - 1], '@' }) orelse return text.len;
            from = close + 1;
            continue;
        }
        if (!std.mem.endsWith(u8, line, "`") and !std.mem.endsWith(u8, line, "|")) return end;
        from = end + 1;
    }
    return text.len;
}

fn opensBlock(line: []const u8) bool {
    return std.mem.endsWith(u8, line, "@'") or std.mem.endsWith(u8, line, "@\"");
}

/// "$p = 'hunter2'", when another line gives $p to ConvertTo-SecureString.
fn holdsPassword(text: []const u8, command: []const u8) bool {
    const line = std.mem.trimStart(u8, command, " \t");
    if (line.len < 2 or line[0] != '$') return false;
    var end: usize = 1;
    while (end < line.len and isNameChar(line[end])) end += 1;
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, line[end..], " \t"), "=")) return false;
    const name = line[0..end];
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |other| {
        if (!has(other, "ConvertTo-SecureString")) continue;
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(other, from, name)) |at| : (from = at + 1) {
            const after = at + name.len;
            if (after == other.len or !isNameChar(other[after])) return true;
        }
    }
    return false;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// True when a value starts with "(" or "@". The other filter can't tell where it ends.
fn hasOddValue(command: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, command, i, '=')) |eq| : (i = eq + 1) {
        // "==", "!=" and "<=" compare, they don't set a value.
        if (eq > 0 and std.mem.indexOfScalar(u8, "=!<>", command[eq - 1]) != null) continue;
        const value = std.mem.trimStart(u8, command[eq + 1 ..], " \t");
        if (value.len > 0 and (value[0] == '(' or value[0] == '@')) return true;
    }
    return false;
}

/// "Server=db;User Id=sa;Pwd=hunter2"
fn hasConnectionPassword(command: []const u8) bool {
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(command, from, "pwd=")) |at| : (from = at + 1) {
        if (at > 0 and std.mem.indexOfScalar(u8, ";\"' ", command[at - 1]) != null) return true;
    }
    return false;
}

fn hasSecret(command: []const u8) bool {
    if (has(command, "ConvertTo-SecureString") or has(command, "/pass:") or has(command, "/password:")) return true;
    if (has(command, "NetworkCredential") or hasConnectionPassword(command)) return true;
    if (setsWithBraces(command) or givesNetPassword(command)) return true;

    var secret_name = false;
    var sets = has(command, "SetEnvironmentVariable");
    const env = has(command, "env:");
    var i: usize = 0;
    while (i < command.len) {
        const from = i;
        while (i < command.len and (std.ascii.isAlphanumeric(command[i]) or command[i] == '_' or command[i] == '-')) i += 1;
        const word = command[from..i];
        i += 1;
        if (word.len == 0) continue;
        if (classifyName(word).kind != .none) secret_name = true;
        if (isAny(word, &.{ "Set-Variable", "New-Variable", "sv", "nv" })) sets = true;
        if (env and isAny(word, &.{ "Set-Item", "New-Item", "Set-Content", "si", "ni", "sc" })) sets = true;
        // PowerShell also takes "-Val" for "-Value".
        if (word.len >= 3 and std.ascii.startsWithIgnoreCase("-Value", word)) sets = true;
        // The password of "schtasks /create".
        if (from > 0 and command[from - 1] == '/' and isAny(word, &.{"rp"})) return true;
    }
    if (!secret_name) return false;
    // The value is on the next line.
    const more_lines = has(command, "`\n") or has(command, "`\r\n");
    return sets or more_lines or hasOddValue(command);
}

/// ${env:API_TOKEN} = "..."
fn setsWithBraces(command: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, command, i, "${")) |open| {
        const close = std.mem.indexOfScalarPos(u8, command, open, '}') orelse return false;
        i = close + 1;
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, command[i..], " \t"), "=")) continue;
        const full = command[open + 2 .. close];
        const name = if (std.mem.lastIndexOfScalar(u8, full, ':')) |colon| full[colon + 1 ..] else full;
        if (classifyName(name).kind != .none) return true;
    }
    return false;
}

/// "net user bob <password>" and "net use Z: \\server\share <password>"
fn givesNetPassword(command: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, command, " \t\r\n;|&()");
    while (words.next()) |word| {
        if (!isAny(word, &.{ "net", "net.exe", "net1" })) continue;
        const sub = words.next() orelse return false;
        const user = isAny(sub, &.{"user"});
        if (!user and !isAny(sub, &.{"use"})) continue;
        var plain: usize = 0;
        while (words.next()) |arg| {
            if (arg[0] == '/' or std.mem.eql(u8, arg, "*")) continue;
            // The drive and the share.
            if (!user and (std.mem.startsWith(u8, arg, "\\\\") or (arg.len == 2 and arg[1] == ':'))) continue;
            plain += 1;
        }
        // With "net user" the first one is the name.
        return plain > @intFromBool(user);
    }
    return false;
}

fn has(text: []const u8, part: []const u8) bool {
    return std.ascii.findIgnoreCase(text, part) != null;
}

fn isAny(word: []const u8, list: []const []const u8) bool {
    for (list) |one| if (std.ascii.eqlIgnoreCase(word, one)) return true;
    return false;
}

/// Both filters, in the same order as on Windows.
fn both(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    const first = try redact(gpa, input);
    defer gpa.free(first);
    return redactPlain(gpa, first);
}

fn expectRedacted(input: []const u8, want: []const u8) !void {
    const gpa = std.testing.allocator;
    const got = try both(gpa, input);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
    const again = try both(gpa, got);
    defer gpa.free(again);
    try std.testing.expectEqualStrings(want, again);
}

test "secrets written the PowerShell way are hidden" {
    for ([_][]const u8{
        "${env:API_TOKEN} = 'hunter22222'",
        "$cred = ConvertTo-SecureString 'hunter22222' -AsPlainText -Force",
        "convertto-securestring -AsPlainText -Force hunter22222",
        "'hunter22222' | ConvertTo-SecureString -AsPlainText -Force",
        "'hunter22222' |\r\n  ConvertTo-SecureString -AsPlainText",
        "ConvertTo-SecureString `\n  'hunter22222' `\n  -AsPlainText",
        "[pscredential]::new('bob', (ConvertTo-SecureString 'hunter22222' -AsPlainText))",
        "[Environment]::SetEnvironmentVariable('API_TOKEN', 'hunter22222', 'User')",
        "Set-Item -Path Env:API_TOKEN -Value 'hunter22222'",
        "si env:token hunter22222",
        "New-Item Env:\\API_TOKEN -Val hunter22222",
        "Set-Variable -Name password -Value hunter22222",
        "sv password hunter22222",
        "cmdkey /add:server /user:bob /pass:hunter22222",
        "schtasks /create /ru bob /rp hunter22222",
        "net use Z: \\\\server\\share hunter22222 /user:bob",
        "net user bob hunter22222 /add",
    }) |line| try expectRedacted(line, mask);
    try expectRedacted("$env:API_TOKEN = 'hunter22222'", "$env:API_TOKEN = '[REDACTED]'");
    try expectRedacted("ls\r\nnet user bob hunter22222\r\ncd ..\r\n", "ls\r\n[REDACTED]\r\ncd ..\r\n");
}

test "normal PowerShell commands are kept" {
    for ([_][]const u8{
        "",
        "Get-ChildItem -Recurse | Where-Object Name -like '*.zig'",
        "echo $env:API_TOKEN",
        "curl -H \"X-Trace: ${env:TRACE_ID}\" https://x",
        "Remove-Item Env:API_TOKEN",
        "New-Item src/auth_token.ts",
        "Set-Item -Path Env:EDITOR -Value code",
        "[Environment]::SetEnvironmentVariable('EDITOR', 'code', 'User')",
        "${env:EDITOR} = 'code'",
        "net use",
        "net use Z: \\\\server\\share",
        "net use Z: /delete",
        "net user bob /active:yes",
        "docker run -v ./tokens:/data x",
        "foreach ($i in 1..2) {\n  $i\n}\n",
    }) |line| try expectRedacted(line, line);
}

test "a password in an odd place is hidden" {
    for ([_][]const u8{
        // The value of -Password is another command.
        "New-LocalUser bob -Password (ConvertTo-SecureString 'hunter22222' -AsPlainText -Force)",
        "Set-ADAccountPassword bob -NewPassword (ConvertTo-SecureString 'hunter22222' -AsPlainText -Force)",
        "$env:API_TOKEN = (\"hunter22222\")",
        "Invoke-Sqlcmd -ConnectionString \"Server=db;User Id=sa;Pwd=hunter22222\"",
        "[Net.NetworkCredential]::new('bob','hunter22222')",
        "wmic /user:bob /password:hunter22222 os get",
        // The value is on the next line.
        "$env:API_TOKEN = @'\nhunter22222\n'@",
        "ConvertTo-SecureString -AsPlainText -Force -String @'\nhunter22222\n'@",
        "$env:API_TOKEN=`\n'hunter22222'",
    }) |line| try expectRedacted(line, mask);
    // The password is in a variable with a plain name.
    try expectRedacted("$p = 'hunter22222'\n$s = ConvertTo-SecureString $p -AsPlainText\nls", "[REDACTED]\n[REDACTED]\nls");
    try expectRedacted("$p = 'code'\n$px = ConvertTo-SecureString $px2 -AsPlainText", "$p = 'code'\n[REDACTED]");

    // On Windows the tool can have ".exe" in its name.
    try expectRedacted("curl.exe -u bob:hunter22222 https://x", "curl.exe -u bob:[REDACTED] https://x");
    try expectRedacted("docker.exe login -u bob -p hunter22222", "docker.exe login -u bob -p [REDACTED]");
    try expectRedacted("sqlcmd.EXE -S db -U sa -P hunter22222", "sqlcmd.EXE -S db -U sa -P [REDACTED]");
    try expectRedacted("az.cmd login -u bob -p hunter22222", "az.cmd login -u bob -p [REDACTED]");
    try expectRedacted("plink -pw hunter22222 bob@host", "plink -pw [REDACTED] bob@host");
    try expectRedacted("& \"C:\\Program Files\\PuTTY\\plink.exe\" -pw hunter22222 bob@host", "& \"C:\\Program Files\\PuTTY\\plink.exe\" -pw [REDACTED] bob@host");

    for ([_][]const u8{
        "$when = (Get-Date)",
        "if (token == (other)) { return }",
        "cd $pwd",
        "Get-Content notes.txt | Select-String pwd",
        "$text = @'\nhello\n'@",
        "Write-Output one `\n  two",
    }) |line| try expectRedacted(line, line);
}

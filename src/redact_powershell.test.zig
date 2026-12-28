const std = @import("std");
const base = @import("redact.zig");
const powershell = @import("redact_powershell.zig");

/// Both filters, in the same order as on Windows.
fn both(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    const first = try powershell.redact(gpa, input);
    defer gpa.free(first);
    return base.redactPlain(gpa, first);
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
    }) |line| try expectRedacted(line, base.mask);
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
    }) |line| try expectRedacted(line, base.mask);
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

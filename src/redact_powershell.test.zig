const std = @import("std");
const base = @import("redact.zig");
const powershell = @import("redact_powershell.zig");

/// Both filters, one after the other, like on Windows.
fn expectRedacted(input: []const u8, want: []const u8) !void {
    const gpa = std.testing.allocator;
    const first = try base.redact(gpa, input);
    defer gpa.free(first);
    const got = try powershell.redact(gpa, first);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
    const again = try powershell.redact(gpa, got);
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

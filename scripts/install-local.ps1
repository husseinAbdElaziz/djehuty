# Build djehuty from this folder and install it for the current user, on Windows.
#
#   scripts\install-local.ps1             install into %LOCALAPPDATA%\Programs\djehuty
#   scripts\install-local.ps1 -Uninstall  remove it again
#
# It needs Zig and Git. When Windows refuses to run it:
#   powershell -ExecutionPolicy Bypass -File scripts\install-local.ps1
param([switch] $Uninstall)

$ErrorActionPreference = 'Stop'
$dir = "$env:LOCALAPPDATA\Programs\djehuty"

if ($Uninstall) {
    if (Test-Path "$dir\djehuty.exe") { $null = & "$dir\djehuty.exe" daemon stop }
    # The daemon can take 2 seconds to exit, and its file is locked until then.
    for ($i = 0; $i -lt 30 -and (Test-Path $dir); $i++) {
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 100
    }
    if (Test-Path $dir) { throw "Can't delete $dir. Close the other PowerShell windows and try again." }
    # Read it raw, so names like %USERPROFILE% stay in it.
    $path = (Get-Item HKCU:\Environment).GetValue('Path', '', 'DoNotExpandEnvironmentNames') -split ';'
    if ($path -contains $dir) { Set-ItemProperty HKCU:\Environment Path (($path -ne $dir) -join ';') -Type ExpandString }
    Write-Host "Removed djehuty from $dir."
    Write-Host 'Still there, remove by hand if you want:'
    Write-Host '  - the djehuty lines in the $PROFILE of PowerShell 7'
    Write-Host '  - %APPDATA%\djehuty and %LOCALAPPDATA%\djehuty'
    return
}

if (-not (Get-Command zig -ErrorAction Ignore)) { throw "Zig isn't installed. Run: winget install zig.zig --version 0.17.1   Then open a new window." }
# The build runs a small sh script. Git has sh, but often not on PATH.
if (-not (Get-Command sh -ErrorAction Ignore)) {
    $git = Get-Command git -ErrorAction Ignore
    if (-not $git) { throw "Git isn't installed. Run: winget install Git.Git   Then open a new window." }
    $env:Path += ';' + (Join-Path (Split-Path (Split-Path $git.Source)) 'bin')
}

Push-Location (Split-Path $PSScriptRoot)
try {
    Write-Host 'Building. The first time also downloads PowerShell 7.4.0 (110 MB), which compiles the plugin...'
    zig build -Doptimize=safe
    if ($LASTEXITCODE -ne 0) { throw 'The build failed, nothing was installed.' }
    & (Join-Path $PSScriptRoot 'install.ps1') -Program (Join-Path $PWD 'zig-out\bin\djehuty.exe')
} finally {
    Pop-Location
}

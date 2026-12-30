# Does the same as predictor.sh, for a build on Windows.
# The shell of Git Bash sometimes hangs there, and then the build never ends.
#
#   powershell -File scripts/predictor.ps1 predictor.dll helper/powershell/*.cs
#
# The PowerShell that comes with Windows runs this. It uses .NET and no cmdlets,
# because started from a newer PowerShell it can't always load its own.
$ErrorActionPreference = 'Stop'
$out, $sources = $args
$env:OUT = $out
# One file per line.
$env:SOURCES = $sources -join "`n"

# Keep these the same as in predictor.sh. Windows on ARM runs this one too.
$version = '7.4.0'
$file = "PowerShell-$version-win-x64.zip"
$want = '62151db1d98a8b56aeb249cc8a3ce17948f1c83b4062dac8d0c4302de71cbd75'

$dir = [IO.Path]::GetFullPath(".zig-cache/powershell-$version")
$tmp = [IO.Path]::GetFullPath('.zig-cache/tmp-powershell.' + [IO.Path]::GetRandomFileName())
$tools = "$env:SystemRoot/System32"
try {
    if (-not [IO.Directory]::Exists($dir)) {
        [void][IO.Directory]::CreateDirectory("$tmp/new")
        & "$tools/curl.exe" -fsSL --proto '=https' -o "$tmp/$file" "https://github.com/PowerShell/PowerShell/releases/download/v$version/$file"
        if ($LASTEXITCODE) { throw "predictor.ps1: can't download $file" }
        $stream = [IO.File]::OpenRead("$tmp/$file")
        $got = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($stream)).Replace('-', '')
        $stream.Dispose()
        if ($got -ne $want) { throw "predictor.ps1: the checksum of $file doesn't match" }
        & "$tools/tar.exe" -xf "$tmp/$file" -C "$tmp/new"
        if ($LASTEXITCODE) { throw "predictor.ps1: can't open $file" }
        # Two builds can run at the same time, and the other one can be faster.
        # Windows refuses the move while an antivirus reads the new files, so try again.
        foreach ($wait in 1, 2, 4, 8, 0) {
            try { [IO.Directory]::Move("$tmp/new", $dir) } catch { }
            if ([IO.Directory]::Exists($dir)) { break }
            [Threading.Thread]::Sleep($wait * 1000)
        }
        if (-not [IO.Directory]::Exists($dir)) { throw "predictor.ps1: can't make $dir" }
    }

    # Zig can run this again with an old file still there, and PowerShell doesn't overwrite it.
    [IO.File]::Delete([IO.Path]::GetFullPath($out))
    $env:POWERSHELL_TELEMETRY_OPTOUT = '1'
    $env:POWERSHELL_UPDATECHECK = 'Off'
    $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = '1'
    # No double quotes in here. The old PowerShell loses them on the way.
    & "$dir/pwsh.exe" -NoLogo -NoProfile -NonInteractive -Command '
        $ErrorActionPreference = ''Stop''
        Add-Type -LiteralPath ($env:SOURCES -split [char]10) -OutputType Library `
            -OutputAssembly ([IO.Path]::GetFullPath($env:OUT)) -CompilerOptions ''-optimize+''
    '
    exit $LASTEXITCODE
} finally {
    if ([IO.Directory]::Exists($tmp)) { [IO.Directory]::Delete($tmp, $true) }
}

# End-to-end tests for PowerShell: a real daemon and the real plugin.
# Usage: pwsh -NoProfile -File test/e2e.ps1 <path-to-djehuty>
# Nothing here touches your real config or history.
# On Linux, djehuty has no PowerShell plugin inside. Give the DLL from scripts/predictor.sh as the second one.
param([Parameter(Mandatory)] [string] $Program, [string] $Predictor)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$Program = (Resolve-Path $Program).Path
$root = Split-Path $PSScriptRoot
$plugin = Get-Content -Raw "$root/shell/djehuty.ps1"
$script:failed = 0
$script:passed = 0
function Check($name, $good, $got) {
    if ($good) { $script:passed++; "  ok    $name" }
    else { $script:failed++; "  FAIL  $name"; "        got: $got" }
}

# A short path, because unix socket paths have a small size limit.
$t = Join-Path ([IO.Path]::GetTempPath()) "dj$PID"
$proj = "$t/my proj"
$null = New-Item -ItemType Directory -Force "$t/local", "$t/roaming", "$proj/src"
$env:LOCALAPPDATA = "$t/local"
$env:APPDATA = "$t/roaming"
$env:USERPROFILE = $t
# So the same file runs on Linux too.
$env:XDG_STATE_HOME = "$t/local"
$env:XDG_CONFIG_HOME = "$t/roaming"
$env:PATH = (Split-Path $Program) + [IO.Path]::PathSeparator + $env:PATH
$tick = $IsWindows ? '`' : '\'
$slash = $IsWindows ? '\' : '/'

try {
    'basics'
    Check 'version' ((& $Program version) -like 'djehuty *')
    Check 'help' ((& $Program help) -match 'djehuty doctor')
    $null = & $Program nope 2>&1
    Check 'unknown command fails' ($LASTEXITCODE -eq 1) $LASTEXITCODE
    if ($IsWindows) {
        $details = (Get-Item $Program).VersionInfo
        Check 'Windows shows the name and version' ("$($details.ProductName) $($details.ProductVersion)" -eq (& $Program version)) $details
        $printed = (& $Program init powershell) -join "`n"
        $dll = @(Get-ChildItem "$t/local/djehuty/predictor-*.dll")
        Check 'init writes the DLL' ($dll.Count -eq 1) $dll
        Check 'init prints the plugin' ($printed.Trim() -eq $plugin.Replace('@PREDICTOR@', $dll[0].Name).Replace("`r", '').Trim())
        $plugin = $printed
        # The setup asks questions, so it needs a terminal.
        $out = 'x' | & $Program init 2>&1
        Check 'the setup finds PowerShell' ("$out" -match 'in a terminal') "$out"
    }

    'plugin'
    Import-Module PSReadLine
    # The import skips the line with a password in it.
    $saved = "$t/saved.txt"
    [IO.File]::WriteAllText($saved, "docker compose up -d`nforeach (`$i in 1..2) {```n`$i }`ndeploy --password hunter22222`n")
    Set-PSReadLineOption -HistorySavePath $saved
    Set-Location $proj
    git init -q -b main . 2>&1 | Out-Null
    'x' > 'my notes.md'
    'x' > 'src/main.zig'
    function global:prompt { "mine $?> " }
    if (-not $IsWindows) {
        $null = New-Item -ItemType Directory -Force "$t/local/djehuty"
        Copy-Item $Predictor "$t/local/djehuty/predictor-test.dll"
        $plugin = $plugin.Replace('@PREDICTOR@', 'predictor-test.dll')
    }
    $plugin | Invoke-Expression
    Check 'the plugin loads' ($null -ne $_dj.Predictor) ($Error | Select-Object -First 1)
    $p = $_dj.Predictor
    $p.Wait()
    $status = djehuty daemon status 2>$null
    Check 'it starts the daemon' ($status -like 'Running*') $status
    if ($status -notlike 'Running*') {
        # Run it here, so the log says why.
        $run = Start-Process $Program 'daemon', 'run' -PassThru -NoNewWindow -RedirectStandardError "$t/error.txt"
        if (-not $run.WaitForExit(5000)) { $run.Kill() }
        Get-Content "$t/error.txt" | Select-Object -First 25
        throw 'The other tests need the daemon.'
    }

    $client = [System.Management.Automation.Subsystem.Prediction.PredictionClient]::new('test', 'Terminal')
    function Ask($line) {
        $context = [System.Management.Automation.Subsystem.Prediction.PredictionContext]::Create($line)
        @($p.GetSuggestion($client, $context, [Threading.CancellationToken]::None).SuggestionEntries.SuggestionText)
    }
    # What the console does after a command.
    function Ran($line, [switch] $Fails) {
        $now = Get-Date
        Add-History ([pscustomobject]@{ CommandLine = $line; ExecutionStatus = 'Completed'; StartExecutionTime = $now; EndExecutionTime = $now })
        $null = 1
        if ($Fails) { Write-Error 'x' -ErrorAction SilentlyContinue }
        prompt
    }

    'suggestions'
    Check 'your own prompt still works' ((prompt) -eq 'mine True> ') (prompt)
    Check 'the prompt sees a failed command' (($shown = Ran 'git nope' -Fails) -eq 'mine False> ') $shown
    # The first answer of a new daemon can be slow.
    for ($i = 0; $i -lt 30 -and (Ask 'git che') -notcontains 'git checkout'; $i++) { Start-Sleep -Milliseconds 100 }
    Check 'a sub-command' ((Ask 'git che') -contains 'git checkout') (Ask 'git che')
    if ($IsWindows) {
        Check 'the history of PowerShell' ((Ask 'docker co') -contains 'docker compose up -d') (Ask 'docker co')
        Check 'a secret in it is skipped' (-not ((Ask 'deploy --p') -match 'hunter')) (Ask 'deploy --p')
    }
    $null = Ran 'zig build test --summary all'
    $null = Ran 'login --password hunter22222'
    $null = Ran '$env:API_TOKEN = "abc123secret"'
    $null = Ran 'echo größe'
    $p.Wait()
    Check 'a command you ran' ((Ask 'zig bu') -contains 'zig build test --summary all') (Ask 'zig bu')
    Check 'letters that are not ASCII' ((Ask 'echo gr') -contains 'echo größe') (Ask 'echo gr')
    $file = Get-Content -Raw "$t/local/djehuty/history.tsv"
    Check 'passwords are not stored' ($file -notmatch 'hunter2|abc123' -and $file -match 'zig build test') $file
    Check 'the folder is stored' ($file.Contains($p.Folder + "`tzig build")) $file
    Check 'a file name with a space' ((Ask 'cat my') -contains "cat my$tick notes.md") (Ask 'cat my')
    Check 'a file in a folder' ((Ask "cat src${slash}m") -contains "cat src${slash}main.zig") (Ask "cat src${slash}m")

    # Fails when a new PSReadLine is too different inside.
    Check 'the menu finds its place in PSReadLine' ($null -ne [Djehuty.Menu]::Open($p, [Microsoft.PowerShell.PSConsoleReadLine])) (Get-Module PSReadLine).Version
    Check 'the plugin gets answers' ($p.Check() -eq '') $p.Check()

    # Windows refuses this when the output isn't a terminal.
    try { Set-PSReadLineOption -PredictionViewStyle ListView } catch { }
    if ((Get-PSReadLineOption).PredictionViewStyle -eq 'ListView') {
        Check 'the list has more rows' ((Ask 'git st').Count -gt 1) (Ask 'git st')
        # git answers in the background, and the first time can be slow.
        for ($i = 0; $i -lt 30 -and (Ask 'git add ') -notcontains "git add my$tick notes.md"; $i++) { Start-Sleep -Milliseconds 100 }
        Check 'git add lists changed files' ((Ask 'git add ') -contains "git add my$tick notes.md") (Ask 'git add ')
    }

    $watch = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt 200; $i++) { $null = Ask 'git sta' }
    $ms = $watch.Elapsed.TotalMilliseconds / 200
    # PSReadLine doesn't show an answer that takes more than 20 ms.
    Check ('an answer takes {0:n1} ms' -f $ms) ($ms -lt 10)

    'daemon'
    # This waits forever when the daemon keeps our output open.
    Check 'the output of a restart can be read' ((djehuty daemon restart) -eq 'Restarted.')
    Check 'it stops' ((djehuty daemon stop) -eq 'Stopped.')
    $null = Ran 'echo after the stop'
    $p.Wait()
    Check 'the next command starts it again' ((Ask 'echo aft') -contains 'echo after the stop') (Ask 'echo aft')
    Check 'the old history is still there' ((Ask 'zig bu') -contains 'zig build test --summary all') (Ask 'zig bu')

    'a program as the model'
    $null = & $Program config set providers.fake.kind cli
    $null = & $Program config set providers.fake.command 'echo Get-ChildItem "a b"'
    $null = & $Program config set provider fake
    $out = 'list files' | & $Program cmd 2>&1
    Check 'the command and its quotes arrive' ("$out" -match '^Get-ChildItem "?a b"?$') "$out"
} finally {
    Set-Location $root
    & $Program daemon stop | Out-Null
    Remove-Item -Recurse -Force $t -ErrorAction Ignore
}

"$script:passed passed, $script:failed failed"
exit [int]($script:failed -gt 0)

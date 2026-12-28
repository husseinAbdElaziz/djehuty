# Djehuty for PowerShell 7.4 or newer. "djehuty init" adds it to your profile.
#
#   Right arrow  accept the grey text
#   Alt-F        accept one word of it
#   Down / Up    move in the menu
#   Tab          insert the picked row, or complete the current word
#   Esc          close the menu for this command line
#   Ctrl-G       turn what you typed into a command
#
# PSReadLine draws the grey text. It asks the class below for it. The menu is ours.
if (-not $global:_dj -and $PSVersionTable.PSVersion -ge [version]'7.4' -and (Get-Module PSReadLine) -and
    $ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage' -and
    (Get-Command djehuty -CommandType Application -ErrorAction Ignore)) {

$global:_dj = @{
    Program = @(Get-Command djehuty -CommandType Application)[0].Source
    Prompt  = $function:prompt
    Id      = (Get-History -Count 1).Id   # the last command we saw
    Last    = ''                          # its text and exit code, for "djehuty explain"
    Exit    = 0
    Folder  = ''                          # the folder the next command runs in
    Error   = ''                          # why there are no suggestions
}

& {
    # Keep the folder the same as in src/paths.zig.
    $dir = "$env:LOCALAPPDATA/djehuty"
    # Made from helper/powershell/predictor.cs. Djehuty writes the file, and puts its name here.
    $dll = "$dir/@PREDICTOR@"
    try {
        # Without it the folder would be at the top of the drive, where anyone can put a file.
        if (-not $env:LOCALAPPDATA) { throw 'LOCALAPPDATA is not set' }
        if (-not (Test-Path -LiteralPath $dll)) { $null = & $global:_dj.Program init powershell }
        Add-Type -LiteralPath $dll
        $global:_dj.Predictor = [Djehuty.Predictor]::new($global:_dj.Program, [IO.Path]::GetFullPath("$dir/daemon.sock"),
            (Get-PSReadLineOption).HistorySavePath, [Microsoft.PowerShell.PSConsoleReadLine])
        [System.Management.Automation.Subsystem.SubsystemManager]::RegisterSubsystem(
            [System.Management.Automation.Subsystem.SubsystemKind]::CommandPredictor, $global:_dj.Predictor)
        # Only "Plugin", because our history already has the lines of PSReadLine.
        # A program that reads the output of PowerShell has no terminal, so there's nothing to draw.
        if (-not [Console]::IsOutputRedirected) {
            Set-PSReadLineOption -PredictionSource Plugin
            if ($env:DJEHUTY_MENU -ne '0') { $global:_dj.Menu = [Djehuty.Menu]::Open($global:_dj.Predictor, [Microsoft.PowerShell.PSConsoleReadLine]) }
        }
    } catch {
        $global:_dj.Error = "$_"
        Write-Warning "djehuty: no suggestions in this window: $_"
    }
}

# Runs before each prompt. Sends the last command to the daemon.
function global:prompt {
    $ok = $?
    $dj = $global:_dj
    $last = Get-History -Count 1
    if ($last -and $last.Id -ne $dj.Id) {
        $dj.Id = $last.Id
        $dj.Last = $last.CommandLine
        $dj.Exit = if ($ok) { 0 } elseif ($global:LASTEXITCODE) { $global:LASTEXITCODE } else { 1 }
        $err = if (-not $ok -and $global:Error.Count) { $global:Error[0] }
        # The daemon forgets 127, a typo.
        if ($err.FullyQualifiedErrorId -eq 'CommandNotFoundException' -and $err.InvocationInfo.HistoryId -eq $last.Id) { $dj.Exit = 127 }
        # PSReadLine doesn't save a line with a password in it, and neither do we.
        $saves = (Get-PSReadLineOption).AddToHistoryHandler
        if ($dj.Predictor -and (-not $saves -or "$($saves.Invoke($dj.Last))" -in 'True', 'MemoryAndFile')) {
            $dj.Predictor.Record($dj.Exit, $dj.Folder, $dj.Last)
        }
    }
    # Not in places like the registry (HKLM:), because they have no files.
    $here = $ExecutionContext.SessionState.Path.CurrentLocation
    $dj.Folder = if ($here.Provider.Name -eq 'FileSystem') { $here.ProviderPath.Replace('\', '/') } else { '' }
    if ($dj.Predictor) { $dj.Predictor.Folder = $dj.Folder }
    if ($dj.Menu) { $dj.Menu.NewLine() }
    # Your own prompt can look at $?, so set it back.
    if (-not $ok) { Write-Error 'failed' -ErrorAction Ignore }
    & $dj.Prompt
}

# Why this window has no suggestions or no menu, for "djehuty doctor".
$global:_dj.Check = {
    $source = (Get-PSReadLineOption).PredictionSource
    if ($global:_dj.Error) { return $global:_dj.Error }
    if ("$source" -notlike '*Plugin') { return "PredictionSource is '$source'. Remove that line from your `$PROFILE, or put it before the djehuty line." }
    $why = $global:_dj.Predictor.Check()
    if ($why) { return $why }
    if ($env:DJEHUTY_MENU -eq '0') { return }
    if (-not $global:_dj.Menu) { return "No menu, because this PSReadLine is too different: $((Get-Module PSReadLine).Version). F2 still shows a list." }
    if ($global:_dj.Menu.Error) { "The menu stopped: $($global:_dj.Menu.Error)" }
}

# Tells djehuty the last command.
function global:djehuty {
    $env:DJEHUTY_LAST_CMD = $global:_dj.Last
    $env:DJEHUTY_LAST_EXIT = $global:_dj.Exit
    $env:DJEHUTY_PWSH = [Environment]::ProcessPath
    if ($args[0] -eq 'doctor') { $env:DJEHUTY_PWSH_ERROR = & $global:_dj.Check }
    try {
        if ($MyInvocation.ExpectingInput) { $input | & $global:_dj.Program @args } else { & $global:_dj.Program @args }
    } finally {
        Remove-Item Env:DJEHUTY_LAST_CMD, Env:DJEHUTY_LAST_EXIT, Env:DJEHUTY_PWSH, Env:DJEHUTY_PWSH_ERROR -ErrorAction Ignore
    }
}

# Ctrl-G. Puts the command on the line, but never runs it.
Set-PSReadLineKeyHandler -Chord ($env:DJEHUTY_TRANSLATE_KEY ? $env:DJEHUTY_TRANSLATE_KEY : 'Ctrl+g') `
    -BriefDescription DjehutyTranslate -Description 'Turn what you typed into a command' -ScriptBlock {
    $line = ''
    $at = 0
    [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$at)
    if (-not $line.Trim()) { return }
    $dj = $global:_dj
    $code = $global:LASTEXITCODE
    $encoding = [Console]::OutputEncoding
    if ($dj.Predictor) { $dj.Predictor.Paused = $true }
    try {
        [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $line.Length, "$line   # djehuty: thinking...")
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        # Piped, because other users can see the arguments of a program.
        $out = ($line | & $dj.Program cmd 2>&1 | Out-String).Trim()
        $worked = $global:LASTEXITCODE -eq 0
        # Drop the keys typed while waiting. An Enter would run a command you didn't read.
        while ([Console]::KeyAvailable) { $null = [Console]::ReadKey($true) }
    } finally {
        [Console]::OutputEncoding = $encoding
        $global:LASTEXITCODE = $code
        if ($dj.Predictor) { $dj.Predictor.Paused = $false }
        $now = ''
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$now, [ref]$at)
        [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0, $now.Length, $(if ($worked) { $out } else { $line }))
    }
    if (-not $worked) {
        [Console]::Write("`n" + $(if ($out) { $out } else { 'djehuty: no answer' }) + "`n")
        # A new prompt under the message.
        [Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt($null, [Console]::CursorTop)
    }
}

# With the Emacs keys, Alt-F already does this.
if (-not (Get-PSReadLineKeyHandler -Chord 'Alt+f')) { Set-PSReadLineKeyHandler -Chord 'Alt+f' -Function AcceptNextSuggestionWord }

if ($global:_dj.Predictor) { $global:_dj.Predictor.StartInBackground() }

}

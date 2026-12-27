# Install or update djehuty on Windows, then set up PowerShell.
#
#   irm https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.ps1 | iex
#
# Installs into %LOCALAPPDATA%\Programs\djehuty.
# It must also run in the old Windows PowerShell 5.1, because that one is on every PC.
# With -Program it installs that file, and downloads nothing.
param([string] $Program)

# In a block, so a half-downloaded script does nothing and your own settings stay the same.
& {
    $ErrorActionPreference = 'Stop'
    # The progress bar makes downloads slow in the old PowerShell.
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $tmp = Join-Path ([IO.Path]::GetTempPath()) "djehuty-$([Guid]::NewGuid())"
    $dir = "$env:LOCALAPPDATA\Programs\djehuty"
    $exe = Join-Path $dir 'djehuty.exe'
    $null = New-Item -ItemType Directory -Force $tmp, $dir
    try {
        if (-not $Program) {
            $repo = 'https://github.com/husseinAbdElaziz/djehuty'
            $cpu = switch ($env:PROCESSOR_ARCHITECTURE) {
                'AMD64' { 'x86_64' }
                'ARM64' { 'aarch64' }
                default { throw "djehuty: unsupported CPU: $_" }
            }

            # This redirects to .../releases/tag/v0.1.1
            $request = [Net.WebRequest]::Create("$repo/releases/latest")
            $request.Method = 'HEAD'
            $response = $request.GetResponse()
            $version = ($response.ResponseUri.AbsoluteUri -split '/v')[-1]
            $response.Close()
            if ($version -notmatch '^[0-9A-Za-z.-]+$') { throw "djehuty: can't find the latest version" }

            $name = "djehuty-$version-windows-$cpu"
            Write-Host "Downloading djehuty $version (windows-$cpu)..."
            foreach ($file in "$name.zip", "$name.zip.sha256") {
                Invoke-WebRequest -UseBasicParsing "$repo/releases/download/v$version/$file" -OutFile (Join-Path $tmp $file)
            }
            $zip = Join-Path $tmp "$name.zip"
            $want = ((Get-Content "$zip.sha256" -Raw) -split ' ')[0]
            if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $want) { throw "djehuty: the checksum doesn't match, nothing was installed" }
            Expand-Archive $zip $tmp
            $Program = Join-Path (Join-Path $tmp $name) 'djehuty.exe'
        }

        # Windows can't overwrite a running program, but it can rename it.
        if (Test-Path $exe) {
            $null = & $exe daemon stop
            Move-Item $exe "$exe.old" -Force
        }
        Copy-Item $Program $exe
        Remove-Item "$exe.old" -ErrorAction SilentlyContinue
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Host "Installed: $(& $exe version) in $dir"

    # Add it to PATH, so every new terminal finds djehuty.
    if ([Environment]::GetEnvironmentVariable('Path', 'User') -split ';' -notcontains $dir) {
        # Read it raw, so names like %USERPROFILE% stay in it.
        $path = (Get-Item HKCU:\Environment).GetValue('Path', '', 'DoNotExpandEnvironmentNames')
        $path = (@(($path -split ';') -ne '') + $dir) -join ';'
        Set-ItemProperty HKCU:\Environment Path $path -Type ExpandString
        # This changes nothing, but it tells Windows to read PATH again.
        [Environment]::SetEnvironmentVariable('DJEHUTY_NONE', [NullString]::Value, 'User')
    }

    # Windows comes with PowerShell 5.1, and djehuty needs the new one.
    if (-not (Get-Command pwsh -ErrorAction Ignore) -and (Get-Command winget -ErrorAction Ignore)) {
        if ((Read-Host 'Djehuty needs PowerShell 7. Install it now? [Y/n]') -notmatch '^n') {
            winget install --id Microsoft.PowerShell --source winget
            # This window still has the old PATH, so the setup can't find pwsh without this.
            $env:Path += ';' + [Environment]::GetEnvironmentVariable('Path', 'Machine')
        }
    }
    if ((Get-Command pwsh -ErrorAction Ignore) -and ((& $exe doctor) -match '^shell +loaded')) {
        # Already set up, so this was an update. This writes the new plugin.
        $null = & $exe init powershell
    } else {
        Write-Host ''
        & $exe init
        if ($LASTEXITCODE -ne 0) {
            Write-Host "It's installed, but not set up yet. Open a new terminal and run: djehuty init"
            return
        }
    }
    Write-Host ''
    Write-Host 'Djehuty works only in PowerShell 7, not in the old 5.1. To open it, type: pwsh'
}

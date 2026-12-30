#!/bin/sh
# Compile the C# part of the PowerShell plugin. "zig build" runs this for Windows.
#
#   scripts/predictor.sh predictor.dll helper/powershell/*.cs
#
# PowerShell has a compiler inside, so we need no other tool. It must be 7.4.0, the
# oldest one that djehuty supports. A DLL from a newer one doesn't load there.
# The first time this downloads up to 110 MB into .zig-cache.
set -eu

export OUT="$1"
shift
# One file per line.
SOURCES=$(printf '%s\n' "$@")
export SOURCES
version=7.4.0

# The checksums are from hashes.sha256 in the PowerShell release.
case $(uname -s)-$(uname -m) in
  Darwin-arm64) file=powershell-$version-osx-arm64.tar.gz want=1674fdd5718cafb804eff7585fe8b7041362322aa944e0d2f816ca1d75e6351f ;;
  Darwin-x86_64) file=powershell-$version-osx-x64.tar.gz want=8b6bd0b4da7ac2053683ed298b396f8929ff5ca3b803065c736f53209e815c13 ;;
  Linux-aarch64) file=powershell-$version-linux-arm64.tar.gz want=13d317610ba133c002990c40622a886989368460451809861f378c25730989f4 ;;
  Linux-x86_64) file=powershell-$version-linux-x64.tar.gz want=aa82c3e9241503b52db1827e3fd7fc099da74f828ba032e9b726e50c72b4bee5 ;;
  # Git Bash. Windows on ARM runs this one too.
  MINGW* | MSYS*) file=PowerShell-$version-win-x64.zip want=62151db1d98a8b56aeb249cc8a3ce17948f1c83b4062dac8d0c4302de71cbd75 ;;
  *) echo "predictor.sh: can't build the PowerShell plugin on $(uname -sm)" >&2; exit 1 ;;
esac

dir=.zig-cache/powershell-$version
mkdir -p .zig-cache
tmp=$(mktemp -d "$PWD/.zig-cache/tmp-powershell.XXXXXX")
trap 'rm -r "$tmp"' EXIT

if [ ! -d "$dir" ]; then
  curl -fsSL --proto '=https' -o "$tmp/$file" "https://github.com/PowerShell/PowerShell/releases/download/v$version/$file"
  if command -v sha256sum >/dev/null 2>&1; then
    got=$(sha256sum "$tmp/$file")
  else
    got=$(shasum -a 256 "$tmp/$file")
  fi
  [ "${got%% *}" = "$want" ] || { echo "predictor.sh: the checksum of $file doesn't match" >&2; exit 1; }
  mkdir "$tmp/new"
  case $file in
    # The tar of Windows opens a zip. Git Bash has another tar, and that one can't.
    *.zip) "${SYSTEMROOT:-C:/Windows}/System32/tar.exe" -xf "$tmp/$file" -C "$tmp/new" ;;
    *) tar -xzf "$tmp/$file" -C "$tmp/new" && chmod +x "$tmp/new/pwsh" ;;
  esac
  # Two builds can run at the same time, and the other one can be faster.
  # Windows refuses the move while an antivirus reads the new files, so try again.
  for wait in 1 2 4 8 0; do
    mv "$tmp/new" "$dir" 2>/dev/null || [ -d "$dir" ] && break
    sleep "$wait"
  done
  [ -d "$dir" ] || { echo "predictor.sh: can't make $dir" >&2; exit 1; }
fi

# Zig can run this again with an old file still there, and PowerShell doesn't overwrite it.
rm -f "$OUT"
# Its own home, so it doesn't write into yours.
HOME=$tmp POWERSHELL_TELEMETRY_OPTOUT=1 POWERSHELL_UPDATECHECK=Off DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
  "$dir/pwsh" -NoLogo -NoProfile -NonInteractive -Command '
    $ErrorActionPreference = "Stop"
    Add-Type -LiteralPath ($env:SOURCES -split "`n") -OutputType Library `
      -OutputAssembly ([IO.Path]::GetFullPath($env:OUT)) -CompilerOptions "-optimize+"
  ' </dev/null

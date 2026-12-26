#!/bin/sh
# Build djehuty from this folder and install it for the current user.
#
#   scripts/install-local.sh              install into ~/.local/bin
#   scripts/install-local.sh --uninstall  remove it again
#   PREFIX=/some/dir scripts/install-local.sh
set -eu

cd "$(dirname "$0")/.."
PREFIX="${PREFIX:-$HOME/.local}"
BIN="$PREFIX/bin"

if [ "${1:-}" = "--uninstall" ]; then
    if [ -x "$BIN/djehuty" ]; then "$BIN/djehuty" daemon stop >/dev/null 2>&1 || true; fi
    rm -f "$BIN/djehuty" "$BIN/djehuty-apple"
    echo "Removed djehuty from $BIN."
    echo "Still there, remove by hand if you want:"
    echo "  - the djehuty lines in ~/.zshrc (bash: ~/.bashrc or ~/.bash_profile)"
    echo "  - ~/.config/djehuty and ~/.local/state/djehuty"
    echo "  - saved keys: djehuty key delete <provider> (do this before uninstall)"
    exit 0
fi

command -v zig >/dev/null 2>&1 || { echo "zig is not installed. On a Mac run: brew install zig. On Linux get it from https://ziglang.org/download/" >&2; exit 1; }

# Stop the old daemon, so the new binary is the one that runs.
if [ -x "$BIN/djehuty" ]; then "$BIN/djehuty" daemon stop >/dev/null 2>&1 || true; fi

echo "Building (about 1 minute the first time)..."
if ! zig build -Doptimize=safe --prefix "$PREFIX" 2>/dev/null; then
    # No Swift toolchain, or macOS older than 26: build without the Apple model.
    echo "The Apple model helper did not build. Installing without it."
    zig build -Doptimize=safe -Dapple-helper=false --prefix "$PREFIX"
fi

echo "Installed: $("$BIN/djehuty" version) in $BIN"

case ":$PATH:" in
    *":$BIN:"*) ;;
    *) echo "NOTE: $BIN is not on your PATH. Add this to ~/.zshrc (bash: ~/.bashrc):  export PATH=\"$BIN:\$PATH\"" ;;
esac

echo
echo "Next: run  djehuty init"

#!/bin/sh
# Install or update djehuty on macOS and Linux, then set up your shell.
#
#   curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/djehuty/main/scripts/install.sh | sh
#
# Installs into ~/.local/bin. Set PREFIX to use another folder than ~/.local.
set -eu

repo=https://github.com/husseinAbdElaziz/djehuty

fail() {
  echo "djehuty: $1" >&2
  exit 1
}

get() {
  curl -fsSL --proto '=https' "$@"
}

# In a function, so a half-downloaded script does nothing.
main() {
  bin=${PREFIX:-$HOME/.local}/bin
  programs=djehuty

  case $(uname -s) in
    Darwin)
      [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ] ||
        fail "needs macOS 26 or newer. On an older Mac you can build it from source: $repo"
      system=macos-universal
      programs="djehuty djehuty-apple"
      ;;
    Linux)
      case $(uname -m) in
        x86_64 | amd64) system=linux-x86_64 ;;
        aarch64 | arm64) system=linux-aarch64 ;;
        *) fail "unsupported CPU: $(uname -m)" ;;
      esac
      ;;
    *) fail "only macOS and Linux are supported" ;;
  esac

  command -v curl >/dev/null 2>&1 || fail "curl isn't installed"

  # This redirects to .../releases/tag/v0.1.1
  url=$(get -I -o /dev/null -w '%{url_effective}' "$repo/releases/latest") || fail "can't reach GitHub"
  version=${url##*/v}
  case $version in
    '' | *[!0-9A-Za-z.-]*) fail "can't find the latest version" ;;
  esac

  name=djehuty-$version-$system
  tmp=$(mktemp -d)
  trap 'rm -r "$tmp"' EXIT
  trap 'exit 1' HUP INT TERM

  echo "Downloading djehuty $version ($system)..."
  for file in "$name.tar.gz" "$name.tar.gz.sha256"; do
    get -o "$tmp/$file" "$repo/releases/download/v$version/$file" || fail "can't download $file"
  done

  want=$(cut -d' ' -f1 "$tmp/$name.tar.gz.sha256")
  if command -v sha256sum >/dev/null 2>&1; then
    got=$(sha256sum "$tmp/$name.tar.gz")
  else
    got=$(shasum -a 256 "$tmp/$name.tar.gz")
  fi
  [ "${got%% *}" = "$want" ] || fail "the checksum doesn't match, nothing was installed"

  tar -xzf "$tmp/$name.tar.gz" -C "$tmp"
  mkdir -p "$bin"
  for p in $programs; do
    # The old one can be running, so swap it and don't overwrite it.
    cp "$tmp/$name/$p" "$bin/.$p.new"
    mv -f "$bin/.$p.new" "$bin/$p"
  done

  installed=$("$bin/djehuty" version)
  # Stop the old daemon. The new one starts by itself.
  "$bin/djehuty" daemon stop >/dev/null 2>&1 || true
  echo "Installed: $installed in $bin"

  found=$(command -v djehuty || true)
  if [ -n "$found" ] && ! [ "$found" -ef "$bin/djehuty" ]; then
    echo "NOTE: another djehuty comes first on your PATH: $found"
  fi

  # Already set up, so this was an update.
  # If it's not on PATH, run the setup again to add it.
  if [ -n "$found" ] && grep -qs 'djehuty init' "${ZDOTDIR:-$HOME}/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"; then
    echo "Open a new terminal to use it."
  # With "curl | sh" the input is this script, so the setup reads the keyboard from /dev/tty.
  elif (: </dev/tty) 2>/dev/null; then
    echo
    "$bin/djehuty" init </dev/tty ||
      fail "installed, but not set up yet. The setup command is: $bin/djehuty init"
  else
    echo "Next: run  $bin/djehuty init"
  fi
}

main

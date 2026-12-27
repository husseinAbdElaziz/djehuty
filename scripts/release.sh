#!/bin/sh
# Build the release archives: one for macOS (Apple Silicon + Intel), two for Linux.
# Usage: scripts/release.sh <version> [part]      example: scripts/release.sh 0.1.0
# Without a part it builds everything, which needs a Mac.
# CI runs the parts on different machines: macos and linux, then formula.
# Windows is only built when you ask for it: scripts/release.sh 0.1.0 windows
# It makes these in dist/, each archive with its sha256:
#   djehuty-<version>-macos-universal.tar.gz
#   djehuty-<version>-linux-aarch64.tar.gz and -linux-x86_64.tar.gz
#   djehuty.rb, the Homebrew formula
#   djehuty-<version>-windows-aarch64.zip and -windows-x86_64.zip
set -eu

version=${1:?usage: scripts/release.sh <version> [macos|linux|formula|windows]}
part=${2:-all}
case $part in
  all|macos|linux|formula|windows) ;;
  *) echo "bad part '$part': use macos, linux, formula or windows" >&2; exit 1 ;;
esac
# The version goes into file names and the formula, so only allow safe characters.
case $version in
  *[!0-9A-Za-z.-]*) echo "bad version '$version': use letters, digits, dots and dashes" >&2; exit 1 ;;
esac
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

# Builds two targets at the same time: build_two <target> <folder> <target> <folder>
# "safe" keeps the bounds checks, because djehuty reads text from models and sockets.
build_two() {
  zig build -Doptimize=safe -Dtarget="$1" -Dversion="$version" --prefix "dist/$2" &
  first=$!
  zig build -Doptimize=safe -Dtarget="$3" -Dversion="$version" --prefix "dist/$4" &
  second=$!
  # Wait for each one by its id. A plain "wait" hides a failed build.
  failed=0
  wait "$first" || failed=1
  wait "$second" || failed=1
  [ "$failed" -eq 0 ] || { echo "a build failed" >&2; exit 1; }
}

# Only write the file name, so "shasum -c" works after a download.
checksum() {
  (cd dist && shasum -a 256 "$1" | tee "$1.sha256")
}

build_macos() {
  out=dist/djehuty-$version-macos-universal
  mkdir -p "$out"
  build_two aarch64-macos build-aarch64 x86_64-macos build-x86_64

  for bin in djehuty djehuty-apple; do
    lipo -create "dist/build-aarch64/bin/$bin" "dist/build-x86_64/bin/$bin" -output "$out/$bin"
    # Ad-hoc signature, so macOS runs it. Replace "-" with a Developer ID to notarize.
    codesign --force --sign "${CODESIGN_IDENTITY:--}" "$out/$bin"
  done
  cp README.md LICENSE "$out/"
  # The README links to these files.
  mkdir -p "$out/docs"
  cp docs/technical.md docs/icon.png "$out/docs/"

  tar -czf "$out.tar.gz" -C dist "$(basename "$out")"
  checksum "$(basename "$out").tar.gz"
}

# Linux: one static binary per architecture. No Apple helper and nothing to sign.
build_linux() {
  build_two aarch64-linux-musl build-linux-aarch64 x86_64-linux-musl build-linux-x86_64
  for arch in aarch64 x86_64; do
    linux=dist/djehuty-$version-linux-$arch
    mkdir -p "$linux/docs"
    cp "dist/build-linux-$arch/bin/djehuty" README.md LICENSE "$linux/"
    cp docs/technical.md docs/icon.png "$linux/docs/"
    tar -czf "$linux.tar.gz" -C dist "$(basename "$linux")"
    checksum "$(basename "$linux").tar.gz"
  done
}

# Windows opens a zip without extra tools.
build_windows() {
  build_two aarch64-windows build-windows-aarch64 x86_64-windows build-windows-x86_64
  for arch in aarch64 x86_64; do
    win=djehuty-$version-windows-$arch
    mkdir -p "dist/$win/docs"
    cp "dist/build-windows-$arch/bin/djehuty.exe" README.md LICENSE "dist/$win/"
    cp docs/technical.md docs/icon.png "dist/$win/docs/"
    # zip adds to an old file, so start with a new one.
    rm -f "dist/$win.zip"
    (cd dist && zip -qr "$win.zip" "$win")
    checksum "$win.zip"
  done
}

# The formula needs the checksum of each archive.
sum() {
  s=$(cut -d' ' -f1 "dist/djehuty-$version-$1.tar.gz.sha256")
  # Never ship a formula with a bad checksum.
  [ ${#s} -eq 64 ] || { echo "no checksum for $1" >&2; exit 1; }
  echo "$s"
}
make_formula() {
  # On its own line, because inside sed we would miss a failure.
  mac=$(sum macos-universal)
  arm=$(sum linux-aarch64)
  intel=$(sum linux-x86_64)
  sed -e "s/@VERSION@/$version/g" -e "s/@SHA_MACOS@/$mac/" \
    -e "s/@SHA_LINUX_AARCH64@/$arm/" -e "s/@SHA_LINUX_X86_64@/$intel/" \
    packaging/djehuty.rb > dist/djehuty.rb
}

case $part in
  macos) build_macos ;;
  linux) build_linux ;;
  formula) make_formula ;;
  windows) build_windows ;;
  all) build_macos; build_linux; make_formula ;;
esac

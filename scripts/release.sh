#!/bin/sh
# Build the release archives: one for macOS (Apple Silicon + Intel), two for Linux.
# Usage: scripts/release.sh <version>      example: scripts/release.sh 0.1.0
# Result: dist/djehuty-<version>-macos-universal.tar.gz with its sha256.
# Also dist/djehuty-<version>-linux-aarch64.tar.gz and -linux-x86_64.tar.gz, each with its sha256.
# And dist/djehuty.rb: the Homebrew formula.
set -eu

version=${1:?usage: scripts/release.sh <version>}
# The version goes into file names and into the formula. Keep odd letters out.
case $version in
  *[!0-9A-Za-z.-]*) echo "bad version '$version': use letters, digits, dots and dashes" >&2; exit 1 ;;
esac
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

out=dist/djehuty-$version-macos-universal
mkdir -p "$out"

# "safe" keeps bounds checks on. This tool reads text from models and sockets.
for arch in aarch64 x86_64; do
  zig build -Doptimize=safe -Dtarget=$arch-macos -Dversion="$version" --prefix "dist/build-$arch"
done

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
shasum -a 256 "$out.tar.gz" | tee "$out.tar.gz.sha256"

# Linux: one program for each chip. It needs no other file from the system.
# There is no Apple helper and nothing to sign.
for arch in aarch64 x86_64; do
  linux=dist/djehuty-$version-linux-$arch
  zig build -Doptimize=safe -Dtarget=$arch-linux-musl -Dversion="$version" --prefix "dist/build-linux-$arch"
  mkdir -p "$linux/docs"
  cp "dist/build-linux-$arch/bin/djehuty" README.md LICENSE "$linux/"
  cp docs/technical.md docs/icon.png "$linux/docs/"
  tar -czf "$linux.tar.gz" -C dist "$(basename "$linux")"
  shasum -a 256 "$linux.tar.gz" | tee "$linux.tar.gz.sha256"
done

# The formula needs the checksum of each archive.
sum() {
  s=$(cut -d' ' -f1 "dist/djehuty-$version-$1.tar.gz.sha256")
  # Never ship a formula with a bad checksum.
  [ ${#s} -eq 64 ] || { echo "no checksum for $1" >&2; exit 1; }
  echo "$s"
}
# Not inside the sed line: a failure there would be missed.
mac=$(sum macos-universal)
arm=$(sum linux-aarch64)
intel=$(sum linux-x86_64)
sed -e "s/@VERSION@/$version/g" -e "s/@SHA_MACOS@/$mac/" \
  -e "s/@SHA_LINUX_AARCH64@/$arm/" -e "s/@SHA_LINUX_X86_64@/$intel/" \
  packaging/djehuty.rb > dist/djehuty.rb

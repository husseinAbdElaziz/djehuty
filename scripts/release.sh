#!/bin/sh
# Build a universal (Apple Silicon + Intel) release archive.
# Usage: scripts/release.sh <version>      example: scripts/release.sh 0.1.0
# Result: dist/djehuty-<version>-macos-universal.tar.gz, its sha256,
# and dist/djehuty.rb: the Homebrew formula for that archive.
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
# The README links to this file.
mkdir -p "$out/docs"
cp docs/technical.md "$out/docs/"

tar -czf "$out.tar.gz" -C dist "$(basename "$out")"
shasum -a 256 "$out.tar.gz" | tee "$out.tar.gz.sha256"

# The formula needs the version and the checksum of this archive.
sum=$(cut -d' ' -f1 "$out.tar.gz.sha256")
sed -e "s/@VERSION@/$version/g" -e "s/@SHA256@/$sum/" packaging/djehuty.rb > dist/djehuty.rb

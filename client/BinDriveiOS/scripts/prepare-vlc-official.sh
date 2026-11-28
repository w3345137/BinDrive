#!/usr/bin/env bash
set -euo pipefail

# Official VideoLAN MobileVLCKit 3.7.3. Install only after the CocoaPods
# archive matches the SHA-256 published in VideoLAN's podspec.
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="$repo_root/Frameworks/MobileVLCKit.xcframework"
archive="$(mktemp /tmp/bindrive-vlc-official.XXXXXX.tar.xz)"
unpack="$(mktemp -d /tmp/bindrive-vlc-official.XXXXXX)"
cleanup() { rm -f "$archive"; rm -rf "$unpack"; }
trap cleanup EXIT

curl --fail --location --retry 3 --connect-timeout 20 \
  'https://download.videolan.org/pub/cocoapods/prod/MobileVLCKit-3.7.3-319ed2c0-79128878.tar.xz' \
  --output "$archive"
printf '%s  %s\n' '0d04059906962ddc9a7bd1ebaa12e1f9ae85eb2466116a97a2f46886dd27a0a9' "$archive" | shasum -a 256 -c -
tar -xf "$archive" -C "$unpack"
framework="$(find "$unpack" -type d -name MobileVLCKit.xcframework -print -quit)"
test -n "$framework" || { echo 'Official archive does not contain MobileVLCKit.xcframework' >&2; exit 1; }
test ! -e "$target" || { echo "Remove existing experimental framework before replacing: $target" >&2; exit 1; }
mv "$framework" "$target"
echo "Official MobileVLCKit 3.7.3 installed locally. Generate project-vlc.yml to build it."

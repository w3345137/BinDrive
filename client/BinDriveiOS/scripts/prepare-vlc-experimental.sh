#!/usr/bin/env bash
set -euo pipefail

# Development-only third-party mirror tagged 3.6.4. Do not use this artifact for a
# public release without replacing it with an official, audited distribution.
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
target="$repo_root/Frameworks/MobileVLCKit.xcframework"
archive="$(mktemp /tmp/bindrive-vlc.XXXXXX.zip)"
unpack="$(mktemp -d /tmp/bindrive-vlc.XXXXXX)"
cleanup() { rm -f "$archive"; rm -rf "$unpack"; }
trap cleanup EXIT

if [ -d "$target" ]; then
  echo "MobileVLCKit already present: $target"
  exit 0
fi
curl --fail --location --retry 2 --connect-timeout 15 \
  'https://github.com/rsalesas/VLCKit/releases/download/3.6.4/MobileVLCKit.xcframework.zip' \
  --output "$archive"
printf '%s  %s\n' '8c47c9c819a6a055828affa1d82e42cf19df986023470dad825e6d69d8af90d8' "$archive" | shasum -a 256 -c -
unzip -q "$archive" -d "$unpack"
mv "$unpack/MobileVLCKit.xcframework" "$target"
echo "Installed development-only VLCKit; generate project-vlc.yml to test it."

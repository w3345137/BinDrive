#!/bin/bash
# Export an existing iOS archive with App Store signing, validate the IPA, and
# optionally upload it to TestFlight. Credentials are read by altool from the
# login keychain; this script never accepts a password argument.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEAM_ID="$(awk -F': *' '/^[[:space:]]*DEVELOPMENT_TEAM:/{print $2; exit}' "${PROJECT_DIR}/project.yml")"
ARCHIVE_PATH=""
APPLE_ID="${BINDRIVE_APPLE_ID:-}"
KEYCHAIN_ITEM="${BINDRIVE_APPSTORE_KEYCHAIN_ITEM:-BinDriveAppStoreConnect}"
PROFILE_NAME="${BINDRIVE_APPSTORE_PROFILE:-BinDrive App Store 2026}"
UPLOAD=0

usage() {
  cat <<'EOF'
Usage:
  scripts/upload-testflight.sh --archive PATH --apple-id EMAIL [--upload]

Without --upload the script exports and validates the IPA only. The App Store
specific password must already be stored in the login keychain under service
BinDriveAppStoreConnect (or BINDRIVE_APPSTORE_KEYCHAIN_ITEM). The installed
App Store profile defaults to "BinDrive App Store 2026" and can be overridden
with BINDRIVE_APPSTORE_PROFILE.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive) ARCHIVE_PATH="$2"; shift 2 ;;
    --apple-id) APPLE_ID="$2"; shift 2 ;;
    --upload) UPLOAD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || {
  echo "project.yml does not contain a valid DEVELOPMENT_TEAM" >&2
  exit 1
}
[[ -n "$ARCHIVE_PATH" && -d "$ARCHIVE_PATH" ]] || {
  echo "--archive must point to an existing .xcarchive" >&2
  exit 2
}
[[ -n "$APPLE_ID" && "$APPLE_ID" == *@* ]] || {
  echo "--apple-id is required" >&2
  exit 2
}
security find-generic-password -a "$APPLE_ID" -s "$KEYCHAIN_ITEM" >/dev/null || {
  echo "Missing App Store specific password in keychain item: $KEYCHAIN_ITEM" >&2
  exit 1
}
security find-identity -v -p codesigning | grep 'Apple Distribution:' >/dev/null || {
  echo "Missing Apple Distribution signing identity. Create it once in Xcode > Settings > Apple Accounts > Manage Certificates." >&2
  exit 1
}

ARCHIVE_INFO="${ARCHIVE_PATH}/Info.plist"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleIdentifier' "$ARCHIVE_INFO")"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleShortVersionString' "$ARCHIVE_INFO")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :ApplicationProperties:CFBundleVersion' "$ARCHIVE_INFO")"
[[ "$BUNDLE_ID" == "com.workbuddy.bindrive.ios" ]] || {
  echo "Unexpected archive bundle identifier: $BUNDLE_ID" >&2
  exit 1
}
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid archive build: $BUILD" >&2; exit 1; }

WORK_ROOT="${PROJECT_DIR}/../work/testflight-${VERSION}-${BUILD}"
EXPORT_PATH="${WORK_ROOT}/export"
EXPORT_OPTIONS="${WORK_ROOT}/ExportOptions.plist"
mkdir -p "$WORK_ROOT"
cat > "$EXPORT_OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>export</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>provisioningProfiles</key>
  <dict>
    <key>${BUNDLE_ID}</key><string>${PROFILE_NAME}</string>
  </dict>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$EXPORT_OPTIONS" >/dev/null
rm -rf "$EXPORT_PATH"

echo "==> Exporting ${BUNDLE_ID} ${VERSION} (${BUILD}) for App Store Connect"
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS"

IPA_PATH="$(find "$EXPORT_PATH" -maxdepth 1 -type f -name '*.ipa' -print -quit)"
[[ -n "$IPA_PATH" ]] || { echo "Export completed without an IPA" >&2; exit 1; }

echo "==> Validating IPA with App Store Connect"
xcrun altool --validate-app -f "$IPA_PATH" -t ios \
  -u "$APPLE_ID" -p "@keychain:${KEYCHAIN_ITEM}"

if [[ "$UPLOAD" -eq 0 ]]; then
  echo "Validated: $IPA_PATH"
  echo "Run again with --upload to submit this build to TestFlight."
  exit 0
fi

echo "==> Uploading ${VERSION} (${BUILD}) to TestFlight"
xcrun altool --upload-app -f "$IPA_PATH" -t ios \
  -u "$APPLE_ID" -p "@keychain:${KEYCHAIN_ITEM}"
echo "Submitted to App Store Connect. Processing continues on Apple's servers."

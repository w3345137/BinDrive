#!/bin/bash
# 官网直营版打包流水线：archive → Developer ID 导出 → DMG → 公证 → 装订
# → Sparkle EdDSA 签名 → appcast item。Developer 账号/证书就位后一条命令出包。
#
# 前置条件（一次性）：
#   1. Xcode 登录付费 Developer 账号，自动管理签名可下载 Developer ID profile
#   2. xcrun notarytool store-credentials "$BINDRIVE_NOTARY_PROFILE" \
#        --apple-id <AppleID> --team-id <actual Team ID> --password <app-specific-password>
#   3. Sparkle EdDSA 私钥已在登录钥匙串（tools/sparkle/generate_keys 已做）
#
# 用法：
#   scripts/package-release.sh --version 0.2.0 --build 500 [--skip-notarize]
#   --skip-notarize 仍需 Developer ID 证书，仅生成隔离的本地验收包，
#   不产生可发布的 appcast 条目。
# 输出（client/work/dist/）：
#   BinDrive-0.2.0-500.dmg    公证并装订的安装镜像
#   appcast-item.xml          追加到官网 appcast.xml 的 <item> 片段
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_ROOT="${PROJECT_DIR}/../work/dist"
TEAM_ID="$(awk -F': *' '/^[[:space:]]*DEVELOPMENT_TEAM:/{print $2; exit}' "${PROJECT_DIR}/project.yml")"
[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || { echo "project.yml 缺少有效的 DEVELOPMENT_TEAM" >&2; exit 1; }
NOTARY_PROFILE="${BINDRIVE_NOTARY_PROFILE:-BinDriveNotary}"
FEED_URL_BASE="${BINDRIVE_FEED_URL_BASE:-https://github.com/w3345137/BinDrive}"
SKIP_NOTARIZE=0
VERSION=""
BUILD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --build) BUILD="$2"; shift 2 ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done
[[ -n "$VERSION" && -n "$BUILD" ]] || { echo "必须指定 --version 与 --build" >&2; exit 2; }
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] || {
  echo "版本号必须形如 0.1.0" >&2; exit 2;
}
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { echo "构建号必须为正整数" >&2; exit 2; }

DIST_DIR="$DIST_ROOT"
DMG_NAME="$(python3 "${PROJECT_DIR}/scripts/release-artifact.py" filename "${VERSION}" "${BUILD}" "$SKIP_NOTARIZE")"
if [[ "$SKIP_NOTARIZE" -eq 1 ]]; then
  DIST_DIR="$DIST_ROOT/local-test-${VERSION}-${BUILD}"
fi
# Unsigned archives/export copies must not compete with the installed app's
# containing-bundle record in LaunchServices/File Provider discovery.
BUNDLE_WORK_DIR="${DIST_DIR}/.bundles.noindex"
ARCHIVE_PATH="${BUNDLE_WORK_DIR}/BinDrive-${VERSION}.xcarchive"
EXPORT_PATH="${BUNDLE_WORK_DIR}/export-${VERSION}"
DMG_PATH="${DIST_DIR}/${DMG_NAME}"
EXPORT_OPTIONS="${DIST_DIR}/ExportOptions.plist"
LIVE_FEED=""
repair_build_registrations() {
  python3 "${PROJECT_DIR}/scripts/retire-build-registrations.py" \
    --root "$BUNDLE_WORK_DIR" --version "$VERSION" --team "$TEAM_ID"
}
finish_package() {
  local status=$?
  [[ -z "$LIVE_FEED" ]] || rm -f "$LIVE_FEED"
  if ! repair_build_registrations; then
    rm -f "${DIST_DIR}/appcast-item.xml"
    [[ "$status" -ne 0 ]] || status=1
  fi
  exit "$status"
}
trap finish_package EXIT

# Published URLs are immutable. Check before an archive can replace the old DMG.
python3 "${PROJECT_DIR}/scripts/release-artifact.py" check \
  "${PROJECT_DIR}/../../site/appcast.xml" "${DMG_PATH}" "${VERSION}" "${BUILD}"

# A failed retry, including failed preflight, must not leave an older item
# looking like this run's output. Keep the directory absent when no cert exists.
if [[ -d "$DIST_DIR" ]]; then
  rm -f "${DIST_DIR}/appcast-item.xml"
fi
if ! security find-identity -v -p codesigning | grep "Developer ID Application" >/dev/null; then
  echo "未找到 Developer ID Application 证书；导出和 --skip-notarize 本地验收都需要该证书" >&2
  exit 1
fi
SOURCE_ED_KEY="$(awk -F '"' '/^[[:space:]]*SUPublicEDKey:/{print $2; exit}' "${PROJECT_DIR}/project.yml")"
KEYCHAIN_ED_KEY="$("${PROJECT_DIR}/tools/sparkle/generate_keys" -p)"
[[ -n "$SOURCE_ED_KEY" && "$SOURCE_ED_KEY" == "$KEYCHAIN_ED_KEY" ]] || {
  echo "Sparkle 钥匙串私钥与 project.yml 公钥不匹配；拒绝制作无法验签的更新" >&2
  exit 1
}
if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  # The deployed feed can be ahead of this checkout. Never reuse its build or URL.
  LIVE_FEED="$(mktemp "${TMPDIR:-/tmp}/bindrive-appcast.XXXXXX")"
  curl --proto '=https' --fail --silent --show-error --max-time 15 \
    "${FEED_URL_BASE}/appcast.xml" -o "$LIVE_FEED"
  python3 "${PROJECT_DIR}/scripts/release-artifact.py" check \
    "$LIVE_FEED" "$DMG_PATH" "$VERSION" "$BUILD"
  REMOTE_STATUS="$(curl --proto '=https' --silent --show-error --max-time 15 \
    --head --output /dev/null --write-out '%{http_code}' \
    "${FEED_URL_BASE}/releases/${DMG_NAME}")"
  [[ "$REMOTE_STATUS" == "404" ]] || {
    echo "远端镜像路径不可复用或状态不明：${DMG_NAME}（HTTP ${REMOTE_STATUS}）" >&2
    exit 1
  }
fi
python3 "${PROJECT_DIR}/scripts/generate-third-party-notices.py" check
mkdir -p "${DIST_DIR}"
mkdir -p "${BUNDLE_WORK_DIR}"
SOURCE_MANIFEST="${DIST_DIR}/source-inputs.json"
python3 "${PROJECT_DIR}/scripts/release-provenance.py" snapshot-inputs \
  --project "${PROJECT_DIR}" --output "${SOURCE_MANIFEST}"

echo "==> 从 project.yml 生成当前 Xcode 工程"
(
  cd "${PROJECT_DIR}"
  xcodegen generate --spec project.yml
)

echo "==> 1/6 archive（build ${BUILD}）"
xcodebuild archive \
  -project "${PROJECT_DIR}/BinDrive.xcodeproj" \
  -scheme BinDrive \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath "${BUNDLE_WORK_DIR}/DerivedData" \
  -archivePath "${ARCHIVE_PATH}" \
  CURRENT_PROJECT_VERSION="${BUILD}" \
  MARKETING_VERSION="${VERSION}" \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  -allowProvisioningUpdates \
  | tee "${DIST_DIR}/archive-${BUILD}.log" | tail -2
repair_build_registrations
python3 "${PROJECT_DIR}/scripts/release-provenance.py" verify-inputs \
  --project "${PROJECT_DIR}" --output "${SOURCE_MANIFEST}"

echo "==> 2/6 导出 Developer ID 签名包"
cat > "${EXPORT_OPTIONS}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>destination</key><string>export</string>
</dict>
</plist>
PLIST
rm -rf "${EXPORT_PATH}"
xcodebuild -exportArchive \
  -archivePath "${ARCHIVE_PATH}" \
  -exportPath "${EXPORT_PATH}" \
  -exportOptionsPlist "${EXPORT_OPTIONS}" \
  -allowProvisioningUpdates \
  | tail -2
APP_PATH="${EXPORT_PATH}/BinDrive.app"
[[ -d "${APP_PATH}" ]] || { echo "导出失败：${APP_PATH} 不存在" >&2; exit 1; }
EXPORTED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${APP_PATH}/Contents/Info.plist")"
EXPORTED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_PATH}/Contents/Info.plist")"
EXPORTED_ED_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "${APP_PATH}/Contents/Info.plist")"
[[ "$EXPORTED_BUILD" == "$BUILD" && "$EXPORTED_VERSION" == "$VERSION" ]] || {
  echo "导出包版本不符：请求 ${VERSION} (${BUILD})，实际 ${EXPORTED_VERSION} (${EXPORTED_BUILD})" >&2
  exit 1
}
[[ "$EXPORTED_ED_KEY" == "$KEYCHAIN_ED_KEY" ]] || {
  echo "导出 App 的 Sparkle 公钥与钥匙串不匹配" >&2
  exit 1
}
codesign --verify --deep --strict "${APP_PATH}"
EXPORTED_TEAM="$(codesign -dvv "${APP_PATH}" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
[[ "$EXPORTED_TEAM" == "$TEAM_ID" ]] || { echo "导出包 Team ID 不符" >&2; exit 1; }
codesign -dvv "${APP_PATH}" 2>&1 | grep 'Authority=Developer ID Application:' >/dev/null || {
  echo "导出包不是 Developer ID Application 签名" >&2; exit 1;
}
python3 "${PROJECT_DIR}/scripts/verify-release-identity.py" "${APP_PATH}" "${PROJECT_DIR}" "${TEAM_ID}"
python3 "${PROJECT_DIR}/scripts/verify-notarization-code.py" "${APP_PATH}" "${TEAM_ID}"
python3 "${PROJECT_DIR}/scripts/verify-public-artifact.py" "${APP_PATH}"
python3 "${PROJECT_DIR}/scripts/release-provenance.py" verify-inputs \
  --project "${PROJECT_DIR}" --output "${SOURCE_MANIFEST}"
python3 "${PROJECT_DIR}/scripts/generate-third-party-notices.py" check \
  --helper "${APP_PATH}/Contents/Helpers/bindrive-tsnet"
cmp -s "${PROJECT_DIR}/Resources/ThirdPartyNotices.txt" \
  "${APP_PATH}/Contents/Resources/ThirdPartyNotices.txt" || {
  echo "导出 App 内缺少或更改了第三方许可说明" >&2
  exit 1
}

# Every executable slice is required for the single public Intel/Apple Silicon DMG.
for executable in "${APP_PATH}/Contents/MacOS/BinDrive" \
  "${APP_PATH}/Contents/Helpers/bindrive-tsnet" \
  "${APP_PATH}/Contents/PlugIns/BinDriveFileProvider.appex/Contents/MacOS/BinDriveFileProvider"; do
  lipo "$executable" -verify_arch arm64 x86_64
done
if [[ ${SKIP_NOTARIZE} -eq 0 ]]; then
  # Staple the App as well as the DMG so offline installation retains its ticket.
  APP_ZIP="${DIST_DIR}/BinDrive-${BUILD}-notary.zip"
  ditto -c -k --sequesterRsrc --keepParent "${APP_PATH}" "$APP_ZIP"
  xcrun notarytool submit "$APP_ZIP" --keychain-profile "${NOTARY_PROFILE}" --wait --output-format json > "${DIST_DIR}/app-notary-${BUILD}.json"
  jq -e '.status == "Accepted"' "${DIST_DIR}/app-notary-${BUILD}.json" >/dev/null
  xcrun stapler staple "${APP_PATH}"
  xcrun stapler validate "${APP_PATH}"
fi

echo "==> 3/6 制作 DMG"
STAGING="${DIST_DIR}/dmg-staging"
rm -rf "${STAGING}" && mkdir -p "${STAGING}"
ditto "${APP_PATH}" "${STAGING}/BinDrive.app"
ditto "${PROJECT_DIR}/Resources/ThirdPartyNotices.txt" "${STAGING}/Third-Party-Notices.txt"
ditto "${PROJECT_DIR}/Resources/License.txt" "${STAGING}/License.txt"
ln -s /Applications "${STAGING}/Applications"
hdiutil create -volname "BinDrive" -srcfolder "${STAGING}" -format UDZO "${DMG_PATH}" >/dev/null
rm -rf "${STAGING}"
codesign --force --sign "Developer ID Application" "${DMG_PATH}"
codesign --verify --strict "${DMG_PATH}"
DMG_TEAM="$(codesign -dvv "${DMG_PATH}" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
[[ "$DMG_TEAM" == "$TEAM_ID" ]] || { echo "DMG 签名 Team ID 不符" >&2; exit 1; }

if [[ ${SKIP_NOTARIZE} -eq 0 ]]; then
  echo "==> 4/6 公证（notarytool，profile=${NOTARY_PROFILE}）"
  NOTARY_RESULT="$(xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait --output-format json)"
  printf '%s\n' "$NOTARY_RESULT"
  if ! jq -e '.status == "Accepted"' >/dev/null <<< "$NOTARY_RESULT"; then
    echo "公证未通过，拒绝生成更新条目" >&2
    exit 1
  fi
  echo "==> 5/6 装订公证票据"
  xcrun stapler staple "${DMG_PATH}"
  xcrun stapler validate "${DMG_PATH}"
else
  echo "==> 4/6 跳过公证（--skip-notarize）"
  echo "==> 5/6 跳过装订"
  echo "本地验收包：${DMG_PATH}（未公证，不生成 appcast 条目，禁止对外分发）"
  exit 0
fi

echo "==> 6/6 Sparkle 签名 + appcast item"
ED_SIGNATURE="$("${PROJECT_DIR}/tools/sparkle/sign_update" "${DMG_PATH}" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
[[ -n "${ED_SIGNATURE}" ]] || { echo "sign_update 未输出签名" >&2; exit 1; }
[[ "$("${PROJECT_DIR}/tools/sparkle/generate_keys" -p)" == "$EXPORTED_ED_KEY" ]] || {
  echo "Sparkle 钥匙串密钥在制包期间变化；拒绝生成更新条目" >&2
  exit 1
}
"${PROJECT_DIR}/tools/sparkle/sign_update" --verify "${DMG_PATH}" "${ED_SIGNATURE}" >/dev/null
python3 "${PROJECT_DIR}/scripts/release-provenance.py" verify-inputs \
  --project "${PROJECT_DIR}" --output "${SOURCE_MANIFEST}"
DMG_SIZE="$(stat -f%z "${DMG_PATH}")"
PUB_DATE="$(date -R)"
python3 "${PROJECT_DIR}/scripts/release-artifact.py" item \
  "${DIST_DIR}/appcast-item.xml" "${VERSION}" "${BUILD}" "${PUB_DATE}" \
  "${FEED_URL_BASE}" "${DMG_SIZE}" "${ED_SIGNATURE}"
DMG_SHA256="$(shasum -a 256 "${DMG_PATH}" | awk '{print $1}')"
SOURCE_SHA256="$(shasum -a 256 "${SOURCE_MANIFEST}" | awk '{print $1}')"
NOTARY_ID="$(jq -r '.id' <<< "$NOTARY_RESULT")"
jq -n --arg version "$VERSION" --arg build "$BUILD" \
  --arg dmgName "$DMG_NAME" --arg dmgSHA256 "$DMG_SHA256" \
  --arg sourceInputsSHA256 "$SOURCE_SHA256" --arg notarySubmissionID "$NOTARY_ID" \
  '{schema:1,version:$version,build:$build,dmgName:$dmgName,dmgSHA256:$dmgSHA256,sourceInputsSHA256:$sourceInputsSHA256,notarySubmissionID:$notarySubmissionID}' \
  > "${DIST_DIR}/release-receipt.json"

echo ""
echo "完成："
echo "  DMG          ${DMG_PATH}"
echo "  appcast item ${DIST_DIR}/appcast-item.xml（追加到官网 appcast.xml 的 <channel> 内）"
echo "  上传         DMG 传到 ${FEED_URL_BASE}/releases/ 后更新才对用户可见"

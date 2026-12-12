#!/bin/bash
# 本机更新：构建、状态快照、同卷交换应用包，再从系统读取 Finder 根目录。
#
# 用法：
#   scripts/update-local.sh --build 960            # 默认快速通道：arm64 + Developer ID，不打包 DMG
#   scripts/update-local.sh --build 960 --build-only # 仅准备签名候选，稍后用 --skip-build 安装
#   scripts/update-local.sh --build 960 --package  # 需要分发时走完整打包（DMG，双架构）
#
# 与旧流程的差别：
#   * 本机替换不再做 DMG/公证/Sparkle 条目，只保留 Developer ID 签名；
#   * 继承已有同步偏好，--keep-paused 可显式暂停；
#   * 快照保留数据库、偏好和组网状态，既有上传正文留在原位；
#   * 交换后的原版本在验证完成前保留于替换工作目录或指定的回退包。
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALLED="/Applications/BinDrive.app"
VERSION="0.1.0"
BUILD=""
PACKAGE_MODE=0
SKIP_BUILD=0
SIGNED_CANDIDATE=""
BUILD_ONLY=0
KEEP_ROLLBACK_BUILD=""
CLOUD_ROOT="${BINDRIVE_SYNC_ROOT:-$HOME/Library/CloudStorage/BinDrive-BinDrive}"
WORK="$(cd "$PROJECT_DIR/../.." && pwd)/work"
FAST_ROOT="$WORK/local-update"
TEAM_ID="$(awk -F': *' '/^[[:space:]]*DEVELOPMENT_TEAM:/{print $2; exit}' "$PROJECT_DIR/project.yml")"

GROUP="$TEAM_ID.com.workbuddy.bindrive.shared"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build) BUILD="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --package) PACKAGE_MODE=1; shift ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --candidate) SIGNED_CANDIDATE="$2"; SKIP_BUILD=1; shift 2 ;;
    --build-only) BUILD_ONLY=1; shift ;;
    --keep-rollback-build) KEEP_ROLLBACK_BUILD="$2"; shift 2 ;;
    --keep-paused) KEEP_PAUSED=1; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { echo "必须指定 --build N" >&2; exit 2; }
[[ -d "$INSTALLED" ]] || { echo "未找到 $INSTALLED" >&2; exit 1; }

current_build() { /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$1/Contents/Info.plist" 2>/dev/null; }
BACKUP=""
RESTART_OLD=0
on_exit() {
  local status=$?
  if [[ "$status" != 0 ]]; then
    if [[ "$RESTART_OLD" == 1 && "$(current_build "$INSTALLED")" == "$OLD_BUILD" ]]; then
      open -g "$INSTALLED" || echo "原版本未能自动重新启动" >&2
    fi
    echo "更新未完成，保留旧版本。快照目录 ${BACKUP:-未生成}，恢复前请核验完整性。" >&2
  fi
}
trap on_exit EXIT

echo "== 1/5 版本检查"
OLD_BUILD="$(current_build "$INSTALLED")"
echo "当前 $OLD_BUILD → 目标 $BUILD"
[[ "$OLD_BUILD" == "$BUILD" ]] && { echo "已经是 $BUILD，无需更新"; exit 0; }

echo "== 2/5 构建 $BUILD"
mkdir -p "$FAST_ROOT"
if [[ "$SKIP_BUILD" -eq 1 ]]; then
  CANDIDATE="${SIGNED_CANDIDATE:-$FAST_ROOT/export-candidate/BinDrive.app}"
  [[ -d "$CANDIDATE" ]] || { echo "没有可复用的 $CANDIDATE" >&2; exit 5; }
elif [[ "$PACKAGE_MODE" -eq 1 ]]; then
  "$PROJECT_DIR/scripts/package-release.sh" --version "$VERSION" --build "$BUILD" --skip-notarize \
    > "$WORK/package-$BUILD-local.log" 2>&1 || { echo "打包失败，见 $WORK/package-$BUILD-local.log" >&2; exit 5; }
  DMG="$WORK/dist/local-test-$VERSION-$BUILD/BinDrive-$VERSION-$BUILD-UNNOTARIZED.dmg"
  [[ -f "$DMG" ]] || { echo "未找到 $DMG" >&2; exit 5; }
  MNT="$(hdiutil attach -nobrowse -readonly "$DMG" | grep -o '/Volumes/.*' | head -1)"
  CANDIDATE="$FAST_ROOT/dmg-candidate.app"
  rm -rf "$CANDIDATE"
  ditto "$MNT/BinDrive.app" "$CANDIDATE"
  hdiutil detach "$MNT" >/dev/null 2>&1 || true
else
  # Local-only path: arm64 archive + Developer ID export, no DMG, no notarize.
  # Signing stays Developer ID so TCC and the File Provider registration keep
  # seeing the same code requirement as the installed build.
  ARCHIVE="$FAST_ROOT/Candidate.xcarchive"
  EXPORT="$FAST_ROOT/export-candidate"
  rm -rf "$ARCHIVE" "$EXPORT"
  xcodebuild archive -jobs 2 -project "$PROJECT_DIR/BinDrive.xcodeproj" -scheme BinDrive \
    -configuration Release -destination 'platform=macOS' \
    -derivedDataPath "$FAST_ROOT/DerivedData.noindex" -archivePath "$ARCHIVE" \
    CURRENT_PROJECT_VERSION="$BUILD" MARKETING_VERSION="$VERSION" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES -allowProvisioningUpdates \
    > "$FAST_ROOT/archive-$BUILD.log" 2>&1 || { echo "archive 失败，见 $FAST_ROOT/archive-$BUILD.log" >&2; exit 5; }
  cat > "$FAST_ROOT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>destination</key><string>export</string>
</dict></plist>
PLIST
  exported=0
  for attempt in 1 2 3; do
    [[ -d "$ARCHIVE" && -f "$FAST_ROOT/ExportOptions.plist" ]] || {
      echo "构建目录或归档在导出前已不存在，停止；请先暂停外部清理：$FAST_ROOT" >&2
      exit 5
    }
    rm -rf "$EXPORT"
    if xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
      -exportOptionsPlist "$FAST_ROOT/ExportOptions.plist" -allowProvisioningUpdates \
      > "$FAST_ROOT/export-$BUILD.log" 2>&1; then exported=1; break; fi
    echo "导出第 $attempt 次失败，详见 $FAST_ROOT/export-$BUILD.log；准备重试"
    sleep 15
  done
  [[ "$exported" -eq 1 ]] || { echo "导出失败，见 $FAST_ROOT/export-$BUILD.log" >&2; exit 5; }
  CANDIDATE="$EXPORT/BinDrive.app"
  [[ -d "$CANDIDATE" ]] || { echo "导出缺少 $CANDIDATE" >&2; exit 5; }
fi

echo "== 3/5 校验候选 App"
codesign --verify --deep --strict "$CANDIDATE" || { echo "候选签名校验失败" >&2; exit 6; }
CAND_BUILD="$(current_build "$CANDIDATE")"
[[ "$CAND_BUILD" == "$BUILD" ]] || { echo "候选 build 为 $CAND_BUILD，与请求不符" >&2; exit 6; }
CAND_SIG="$(codesign -dv --verbose=2 "$CANDIDATE" 2>&1 || true)"
case "$CAND_SIG" in
  *"Developer ID Application"*) ;;
  *) echo "候选不是 Developer ID 签名，拒绝替换" >&2; exit 6 ;;
esac
codesign --verify -R="anchor apple generic and identifier \"com.workbuddy.bindrive\" and certificate leaf[subject.OU] = \"$TEAM_ID\"" "$CANDIDATE" || exit 6
# Archive is reproducible and the signed export was verified above.
# Keep a single export and reusable compiler cache, never an archive per build.
if [[ -z "$SIGNED_CANDIDATE" ]]; then rm -rf "$FAST_ROOT/Candidate.xcarchive"; fi
if [[ "$BUILD_ONLY" -eq 1 ]]; then
  echo "仅构建完成：${CANDIDATE}；未暂停或替换运行中的应用"
  exit 0
fi
# Only the canonical bundle should be visible to LaunchServices during replacement.
if [[ -n "$KEEP_ROLLBACK_BUILD" && "$KEEP_ROLLBACK_BUILD" != "$OLD_BUILD" ]]; then
  [[ "$(current_build "/Applications/BinDrive-$KEEP_ROLLBACK_BUILD.retired.app")" == "$KEEP_ROLLBACK_BUILD" ]] || {
    echo "指定回退版本不存在" >&2; exit 6
  }
fi
DOMAIN_MOUNTED=0
[[ ! -d "$CLOUD_ROOT" ]] || DOMAIN_MOUNTED=1
STAGING_DIR="$(mktemp -d /Applications/.bindrive-update.XXXXXXXX)"
STAGE="$STAGING_DIR/bundle"
echo "替换工作目录：$STAGING_DIR"
ditto "$CANDIDATE" "$STAGE"

echo "== 4/5 退出、快照、替换"
# 在正式路径暴露新包前完成状态快照。
# Match actual bundle processes. The receiver also passes the app path as
# an argument and must retain its checkpoint loop during a local update.
MAIN_PROCS='^/Applications/BinDrive[.]app/Contents/(MacOS/BinDrive([[:space:]]|$)|Helpers/)'
if pgrep -f '^/Applications/BinDrive[.]app/Contents/MacOS/BinDrive$' >/dev/null; then RESTART_OLD=1; fi
pkill -TERM -f '^/Applications/BinDrive[.]app/Contents/MacOS/BinDrive$' >/dev/null 2>&1 || true
for _ in $(seq 1 60); do
  pgrep -f "$MAIN_PROCS" >/dev/null 2>&1 || break
  sleep 1
done
if pgrep -f "$MAIN_PROCS" >/dev/null 2>&1; then
  # A long reconcile can outlast a polite quit; ask again before giving up.
  pkill -TERM -f "$MAIN_PROCS" >/dev/null 2>&1 || true
  for _ in $(seq 1 20); do
    pgrep -f "$MAIN_PROCS" >/dev/null 2>&1 || break
    sleep 1
  done
fi
if pgrep -f "$MAIN_PROCS" >/dev/null 2>&1; then
  echo "App 未退出干净，拒绝替换" >&2; exit 6
fi
BACKUP="$WORK/local-upgrade-$BUILD-$(date +%Y%m%d-%H%M%S)"
# 只快照回退真正需要的部分：数据库、偏好、Tailscale 状态、旧 App。
# 已捕获的待上传正文留在原位，替换 App 不会改动它们。
python3 "$PROJECT_DIR/scripts/prepare-update-snapshot.py" \
  --installed "$INSTALLED" --output "$BACKUP" --skip-app --managed-retention
# The old build stays recoverable at STAGE until the replacement is ready.
pkill -TERM -f '^/Applications/BinDrive[.]app/Contents/PlugIns/BinDriveFileProvider[.]appex/Contents/MacOS/' >/dev/null 2>&1 || true
python3 - "$STAGE" "$INSTALLED" <<'SWAP'
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
if libc.renamex_np(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), 2) != 0:  # RENAME_SWAP
    raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
SWAP
RESTART_OLD=0
RETIRED="/Applications/BinDrive-$OLD_BUILD.retired.app"
if [[ -z "$KEEP_ROLLBACK_BUILD" || "$KEEP_ROLLBACK_BUILD" == "$OLD_BUILD" ]]; then
  if [[ ! -e "$RETIRED" ]]; then mv "$STAGE" "$RETIRED"; fi
fi
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALLED"
PROVIDER="$INSTALLED/Contents/PlugIns/BinDriveFileProvider.appex"
PROVIDER_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PROVIDER/Contents/Info.plist")"
if [[ "${KEEP_PAUSED:-0}" == 1 ]]; then
  defaults write "$GROUP" nas-sync-paused-v1 -bool true
fi
open -g "$INSTALLED"

echo "== 5/5 验证应用和 Finder"
for _ in $(seq 1 40); do
  NEW_BUILD="$("$INSTALLED/Contents/MacOS/BinDrive" --agent-status 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["app"]["build"])' 2>/dev/null || true)"
  [[ "$NEW_BUILD" == "$BUILD" ]] && break
  sleep 1
done
[[ "$NEW_BUILD" == "$BUILD" ]] || { echo "新版本未就绪（读到 ${NEW_BUILD:-空}）" >&2; exit 7; }
# Wait read-only. Re-registering on every poll tears down an active domain.
python3 - "$PROVIDER_ID" "$PROVIDER" "$CLOUD_ROOT" "$DOMAIN_MOUNTED" <<'READY'
import subprocess, sys, time
identifier, provider, root, mounted = sys.argv[1:]
deadline = time.monotonic() + 40
while time.monotonic() < deadline:
    try:
        plugins = subprocess.check_output(["pluginkit", "-m", "-v", "-i", identifier], timeout=3)
        if provider.encode() in plugins:
            if mounted == "0":
                break
            result = subprocess.run(["fileproviderctl", "evaluate", root], capture_output=True, timeout=4)
            if result.returncode == 0 and b"itemIdentifier = NSFileProviderRootContainerItemIdentifier;" in result.stdout + result.stderr:
                break
    except (subprocess.TimeoutExpired, subprocess.CalledProcessError):
        pass
    time.sleep(0.5)
else:
    sys.exit("Finder 扩展或已挂载根目录还未就绪，旧版本已保留")
READY
if [[ -e "$STAGE" && "$(current_build "$STAGE")" == "$OLD_BUILD" ]]; then rm -rf "$STAGE"; fi
rmdir "$STAGING_DIR"
# Retire only obsolete app bundles automatically, even when keeping sync
# paused. Historical snapshots can contain user bodies and require a separate
# content audit; an upgrade must never prune them by directory name alone.
if [[ -n "$KEEP_ROLLBACK_BUILD" ]]; then
  "$PROJECT_DIR/scripts/prune-workspace.sh" --force --rollbacks-only --keep-rollback-build "$KEEP_ROLLBACK_BUILD" >/dev/null || true
else
  "$PROJECT_DIR/scripts/prune-workspace.sh" --force --rollbacks-only --keep-rollbacks 1 >/dev/null || true
fi

snapshot_args=(--root "$WORK" --keep "$BACKUP")
if [[ -n "$KEEP_ROLLBACK_BUILD" ]]; then snapshot_args+=(--keep-source-build "$KEEP_ROLLBACK_BUILD"); fi
python3 "$PROJECT_DIR/scripts/prune-managed-update-snapshots.py" "${snapshot_args[@]}"
echo "完成：$OLD_BUILD → $NEW_BUILD"
echo "  快照：$BACKUP"
echo "  回退包：/Applications/BinDrive-${KEEP_ROLLBACK_BUILD:-$OLD_BUILD}.retired.app"

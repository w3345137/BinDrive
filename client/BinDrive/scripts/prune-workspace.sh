#!/bin/bash
# 清理排查过程中产生的过程资料，避免几十 GB 的历史备份反复堆积。
#
# 仅删除可重建的构建归档及过期回退程序。任何恢复目录、数据库和
# 旧备份都不能只凭目录名判为可删除。受管快照使用独立的清单校验。
# 默认预览，--force 执行。保留至少一份回退程序。
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(cd "$PROJECT_DIR/../.." && pwd)/work"
FAST_ROOT="$WORK/local-update"
FORCE=0
KEEP_ARCHIVES=1
KEEP_ROLLBACKS=1
ROLLBACKS_ONLY=0
KEEP_ROLLBACK_BUILD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --rollbacks-only) ROLLBACKS_ONLY=1; shift ;;
    --keep-snapshots) echo "保留所有状态快照" >&2; shift 2 ;;
    --keep-archives) KEEP_ARCHIVES="$2"; shift 2 ;;
    --keep-rollback-build) KEEP_ROLLBACK_BUILD="$2"; shift 2 ;;
    --keep-rollbacks) KEEP_ROLLBACKS="$2"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

[[ "$KEEP_ROLLBACKS" =~ ^[1-9][0-9]*$ && "$KEEP_ARCHIVES" =~ ^[1-9][0-9]*$ ]] || exit 2
if [[ -n "$KEEP_ROLLBACK_BUILD" ]]; then
  [[ "$KEEP_ROLLBACK_BUILD" =~ ^[1-9][0-9]*$ ]] || exit 2
  KEEP_ROLLBACK_PATH="/Applications/BinDrive-${KEEP_ROLLBACK_BUILD}.retired.app"
  [[ -d "$KEEP_ROLLBACK_PATH" && ! -L "$KEEP_ROLLBACK_PATH" ]] || { echo "指定的已验证回退不存在，停止清理" >&2; exit 2; }
  [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$KEEP_ROLLBACK_PATH/Contents/Info.plist")" == "$KEEP_ROLLBACK_BUILD" ]] || exit 2
  codesign --verify --deep --strict "$KEEP_ROLLBACK_PATH" || exit 2
fi
removed=0
freed=0

remove() {
  local target="$1"
  [[ -d "$target" && ! -L "$target" ]] || return 0
  local size
  size=$(du -sk "$target" 2>/dev/null | awk '{print $1}')
  freed=$((freed + ${size:-0}))
  removed=$((removed + 1))
  if [[ "$FORCE" -eq 1 ]]; then
    rm -rf -- "$target"
    echo "已删除 $target"
  else
    echo "将删除 $target"
  fi
}

if [[ "$ROLLBACKS_ONLY" != 1 ]]; then
i=0
while IFS= read -r d; do
  [ -z "$d" ] && continue
  i=$((i + 1))
  if [[ "$i" -gt "$KEEP_ARCHIVES" && -f "$d/Products/Applications/BinDrive.app/Contents/Info.plist" ]]; then remove "$d"; fi
done <<< "$(ls -td "$FAST_ROOT"/*.xcarchive 2>/dev/null)"

fi

# 5) 超出保留份数的回退 App
i=0
while IFS= read -r d; do
  [ -z "$d" ] && continue
  [[ "$d" =~ ^/Applications/BinDrive-[0-9]+[.]retired[.]app$ && ! -L "$d" ]] || continue
  [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$d/Contents/Info.plist" 2>/dev/null)" == com.workbuddy.bindrive ]] || continue
  codesign --verify --deep --strict "$d" 2>/dev/null || continue
  i=$((i + 1))
  if [[ -n "$KEEP_ROLLBACK_BUILD" && "$d" == "$KEEP_ROLLBACK_PATH" ]]; then continue; fi
  if [[ -n "$KEEP_ROLLBACK_BUILD" ]] || [ "$i" -gt "$KEEP_ROLLBACKS" ]; then
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$d/Contents/Info.plist" 2>/dev/null || true)
    [ "$bundle_id" = 'com.workbuddy.bindrive' ] || continue
    if ps -axo comm= | grep -Fq "$d/Contents/"; then continue; fi
    remove "$d"
  fi
done <<< "$(ls -td /Applications/BinDrive-*.retired.app 2>/dev/null)"

printf '%s共 %d 项，约 %d MB\n' "$([[ "$FORCE" -eq 1 ]] && echo '已清理' || echo '可清理')" "$removed" "$((freed / 1024))"
[[ "$FORCE" -eq 1 ]] || echo "加 --force 执行删除"

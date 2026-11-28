#!/bin/bash
set -euo pipefail

app="${1:-/Applications/BinDrive.app}"
mode="${2:-normal}"
exe="$app/Contents/MacOS/BinDrive"
output="${3:-$(mktemp -d "${TMPDIR:-/tmp}/bindrive-fileprovider-only.XXXXXX")/report.json}"
database="$HOME/Library/Group Containers/YOUR_TEAM_ID.com.workbuddy.bindrive.shared/Library/Application Support/BinDrive/metadata-nas.sqlite"

[[ -x "$exe" ]] || { echo "BinDrive 可执行文件不存在" >&2; exit 2; }
[[ -f "$database" ]] || { echo "NAS 元数据库不存在" >&2; exit 2; }

plugins="$(find "$app/Contents/PlugIns" -mindepth 1 -maxdepth 1 -type d -name '*.appex' -print 2>/dev/null || true)"
plugin_count="$(wc -l <<< "$plugins" | tr -d ' ')"
[[ "$plugin_count" -eq 1 ]]
grep -Fq 'BinDriveFileProvider.appex' <<< "$plugins"

if strings -a "$exe" "$app/Contents/PlugIns/BinDriveFileProvider.appex/Contents/MacOS/BinDriveFileProvider" \
  | rg -qi 'microsoftgraph|MSAL|OAuthConfiguration|rclone|nfsmount|bindrive-nas-helper'; then
  echo "产品二进制仍包含已退役后端标识" >&2
  exit 3
fi

domains="$($exe --list-visible-file-provider-domains)"
grep -Fq $'DOMAIN\tbindrive-nas-fileprovider\tBinDrive' <<< "$domains"
if rg -q 'bindrive-main|bindrive-validation' <<< "$domains"; then
  echo "仍存在旧同步域" >&2
  exit 4
fi

roots="$($exe --validate-file-provider-roots)"
jq -e 'length == 1 and .[0].domainIdentifier == "bindrive-nas-fileprovider" and .[0].rootReachable and .[0].securityScopeGranted and .[0].userEnabled and (.[] | .disconnected | not)' \
  <<< "$roots" >/dev/null

policy_counts="$(sqlite3 -json "$database" \
  "SELECT availability_policy AS policy, COUNT(*) AS items FROM remote_items WHERE is_root=0 GROUP BY availability_policy ORDER BY availability_policy;")"
if [[ "$mode" == expect-cloud-only ]]; then
  jq -e 'all(.[]; .policy == "cloud_only")' <<< "$policy_counts" >/dev/null
fi

rclone_count="$( (pgrep -f 'rclone.*(nfsmount|mount).*bindrive' 2>/dev/null || true) | wc -l | tr -d ' ')"
nfs_mount_count="$(mount | rg -c " on $HOME/BinDrive/NAS \(nfs" || true)"
nfs_mount_count="${nfs_mount_count:-0}"
[[ "$rclone_count" -eq 0 && "$nfs_mount_count" -eq 0 ]]

mkdir -p "$(dirname "$output")"
jq -n --arg result pass --argjson roots "$roots" --argjson policies "$policy_counts" \
  --argjson pluginCount "$plugin_count" --argjson rcloneProcesses "$rclone_count" \
  --argjson nfsMounts "$nfs_mount_count" \
  '{result:$result,architecture:"nas-file-provider-only",fileProviderRoots:$roots,
    policies:$policies,bundle:{appExtensions:$pluginCount,msal:false,oauth:false},
    retiredMountMode:{rcloneProcesses:$rcloneProcesses,nfsMounts:$nfsMounts}}' > "$output"
cat "$output"

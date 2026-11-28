#!/bin/bash
set -euo pipefail

usage() {
  echo "用法：$0 <NAS 相对验收文件路径> [BinDrive.app] [输出目录]" >&2
}

[[ $# -ge 1 && $# -le 3 ]] || { usage; exit 2; }

relative_path="$1"
app_path="${2:-/Applications/BinDrive.app}"
output_directory="${3:-$(mktemp -d "${TMPDIR:-/tmp}/bindrive-three-state.XXXXXX")}"
executable="$app_path/Contents/MacOS/BinDrive"

[[ -x "$executable" ]] || { echo "BinDrive 可执行文件不存在：$executable" >&2; exit 2; }
mkdir -p "$output_directory"

cloud_report="$output_directory/cloud-only.json"
local_report="$output_directory/keep-downloaded.json"
cloud_evaluate="$output_directory/cloud-only-evaluate.txt"
local_evaluate="$output_directory/keep-downloaded-evaluate.txt"
restore_report="$output_directory/restored.json"
original_policy=""
restored=0

restore_original_policy() {
  if [[ -n "$original_policy" && "$restored" -eq 0 ]]; then
    "$executable" --set-nas-availability-for-validation \
      "$relative_path" "$original_policy" > "$restore_report" || return 1
    jq -e '.success' "$restore_report" >/dev/null || return 1
    restored=1
  fi
}
trap restore_original_policy EXIT

"$executable" --get-nas-availability-for-validation "$relative_path" > "$output_directory/original.json"
original_policy="$(jq -er '.previousPolicy' "$output_directory/original.json")"
"$executable" --set-nas-availability-for-validation \
  "$relative_path" cloud_only > "$cloud_report"
root_url="$(jq -r '.userVisibleURL' "$cloud_report")"
xcrun fileproviderctl evaluate "$root_url" > "$cloud_evaluate" 2>&1

jq -e '
  .requestedPolicy == "cloud_only"
  and .stateConverged
  and .materializedFileCount == 0
  and ((.datalessFileCount + .unavailableFileCount) == .fileCount)
' "$cloud_report" >/dev/null
grep -q 'bindriveAvailability = "cloud_only"' "$cloud_evaluate"
grep -q 'Effective Content Policy: 1' "$cloud_evaluate"

"$executable" --set-nas-availability-for-validation \
  "$relative_path" keep_downloaded > "$local_report"
root_url="$(jq -r '.userVisibleURL' "$local_report")"
xcrun fileproviderctl evaluate "$root_url" > "$local_evaluate" 2>&1

jq -e '
  .requestedPolicy == "keep_downloaded"
  and .stateConverged
  and .fileCount > 0
  and .materializedFileCount == .fileCount
  and .datalessFileCount == 0
  and .unavailableFileCount == 0
' "$local_report" >/dev/null
grep -q 'bindriveAvailability = "keep_downloaded"' "$local_evaluate"
grep -Eq 'isDownloaded = (1|true)' "$local_evaluate"
grep -q 'Effective Content Policy: 3' "$local_evaluate"

restore_original_policy
trap - EXIT

jq -n \
  --arg relativePath "$relative_path" \
  --arg originalPolicy "$original_policy" \
  --arg evidenceDirectory "$output_directory" \
  '{
    relativePath: $relativePath,
    originalPolicy: $originalPolicy,
    cloudOnly: true,
    keepDownloaded: true,
    restored: true,
    evidenceDirectory: $evidenceDirectory
  }' > "$output_directory/summary.json"

cat "$output_directory/summary.json"

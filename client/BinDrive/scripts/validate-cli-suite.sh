#!/bin/bash
set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:-/Applications/BinDrive.app}"
output="${2:-$project_root/work/cli-suite-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$output"

"$project_root/scripts/validate-nas-fileprovider-only.sh" \
  "$app" normal "$output/fileprovider-only.json" >/dev/null
"$app/Contents/MacOS/BinDrive" --validate-file-provider-roots \
  > "$output/file-provider-roots.json"
"$app/Contents/MacOS/BinDrive" --list-visible-file-provider-domains \
  > "$output/file-provider-domains.tsv"
"$project_root/scripts/verify-installed.sh" "$app" \
  > "$output/installed.json"

jq -n --arg result pass --arg evidence "$output" \
  '{result:$result,architecture:"nas-file-provider-only",evidenceDirectory:$evidence}' \
  > "$output/summary.json"
cat "$output/summary.json"

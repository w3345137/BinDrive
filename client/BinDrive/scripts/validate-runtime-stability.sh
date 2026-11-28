#!/bin/bash
set -euo pipefail

usage() {
  echo "用法：$0 [--duration <秒，默认75>] [--output <目录>]" >&2
}

duration=75
output_directory=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --duration)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      duration="$2"
      shift 2
      ;;
    --output)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      output_directory="$2"
      shift 2
      ;;
    *) usage; exit 2 ;;
  esac
done

[[ "$duration" =~ ^[0-9]+$ && "$duration" -ge 15 ]] || {
  echo "采样时长必须是不小于 15 的整数" >&2
  exit 2
}

if [[ -z "$output_directory" ]]; then
  output_directory="$(mktemp -d "${TMPDIR:-/tmp}/bindrive-runtime.XXXXXX")"
else
  mkdir -p "$output_directory"
fi

group_root="/Users/demo/Library/Group Containers/YOUR_TEAM_ID.com.workbuddy.bindrive.shared/Library/Application Support/BinDrive"
nas_database="$group_root/metadata-nas.sqlite"
tailscale_state="$group_root/Tailscale/State"
samples="$output_directory/process-samples.tsv"
unified_log="$output_directory/unified-log.txt"
report="$output_directory/report.json"

main_pid="$(pgrep -f '^/Applications/BinDrive.app/Contents/MacOS/BinDrive$' | head -1 || true)"
helper_pid="$(pgrep -f '^/Applications/BinDrive.app/Contents/Helpers/bindrive-tsnet ' | head -1 || true)"
[[ -n "$main_pid" && -n "$helper_pid" ]] || {
  echo "BinDrive 或内置 Tailscale 进程未完整运行" >&2
  exit 1
}

log_size() {
  local total=0 file size
  while IFS= read -r file; do
    size="$(stat -f '%z' "$file" 2>/dev/null || echo 0)"
    total=$((total + size))
  done < <(find "$tailscale_state" -maxdepth 1 -type f -name 'tailscaled.log*.txt' -print 2>/dev/null)
  echo "$total"
}

start_epoch="$(date +%s)"
start_iso="$(date -u '+%Y-%m-%d %H:%M:%S +0000')"
initial_log_bytes="$(log_size)"
printf 'epoch\tmain_rss_kib\tmain_cpu\thelper_rss_kib\thelper_cpu\n' > "$samples"

while true; do
  now="$(date +%s)"
  main_line="$(ps -p "$main_pid" -o rss=,%cpu= 2>/dev/null || true)"
  helper_line="$(ps -p "$helper_pid" -o rss=,%cpu= 2>/dev/null || true)"
  [[ -n "$main_line" && -n "$helper_line" ]] || break
  read -r main_rss main_cpu <<< "$main_line"
  read -r helper_rss helper_cpu <<< "$helper_line"
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$now" "$main_rss" "$main_cpu" "$helper_rss" "$helper_cpu" >> "$samples"
  (( now - start_epoch >= duration )) && break
  sleep 5
done

end_epoch="$(date +%s)"
final_log_bytes="$(log_size)"
log_delta=$((final_log_bytes - initial_log_bytes))

log show --start "$start_iso" --style compact \
  --predicate 'process == "BinDrive" OR process == "BinDriveFileProvider" OR process == "bindrive-tsnet"' \
  > "$unified_log" 2>/dev/null || true

database_locked_count="$(grep -Eic 'database is locked|SQLITE_BUSY' "$unified_log" || true)"
first_main_rss="$(awk 'NR==2 {print $2}' "$samples")"
last_main_rss="$(awk 'END {print $2}' "$samples")"
peak_main_rss="$(awk 'NR>1 && $2>m {m=$2} END {print m+0}' "$samples")"
peak_main_cpu="$(awk 'NR>1 && $3>m {m=$3} END {print m+0}' "$samples")"
peak_helper_cpu="$(awk 'NR>1 && $5>m {m=$5} END {print m+0}' "$samples")"
sample_count="$(awk 'END {print NR-1}' "$samples")"
rss_growth=$((last_main_rss - first_main_rss))
integrity="$(sqlite3 "$nas_database" 'pragma integrity_check;' 2>/dev/null || echo unavailable)"
active_transfers="$(sqlite3 "$nas_database" "select count(*) from transfer_history where status='active';" 2>/dev/null || echo -1)"
pending_keep="$(sqlite3 "$nas_database" 'select count(*) from pending_keep_downloaded_actions;' 2>/dev/null || echo -1)"
pending_release="$(sqlite3 "$nas_database" 'select count(*) from pending_release_space_actions;' 2>/dev/null || echo -1)"

success=false
if [[ "$sample_count" -ge 3 ]] \
  && [[ "$end_epoch" -ge $((start_epoch + duration)) ]] \
  && [[ "$database_locked_count" -eq 0 ]] \
  && [[ "$log_delta" -lt 1048576 ]] \
  && [[ "$rss_growth" -lt 32768 ]] \
  && [[ "$integrity" == ok ]] \
  && [[ "$active_transfers" -eq 0 ]] \
  && [[ "$pending_keep" -eq 0 ]] \
  && [[ "$pending_release" -eq 0 ]]; then
  success=true
fi

jq -n \
  --argjson success "$success" \
  --argjson requestedDurationSeconds "$duration" \
  --argjson observedDurationSeconds "$((end_epoch - start_epoch))" \
  --argjson sampleCount "$sample_count" \
  --argjson mainPID "$main_pid" \
  --argjson helperPID "$helper_pid" \
  --argjson firstMainRSSKiB "$first_main_rss" \
  --argjson lastMainRSSKiB "$last_main_rss" \
  --argjson peakMainRSSKiB "$peak_main_rss" \
  --argjson mainRSSGrowthKiB "$rss_growth" \
  --argjson peakMainCPUPercent "$peak_main_cpu" \
  --argjson peakHelperCPUPercent "$peak_helper_cpu" \
  --argjson tailscaleLogGrowthBytes "$log_delta" \
  --argjson databaseLockedCount "$database_locked_count" \
  --arg integrity "$integrity" \
  --argjson activeTransfers "$active_transfers" \
  --argjson pendingKeep "$pending_keep" \
  --argjson pendingRelease "$pending_release" \
  --arg samples "$samples" \
  --arg unifiedLog "$unified_log" \
  '{
    success: $success,
    requestedDurationSeconds: $requestedDurationSeconds,
    observedDurationSeconds: $observedDurationSeconds,
    sampleCount: $sampleCount,
    processes: {
      mainPID: $mainPID,
      helperPID: $helperPID
    },
    memory: {
      firstMainRSSKiB: $firstMainRSSKiB,
      lastMainRSSKiB: $lastMainRSSKiB,
      peakMainRSSKiB: $peakMainRSSKiB,
      mainRSSGrowthKiB: $mainRSSGrowthKiB
    },
    peakCPUPercent: {
      main: $peakMainCPUPercent,
      helper: $peakHelperCPUPercent
    },
    logs: {
      tailscaleGrowthBytes: $tailscaleLogGrowthBytes,
      databaseLockedCount: $databaseLockedCount
    },
    database: {
      integrity: $integrity,
      activeTransfers: $activeTransfers,
      pendingKeep: $pendingKeep,
      pendingRelease: $pendingRelease
    },
    evidence: {
      samples: $samples,
      unifiedLog: $unifiedLog
    }
  }' | tee "$report"

[[ "$success" == true ]]

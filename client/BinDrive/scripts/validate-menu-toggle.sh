#!/bin/bash
set -euo pipefail

app_path="${1:-/Applications/BinDrive.app}"
cycles="${2:-12}"
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
report_path="${3:-$project_dir/work/menu-toggle/menu-toggle.json}"

if [[ ! -x "$app_path/Contents/MacOS/BinDrive" ]]; then
  echo "BinDrive executable is unavailable: $app_path" >&2
  exit 2
fi
if ! [[ "$cycles" =~ ^[1-9][0-9]*$ ]]; then
  echo "cycles must be a positive integer" >&2
  exit 2
fi

mkdir -p "$(dirname "$report_path")"
main_pattern="^$app_path/Contents/MacOS/BinDrive$"
if ! pgrep -f "$main_pattern" >/dev/null 2>&1; then
  /usr/bin/open -gj "$app_path"
  sleep 2
fi

tool_dir="$(dirname "$report_path")/tools"
mkdir -p "$tool_dir"
xcrun swiftc "$project_dir/Tools/ScreenPointClick/main.swift" -o "$tool_dir/screen-point-click"
xcrun swiftc "$project_dir/Tools/MenuPopoverInspector/main.swift" -o "$tool_dir/menu-popover-inspector"

visible_popover_count() {
  "$tool_dir/menu-popover-inspector" "$pid" \
    | /usr/bin/plutil -extract visibleCount raw -o - -- -
}

wait_for_visible_count() {
  expected="$1"
  for _ in {1..20}; do
    if [[ "$(visible_popover_count)" -eq "$expected" ]]; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

click_status_item() {
  geometry="$(osascript <<-'APPLESCRIPT'
tell application "System Events"
  tell process "BinDrive"
    repeat with currentBar in menu bars
      repeat with currentItem in menu bar items of currentBar
        if description of currentItem starts with "BinDrive" then
          set itemPosition to position of currentItem
          set itemSize to size of currentItem
          return {((item 1 of itemPosition) + ((item 1 of itemSize) div 2)), ((item 2 of itemPosition) + ((item 2 of itemSize) div 2))}
        end if
      end repeat
    end repeat
    error "BinDrive status item was not found"
  end tell
end tell
APPLESCRIPT
)"
  IFS=', ' read -r click_x click_y <<< "$geometry"
  "$tool_dir/screen-point-click" "$click_x" "$click_y"
}

click_outside_popover() {
  # A stable point near the left edge is outside the right-aligned popover and
  # below the menu bar on the primary display.
  "$tool_dir/screen-point-click" 20 300
}

# Start from a deterministic closed state. A visible popover is closed once;
# an already closed popover is left untouched.
pid="$(pgrep -f "$main_pattern" | head -1 || true)"
if [[ "$(visible_popover_count)" -gt 0 ]]; then
  click_status_item
  wait_for_visible_count 0 || true
fi

failures=0
completed=0
button_dismissals=0
outside_dismissals=0
for ((cycle = 1; cycle <= cycles; cycle++)); do
  click_status_item
  if ! wait_for_visible_count 1; then
    failures=$((failures + 1))
    break
  fi

  if (( cycle % 2 == 0 )); then
    click_outside_popover
    outside_dismissals=$((outside_dismissals + 1))
  else
    click_status_item
    button_dismissals=$((button_dismissals + 1))
  fi
  if ! wait_for_visible_count 0; then
    failures=$((failures + 1))
    break
  fi
  completed=$cycle
done

pid="$(pgrep -f "$main_pattern" | head -1 || true)"
build="$(plutil -extract CFBundleVersion raw "$app_path/Contents/Info.plist")"
success=false
if [[ "$failures" -eq 0 && "$completed" -eq "$cycles" && -n "$pid" ]]; then
  success=true
fi

printf '{\n  "build": "%s",\n  "requestedCycles": %d,\n  "completedCycles": %d,\n  "buttonDismissals": %d,\n  "outsideDismissals": %d,\n  "failures": %d,\n  "mainPID": "%s",\n  "finalWindowCount": %d,\n  "success": %s\n}\n' \
  "$build" "$cycles" "$completed" "$button_dismissals" "$outside_dismissals" "$failures" "$pid" "$(visible_popover_count)" "$success" > "$report_path"
printf '%s\n' "$report_path"
[[ "$success" == true ]]

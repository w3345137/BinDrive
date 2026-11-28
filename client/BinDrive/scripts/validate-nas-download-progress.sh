#!/bin/bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "用法：$0 <NAS 相对文件路径> [BinDrive.app 路径]" >&2
  exit 2
fi

relative_path="$1"
app_path="${2:-/Applications/BinDrive.app}"
executable="$app_path/Contents/MacOS/BinDrive"

if [[ ! -x "$executable" ]]; then
  echo "BinDrive 可执行文件不存在：$executable" >&2
  exit 2
fi

exec "$executable" --validate-nas-download-progress "$relative_path"

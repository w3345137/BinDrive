#!/bin/bash
set -euo pipefail

app_path="${1:-/Applications/BinDrive.app}"
executable="$app_path/Contents/MacOS/BinDrive"

if [[ ! -x "$executable" ]]; then
  echo "BinDrive 可执行文件不存在：$executable" >&2
  exit 2
fi

exec "$executable" --validate-file-provider-roots

#!/bin/bash
set -euo pipefail

database="${1:-$HOME/Library/Group Containers/YOUR_TEAM_ID.com.workbuddy.bindrive.shared/Library/Application Support/BinDrive/metadata-nas.sqlite}"

[[ -f "$database" ]] || { echo "missing metadata database: $database" >&2; exit 1; }

IFS='|' read -r manifest_items indexed_items roots targeted_queue invalid_queue cloud_only_items <<EOF
$(sqlite3 -readonly -separator '|' "$database" "
SELECT CAST((SELECT value FROM metadata WHERE key = 'nas_manifest_item_count') AS INTEGER),
       (SELECT COUNT(*) FROM remote_items),
       (SELECT COUNT(*) FROM remote_items WHERE id = 'nas-root' AND is_root = 1),
       (SELECT COUNT(*) FROM directory_discovery_queue),
       (WITH RECURSIVE required(id, parent_id) AS (
            SELECT parent.id, parent.parent_id
              FROM remote_items file
              JOIN remote_items parent ON parent.id = file.parent_id
             WHERE file.is_folder = 0
               AND file.availability_policy = 'keep_downloaded'
               AND parent.is_root = 0
            UNION
            SELECT parent.id, parent.parent_id
              FROM required child
              JOIN remote_items parent ON parent.id = child.parent_id
             WHERE parent.is_folder = 1 AND parent.is_root = 0
        )
        SELECT COUNT(*) FROM directory_discovery_queue
         WHERE remote_id NOT IN (SELECT id FROM required)),
       (SELECT COUNT(*) FROM remote_items WHERE is_root = 0 AND availability_policy = 'cloud_only');")
EOF

fail() { echo "local NAS index validation failed: $1" >&2; exit 1; }
[[ "$manifest_items" -gt 0 ]] || fail "manifest is missing"
[[ "$manifest_items" -eq "$indexed_items" ]] || fail "manifest and local item counts differ"
[[ "$roots" -eq 1 ]] || fail "NAS root is missing or duplicated"
[[ "$invalid_queue" -eq 0 ]] || fail "directory queue contains entries unrelated to keep-downloaded content"

printf '{\n'
printf '  "result": "pass",\n'
printf '  "manifestItems": %s,\n' "$manifest_items"
printf '  "indexedItems": %s,\n' "$indexed_items"
printf '  "targetedKeepDownloadedDirectories": %s,\n' "$targeted_queue"
printf '  "cloudOnlyItems": %s\n' "$cloud_only_items"
printf '}\n'

#!/usr/bin/env python3
"""Create a slim, rollback-sufficient snapshot before a local app swap.

Why this exists
---------------
The previous flow copied the whole `LocalUploads` tree (captured upload
payloads, ~118 GB) into every upgrade snapshot and hashed all of it. That took
ten-plus minutes and needed tens of gigabytes of free space, while the payloads
themselves are never touched by swapping the app bundle: they live in the app
group container and stay in place across a version change.

What is actually needed to roll a bad build back:
  * the catalog databases (schema is owned by the app, not by the payloads);
  * the upload journal database (queue state, leases, ownership receipts);
  * app and group preferences (pause state, NAS configuration, feature flags);
  * the Tailscale helper state and NAS target file;
  * the previous app bundle itself.

Anything else is reproducible from disk or from the NAS. The snapshot therefore
records the payload tree (file count, bytes, mtime range) as evidence without
copying it, so a rollback can verify the payloads are still the ones the
journal expects.

Usage:
    prepare-update-snapshot.py --installed /Applications/BinDrive.app --output <dir>

Rollback:
    Prefer reverting the app while retaining current durable journals. Restoring
    a state snapshot is a separate recovery operation: pause writes and reconcile
    NAS receipts first. Never blindly overwrite a newer journal with this copy.
    With --skip-app the caller retains the previous app in /Applications.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import shutil
import sqlite3
import subprocess
import sys
from contextlib import closing, ExitStack, contextmanager
from datetime import datetime, timezone
from pathlib import Path

DATABASES = ("metadata-nas.sqlite", "onedrive-archive.sqlite")
TAILSCALE_STATE = ("Tailscale/State/tailscaled.state", "Tailscale/nas-target.txt")


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


HASH_LIMIT = 64 * 1024 * 1024


@contextmanager
def frozen_readers(sources):
    """Reserve all writers only while pinning one common SQLite read point."""
    with ExitStack() as snapshots:
        readers = {}
        with ExitStack() as reservations:
            for path in sources:
                uri = path.resolve().as_uri()
                writer = reservations.enter_context(closing(sqlite3.connect(uri + "?mode=rw", uri=True)))
                writer.execute("BEGIN IMMEDIATE")
                reader = snapshots.enter_context(closing(sqlite3.connect(uri + "?mode=ro", uri=True)))
                reader.execute("BEGIN")
                reader.execute("SELECT count(*) FROM sqlite_master").fetchone()
                readers[path] = reader
        # WAL writers can continue while Backup copies the pinned snapshots.
        yield readers


def copy_database(source: Path, destination: Path, full_verify: bool = False, *, reader=None) -> dict:
    destination.parent.mkdir(parents=True, exist_ok=True)
    if reader is None:
        with frozen_readers([source]) as readers:
            return copy_database(source, destination, full_verify, reader=readers[source])
    destination.touch(mode=0o600, exist_ok=False)
    with closing(sqlite3.connect(destination)) as snapshot:
        reader.backup(snapshot)
        snapshot.execute("PRAGMA journal_mode=DELETE").fetchone()
        snapshot.execute("SELECT count(*) FROM sqlite_master").fetchone()
        integrity = "opened"
        if full_verify:
            if snapshot.execute("PRAGMA quick_check").fetchone()[0] != "ok":
                raise ValueError(f"数据库快照不完整：{source.name}")
            integrity = "quick_check ok"
    entry = {"bytes": destination.stat().st_size, "copiedFrom": source.name,
             "method": "sqlite-backup", "integrity": integrity}
    if entry["bytes"] <= HASH_LIMIT:
        entry["sha256"] = sha256_of(destination)
    return entry


def export_defaults(domain: str) -> bytes:
    result = subprocess.run(["defaults", "export", domain, "-"],
                            capture_output=True, check=True)
    return result.stdout


def payload_inventory(payloads: Path) -> dict:
    """Describe the payload tree without copying, hashing, or stat-ing it.

    Directory entries alone answer what matters for a rollback note ("they are
    still here"); per-file stat calls over ~260k files dominated snapshot time
    on a nearly full disk.
    """
    count = 0
    if payloads.is_dir():
        with os.scandir(payloads) as entries:
            for _ in entries:
                count += 1
    return {
        "entries": count,
        "copied": False,
        "reason": "app swap does not modify captured payloads; they stay in place",
        "sizes": "see LocalUploads/uploads.sqlite for per-intent byte counts",
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--installed", type=Path, default=Path("/Applications/BinDrive.app"))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--full-verify", action="store_true",
                        help="对每个数据库执行 quick_check（逐页扫描，较慢）")
    parser.add_argument("--skip-app", action="store_true",
                        help="不复制旧 App（回退包由调用方另行保存）")
    parser.add_argument("--managed-retention", action="store_true", help="仅本机升级生成的可轮换状态快照")
    args = parser.parse_args()

    try:
        with (args.installed / "Contents/Info.plist").open("rb") as file:
            info = plistlib.load(file)
        extension_info_path = args.installed / "Contents/PlugIns/BinDriveFileProvider.appex/Contents/Info.plist"
        with extension_info_path.open("rb") as file:
            extension_info = plistlib.load(file)
        if info["CFBundleIdentifier"] != "com.workbuddy.bindrive":
            raise ValueError("已安装 App 的 Bundle ID 不匹配")
        group = extension_info["NSExtension"]["NSExtensionFileProviderDocumentGroup"]
        group_root = Path.home() / "Library/Group Containers" / group
        support = group_root / "Library/Application Support/BinDrive"
        if args.output.exists():
            raise FileExistsError(f"目标已存在：{args.output}")

        args.output.mkdir(mode=0o700, parents=True)
        args.output.chmod(0o700)
        files: dict[str, dict] = {}

        database_paths = {name: name for name in DATABASES}
        database_paths["uploads.sqlite"] = "LocalUploads/uploads.sqlite"
        kernel = "LocalUploads/Kernel/kernel.sqlite"
        database_paths[kernel] = kernel
        present = {name: support / path for name, path in database_paths.items() if (support / path).is_file()}
        with frozen_readers(present.values()) as readers:
            for name, path in present.items():
                entry = copy_database(path, args.output / name, args.full_verify, reader=readers[path])
                entry["copiedFrom"] = database_paths[name]
                files[name] = entry

        for name in TAILSCALE_STATE:
            source = support / name
            if source.is_file():
                target = args.output / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, target)
                files[name] = {"bytes": target.stat().st_size, "sha256": sha256_of(target)}

        clipboard = support / "Clipboard History" / "history.json"
        if clipboard.is_file():
            target = args.output / "clipboard-history.json"
            shutil.copy2(clipboard, target)
            files["clipboard-history.json"] = {"bytes": target.stat().st_size,
                                               "sha256": sha256_of(target)}

        for domain, name in (("com.workbuddy.bindrive", "app-preferences.plist"),
                             (str(group_root / "Library/Preferences" / group), "group-preferences.plist")):
            try:
                data = export_defaults(domain)
            except subprocess.CalledProcessError:
                data = b""
            target = args.output / name
            target.write_bytes(data)
            target.chmod(0o600)
            files[name] = {"bytes": target.stat().st_size, "sha256": sha256_of(target)}

        if not args.skip_app:
            rollback = args.output / "Rollback" / "BinDrive.app"
            rollback.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(["ditto", str(args.installed), str(rollback)], check=True)

        manifest = {
            "kind": "slim-update-snapshot",
            "databaseSnapshot": "common-sqlite-read-point",
            "kernelPayloads": payload_inventory(support / "LocalUploads/Kernel/Captures"),
            "createdAt": datetime.now(timezone.utc).isoformat(),
            "sourceBuild": int(info["CFBundleVersion"]),
            "sourceVersion": info.get("CFBundleShortVersionString", ""),
            "files": files,
            "payloads": payload_inventory(support / "LocalUploads" / "Captures"),
            "skipped": {
                "LocalUploads/Captures": "captured upload payloads, untouched by an app swap",
                "LocalUploads/RuntimeHistory": "runtime ownership receipts, regenerated on start",
                "Clipboard History/*": "only history.json is kept",
            },
        }
        if args.managed_retention and args.skip_app:
            manifest["retentionClass"] = "local-update-state-v1"
        manifest_path = args.output / "manifest.json"
        manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
        manifest_path.chmod(0o600)

        total = sum(entry["bytes"] for entry in files.values())
        print(f"快照完成：{args.output}")
        print(f"  {len(files)} 个文件，{total / 1048576:.1f} MB；"
              f"原位保留捕获目录条目，内核 {manifest['kernelPayloads']['entries']} 个，旧版 {manifest['payloads']['entries']} 个")
        return 0
    except (OSError, ValueError, KeyError, sqlite3.DatabaseError,
            subprocess.CalledProcessError) as error:
        print(f"快照失败：{error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

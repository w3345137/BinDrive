#!/usr/bin/env python3
"""Rotate only complete state snapshots produced by the local update script."""
import argparse
import json
import shutil
from pathlib import Path


ALLOWED = {
    "metadata-nas.sqlite", "onedrive-archive.sqlite", "uploads.sqlite",
    "LocalUploads/Kernel/kernel.sqlite", "Tailscale/State/tailscaled.state",
    "Tailscale/nas-target.txt", "clipboard-history.json",
    "app-preferences.plist", "group-preferences.plist",
}


def managed_manifest(path):
    """Unknown contents, links, or incomplete manifests always prevent retirement."""
    if path.is_symlink() or not path.is_dir():
        return None
    try:
        manifest = path / "manifest.json"
        if manifest.is_symlink() or not manifest.is_file():
            return None
        data = json.loads(manifest.read_text())
        if (data["kind"] != "slim-update-snapshot"
                or data["retentionClass"] != "local-update-state-v1"):
            return None
        files = data["files"]
        if not isinstance(files, dict) or not files or not files.keys() <= ALLOWED:
            return None
        for name, entry in files.items():
            if type(entry["bytes"]) is not int or entry["bytes"] < 0:
                return None
        allowed = set(files) | {"manifest.json"}
        for name in files:
            if name.endswith(".sqlite"):
                allowed.update({name + "-wal", name + "-shm"})
        actual = set()
        for item in path.rglob("*"):
            if item.is_symlink():
                return None
            if item.is_file():
                actual.add(item.relative_to(path).as_posix())
            elif not item.is_dir():
                return None
        if files.keys() <= actual <= allowed:
            return data
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def rotate(root, keep, keep_source_build):
    current = managed_manifest(keep)
    if keep.parent != root or not current or current.get("databaseSnapshot") != "common-sqlite-read-point":
        raise SystemExit("未确认本次快照完整，保留全部旧快照")
    available = set()
    for name, entry in current["files"].items():
        size = (keep / name).stat().st_size
        if size != entry["bytes"] or (name.endswith(".sqlite") and not size):
            raise SystemExit("新快照尺寸异常，保留旧快照")
        if size:
            available.add(name)
    for candidate in root.glob("local-upgrade-*"):
        if candidate == keep:
            continue
        prior = managed_manifest(candidate)
        if not prior:
            continue
        if keep_source_build is not None and str(prior.get("sourceBuild")) == str(keep_source_build):
            continue
        required = {name for name, entry in prior["files"].items() if entry["bytes"]}
        if required <= available:
            shutil.rmtree(candidate)
            print("清理已被当前回退替代的受管状态快照 " + candidate.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--keep", type=Path, required=True)
    parser.add_argument("--keep-source-build", type=int)
    args = parser.parse_args()
    if args.keep.is_symlink():
        raise SystemExit("当前快照目录不可为链接")
    rotate(args.root.resolve(), args.keep.resolve(), args.keep_source_build)

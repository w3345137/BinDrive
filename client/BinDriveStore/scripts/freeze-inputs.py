#!/usr/bin/env python3
"""Record and verify the exact mutable inputs to a Mac App Store build."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path


ROOT = Path(__file__).resolve().parents[3]
STORE = ROOT / "client/BinDriveStore"
MAC = ROOT / "client/BinDrive"
def input_paths() -> list[Path]:
    paths = [
        path for path in STORE.rglob("*")
        if path.is_file() and ".xcodeproj" not in path.parts
    ]
    paths.append(STORE / "BinDriveStore.xcodeproj/project.pbxproj")
    for directory in (
        MAC / "Sources/SharedCore",
        MAC / "Sources/Authentication",
        MAC / "Sources/FileProviderExtension",
        MAC / "Sources/MenuBarApp",
        MAC / "Resources/Assets.xcassets",
        MAC / "Resources/FileProvider",
    ):
        paths.extend(path for path in directory.rglob("*") if path.is_file())
    paths.append(MAC / "Resources/bindrive-tsnet")
    paths.append(MAC / "Resources/CustomSearchGuide.md")
    return sorted(set(paths))


def hashes() -> dict[str, str]:
    return {
        str(path.relative_to(ROOT)): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in input_paths()
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("write", "verify"))
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    current = hashes()
    if args.mode == "write":
        args.manifest.write_text(json.dumps(current, indent=2, ensure_ascii=False) + "\n")
        print(f"Frozen {len(current)} inputs in {args.manifest}")
        return
    expected = json.loads(args.manifest.read_text())
    changed = sorted(set(current) ^ set(expected) | {path for path in current.keys() & expected.keys() if current[path] != expected[path]})
    if changed:
        raise SystemExit("Build inputs changed:\n" + "\n".join(changed))
    print(f"Verified {len(current)} unchanged build inputs")


if __name__ == "__main__":
    main()

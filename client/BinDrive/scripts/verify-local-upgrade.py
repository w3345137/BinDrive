#!/usr/bin/env python3
"""Read-only gate before replacing the developer's installed BinDrive app.

This checks identity and backup continuity. It does not migrate keychain items
or install an app.
"""

import argparse
import hashlib
import json
import plistlib
import re
import sqlite3
import subprocess
from pathlib import Path


REQUIRED_BACKUP_FILES = (
    "app-preferences.plist",
    "group-preferences.plist",
    "metadata-nas.sqlite",
    "onedrive-archive.sqlite",
    "Clipboard History/history.json",
    "Tailscale/State/tailscaled.state",
    "Tailscale/nas-target.txt",
)


def signed_identity(app: Path) -> dict:
    try:
        subprocess.run(
            ["codesign", "--verify", "--deep", "--strict", str(app)],
            capture_output=True, check=True,
        )
    except subprocess.CalledProcessError as error:
        raise ValueError(f"App 签名无效或未签名：{app}") from error
    with (app / "Contents/Info.plist").open("rb") as file:
        info = plistlib.load(file)
    extension = app / "Contents/PlugIns/BinDriveFileProvider.appex"
    with (extension / "Contents/Info.plist").open("rb") as file:
        extension_info = plistlib.load(file)
    signature = subprocess.run(
        ["codesign", "-dvv", str(app)], capture_output=True, check=True, text=True
    ).stderr
    team = re.search(r"^TeamIdentifier=([A-Z0-9]+)$", signature, re.MULTILINE)
    if team is None:
        raise ValueError(f"签名缺少 Team ID：{app}")
    def designated_requirement(bundle: Path) -> str:
        result = subprocess.run(
            ["codesign", "-dr", "-", str(bundle)], capture_output=True,
            check=True, text=True,
        )
        match = re.search(r"^designated => (.+)$", result.stdout, re.MULTILINE)
        if match is None:
            raise ValueError(f"签名缺少指定要求：{bundle}")
        return match.group(1)
    def entitlements(bundle: Path) -> dict:
        result = subprocess.run(
            ["codesign", "-d", "--entitlements", ":-", str(bundle)],
            capture_output=True, check=True,
        )
        return plistlib.loads(result.stdout)
    app_entitlements = entitlements(app)
    extension_entitlements = entitlements(extension)
    return {
        "bundle": info["CFBundleIdentifier"],
        "build": int(info["CFBundleVersion"]),
        "team": team.group(1),
        "designatedRequirement": designated_requirement(app),
        "extensionDesignatedRequirement": designated_requirement(extension),
        "appGroups": sorted(app_entitlements.get("com.apple.security.application-groups", [])),
        "keychainGroups": sorted(app_entitlements.get("keychain-access-groups", [])),
        "extensionGroups": sorted(extension_entitlements.get("com.apple.security.application-groups", [])),
        "extensionKeychainGroups": sorted(extension_entitlements.get("keychain-access-groups", [])),
        "documentGroup": extension_info["NSExtension"]["NSExtensionFileProviderDocumentGroup"],
    }


def identity_problems(current: dict, candidate: dict) -> list[str]:
    problems = []
    if current["bundle"] != "com.workbuddy.bindrive" or candidate["bundle"] != current["bundle"]:
        problems.append("App Bundle ID 不一致")
    if candidate["build"] <= current["build"]:
        problems.append("候选构建号没有高于已安装版本")
    if candidate["team"] != current["team"]:
        problems.append("Team ID 已变化；原钥匙串密码不能视为可直接读取，须先实测迁移")
    for key, label in (
        ("designatedRequirement", "App 签名指定要求"),
        ("extensionDesignatedRequirement", "File Provider 签名指定要求"),
    ):
        if candidate[key] != current[key]:
            problems.append(f"{label}已变化；完全磁盘访问等系统权限可能被重置")
    for key, label in (
        ("appGroups", "App Group 权限"),
        ("keychainGroups", "钥匙串访问组"),
        ("extensionGroups", "File Provider App Group 权限"),
        ("extensionKeychainGroups", "File Provider 钥匙串访问组"),
        ("documentGroup", "File Provider 文档组"),
    ):
        if candidate[key] != current[key]:
            problems.append(f"{label}已变化；须先实测数据迁移")
    return problems


def backup_problems(backup: Path, current_build: int) -> list[str]:
    manifest = json.loads((backup / "manifest.json").read_text(encoding="utf-8"))
    files = manifest.get("files", {})
    problems = []
    if manifest.get("sourceBuild") != current_build:
        problems.append("备份构建号与当前已安装版本不一致")
    if manifest.get("snapshotMode") not in ("offline", "quiesced"):
        problems.append("备份不是停写或已冻结进程的最终快照；请重新生成")
    pending = manifest.get("pendingUploads", [])
    if not isinstance(pending, list):
        problems.append("待上传原件清单无效")
        pending = []
    metadata_database = backup / "metadata-nas.sqlite"
    if metadata_database.is_file():
        with sqlite3.connect(f"file:{metadata_database.resolve()}?mode=ro", uri=True) as connection:
            has_current = connection.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='transfer_current'"
            ).fetchone()
            failures = connection.execute(
                "SELECT rowid, relative_path FROM transfer_current "
                "WHERE direction='upload' AND status='failed' ORDER BY relative_path"
            ).fetchall() if has_current else connection.execute(
                """
                SELECT failed.rowid, failed.relative_path FROM transfer_history AS failed
                 WHERE failed.direction = 'upload' AND failed.status = 'failed'
                   AND NOT EXISTS (
                     SELECT 1 FROM transfer_history AS newer
                      WHERE newer.direction = failed.direction
                        AND newer.relative_path = failed.relative_path
                        AND (newer.updated_at > failed.updated_at OR
                             (newer.updated_at = failed.updated_at AND newer.rowid > failed.rowid))
                   )
                ORDER BY failed.relative_path
                """
            ).fetchall() if connection.execute(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='transfer_history'"
            ).fetchone() else []
        expected = [(rowid, relative_path) for rowid, relative_path in failures]
        actual = [(entry.get("failedRowID"), entry.get("relativePath"))
                  for entry in pending if isinstance(entry, dict)]
        if (manifest.get("unresolvedUploadFailures") != len(expected)
                or actual != expected):
            problems.append("上传失败原件与数据库记录不一致")
        for entry in pending:
            if not isinstance(entry, dict):
                problems.append("待上传原件清单无效")
                continue
            if entry.get("missing") is True:
                # The local original was already deleted before the backup; the
                # snapshot records that explicitly instead of preserving bytes.
                continue
            name = entry.get("backupFile")
            metadata = files.get(name) if isinstance(name, str) else None
            if (not name or not name.startswith("Pending Uploads/")
                    or metadata is None or entry.get("bytes") != metadata.get("bytes")
                    or entry.get("sha256") != metadata.get("sha256")):
                problems.append("待上传原件未完整纳入备份")
    for required in REQUIRED_BACKUP_FILES:
        if required not in files:
            problems.append(f"备份缺少关键文件：{required}")
    for name, metadata in files.items():
        path = backup / name
        if not path.is_file() or path.is_symlink():
            problems.append(f"备份文件缺失：{name}")
            continue
        digest = hashlib.sha256()
        with path.open("rb") as file:
            for chunk in iter(lambda: file.read(1024 * 1024), b""):
                digest.update(chunk)
        digest = digest.hexdigest()
        if path.stat().st_size != metadata["bytes"] or digest != metadata["sha256"]:
            problems.append(f"备份校验失败：{name}")
    for name in ("metadata-nas.sqlite", "onedrive-archive.sqlite"):
        if name not in files or not (backup / name).is_file():
            continue
        with sqlite3.connect(f"file:{(backup / name).resolve()}?mode=ro", uri=True) as connection:
            if connection.execute("PRAGMA quick_check").fetchone()[0] != "ok":
                problems.append(f"备份数据库不完整：{name}")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("candidate", type=Path, help="待安装的签名 BinDrive.app")
    parser.add_argument("--installed", type=Path, default=Path("/Applications/BinDrive.app"))
    parser.add_argument("--backup", type=Path, required=True)
    args = parser.parse_args()
    try:
        current = signed_identity(args.installed)
        candidate = signed_identity(args.candidate)
        problems = identity_problems(current, candidate)
        problems.extend(backup_problems(args.backup, current["build"]))
    except (OSError, ValueError, KeyError, json.JSONDecodeError, sqlite3.DatabaseError,
            subprocess.CalledProcessError) as error:
        print(f"本机升级前检查失败：{error}")
        return 1
    if problems:
        for problem in problems:
            print(f"本机升级前检查失败：{problem}")
        return 1
    print("本机升级身份与备份文件检查通过；仍需确认备份是最新数据，并在安装后验证 File Provider 和设置")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

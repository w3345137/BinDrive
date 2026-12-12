#!/usr/bin/env python3
"""Create a private, verified snapshot before replacing the local BinDrive app.

Run after BinDrive and its File Provider have stopped writing. The snapshot
contains user data and Tailscale state, but never exports keychain passwords.
"""

import argparse
import ctypes
from contextlib import closing
import datetime
import hashlib
import json
import os
import plistlib
import sqlite3
import stat
import subprocess
import tempfile
from pathlib import Path


SUPPORT_FILES = (
    "nas-direct-backup-last-good.json",
    "onedrive-archive-status.json",
    "Tailscale/State/tailscaled.state",
    "Tailscale/State/tailscaled.state.ready",
    "Tailscale/nas-target.txt",
    "Tailscale/nas-route-override.json",
)
DATABASES = ("metadata-nas.sqlite", "onedrive-archive.sqlite")


def export_defaults(domain: str) -> bytes:
    result = subprocess.run(["defaults", "export", domain, "-"], capture_output=True, check=True)
    plistlib.loads(result.stdout)
    return result.stdout


def active_transfer_count(database: Path) -> int:
    with closing(sqlite3.connect(f"file:{database.resolve()}?mode=ro", uri=True)) as connection:
        table = "transfer_current" if connection.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='transfer_current'"
        ).fetchone() else "transfer_history"
        return connection.execute(
            f"SELECT COUNT(*) FROM {table} WHERE status = 'active'"
        ).fetchone()[0]


def unresolved_upload_failure_count(database: Path) -> int:
    """Count paths whose newest upload attempt failed and was never retried."""
    return len(unresolved_upload_failures(database))


def unresolved_upload_failures(database: Path) -> list[tuple[int, str]]:
    with closing(sqlite3.connect(f"file:{database.resolve()}?mode=ro", uri=True)) as connection:
        # History is intentionally bounded to 200 rows. The current projection
        # retains every path's unresolved state even after history is pruned.
        if connection.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='transfer_current'"
        ).fetchone():
            return connection.execute(
                "SELECT rowid, relative_path FROM transfer_current "
                "WHERE direction='upload' AND status='failed' ORDER BY relative_path"
            ).fetchall()
        return connection.execute(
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
        ).fetchall()


def owned_pending_captures(snapshot: Path) -> dict[str, dict]:
    """Resolve an engine-owned failed attempt through its explicit pending ID.

    This protects the captured pending generation, not a claim about the latest
    live Finder path. Every journal generation is also preserved independently.
    Native failures and ambiguous generations still require their live original.
    """
    journal = snapshot / "LocalUploads/uploads.sqlite"
    state = snapshot / "LocalUploads/runtime-state.json"
    if not journal.is_file() or not state.is_file():
        return {}
    runtime = json.loads(state.read_text())
    owners = [runtime]
    history = snapshot / 'LocalUploads/RuntimeHistory'
    if history.exists():
        for entry in history.iterdir():
            if entry.is_symlink() or not entry.is_file():
                raise ValueError("上传历史所有者证明无效")
            data = entry.read_bytes()
            if entry.name != hashlib.sha256(data).hexdigest()+'.json':
                raise ValueError("上传历史所有者证明哈希不一致")
            previous = json.loads(data)
            if (previous.get('scope') == runtime.get('scope') and previous.get('schema') == 1
                    and previous.get('phase') == 'stopped' and int(previous.get('build',0)) >= 607):
                owners.append(previous)
    with closing(sqlite3.connect(f"file:{(snapshot / 'metadata-nas.sqlite').resolve()}?mode=ro", uri=True)) as catalog, \
         closing(sqlite3.connect(f"file:{journal.resolve()}?mode=ro", uri=True)) as uploads:
        if not catalog.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='pending_uploads'").fetchone():
            return {}
        rows = catalog.execute("""
            SELECT pending.id,pending.relative_path,pending.size,transfer.id,transfer.owner_pid,transfer.started_at FROM pending_uploads pending
            JOIN transfer_current transfer ON transfer.relative_path=pending.relative_path
            WHERE pending.intent='captured-local-creation' AND pending.id LIKE 'local-engine:%'
              AND transfer.direction='upload' AND transfer.status='failed'
              AND transfer.total_bytes=pending.size
            """).fetchall()
        has_bindings = bool(uploads.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='local_upload_transfer_bindings'").fetchone())
        candidates: dict[str, list] = {}
        for pending_id, path, size, transfer_id, owner_pid, started_at in rows:
            binding = uploads.execute('SELECT intent_id,owner_pid FROM local_upload_transfer_bindings WHERE transfer_id=?', (transfer_id,)).fetchall() if has_bindings else []
            directly_bound = len(binding)==1 and binding[0]==(pending_id[len('local-engine:'):],owner_pid)
            legacy_owner = any(proof.get('pid')==owner_pid and
                (proof.get('phase')!='stopped' or started_at <= proof.get('updatedAt',float('inf'))) for proof in owners)
            if not directly_bound and not legacy_owner:
                continue
            row = uploads.execute("SELECT payload FROM local_upload_intents WHERE id=?", (pending_id[len('local-engine:'):],)).fetchone()
            if not row:
                raise ValueError("已捕获上传任务缺少持久正文记录")
            payload = json.loads(row[0])
            expected_id = hashlib.sha256((payload['scopeID']+'\0'+payload['relativePath']+'\0'+payload['sourceGeneration']).encode()).hexdigest()
            if (payload.get('id') != expected_id or pending_id != 'local-engine:'+expected_id
                    or payload.get('relativePath') != path or payload.get('byteCount') != size):
                raise ValueError("待传正文与捕获代际不一致")
            name = payload['snapshotName']
            if not name or Path(name).name != name or name in ('.','..'):
                raise ValueError("上传正文快照名称无效")
            capture = snapshot / 'LocalUploads/Captures' / name
            info = capture.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_flags & 0x40000000 or info.st_size != size:
                raise ValueError("上传正文快照不是独立的本地原件")
            with capture.open('rb') as body:
                if hashlib.file_digest(body, 'md5').hexdigest() != payload['expectedMD5']:
                    raise ValueError("上传正文快照MD5不一致")
            candidates.setdefault(path, []).append({'path':capture,'intentID':expected_id,'sourceGeneration':payload['sourceGeneration']})
        return {path: matches[0] for path,matches in candidates.items() if len(matches)==1}


def preserve_failed_uploads(
    failures: list[tuple[int, str]], cloud_root: Path, destination: Path,
    captures: dict[str, dict] | None = None,
    allow_missing: bool = False,
) -> list[dict]:
    root = cloud_root.resolve(strict=True)
    preserved = []
    for index, (rowid, relative_path) in enumerate(failures):
        parts = relative_path.split("/")
        if not parts or any(part in ("", ".", "..") for part in parts):
            raise ValueError(f"上传失败路径不安全：{relative_path}")
        captured = (captures or {}).get(relative_path)
        source = captured['path'] if captured else root.joinpath(*parts)
        if (source.is_symlink() or not source.is_file()
                or not source.resolve(strict=True).is_relative_to(destination.resolve() if captured else root)):
            if allow_missing and not captured:
                # The user already deleted this local original, so there is
                # nothing to preserve. Record it explicitly instead of failing
                # the whole snapshot; the manifest keeps the evidence.
                preserved.append({"relativePath": relative_path, "failedRowID": rowid,
                                  "missing": True, "reason": "local-original-absent"})
                continue
            raise ValueError(f"上传失败原件不可读取：{relative_path}")
        name = f"Pending Uploads/{index:04d}.bin"
        target = destination / name
        copy_private_file(source, target)
        with target.open("rb") as file:
            digest = hashlib.file_digest(file, "sha256").hexdigest()
        with source.open("rb") as file:
            if hashlib.file_digest(file, "sha256").hexdigest() != digest:
                raise ValueError(f"上传失败原件在备份期间发生变化：{relative_path}")
        preserved.append({"relativePath": relative_path, "failedRowID": rowid,
                          "backupFile": name, "bytes": target.stat().st_size,
                          "sha256": digest,
                          **({'source':'owned-pending-capture','intentID':captured['intentID'],
                              'sourceGeneration':captured['sourceGeneration']} if captured else {})})
    return preserved


def bindrive_processes_running() -> bool:
    result = subprocess.run(["ps", "-axo", "comm="], capture_output=True, check=True, text=True)
    return any(
        "BinDrive.app/Contents/" in command or "BinDriveFileProvider.appex/Contents/" in command
        for command in result.stdout.splitlines()
    )


def secure_write(path: Path, data: bytes) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with path.open("xb") as file:
        file.write(data)
    path.chmod(0o600)


def copy_private_file(source: Path, destination: Path) -> None:
    # This macOS upgrade already requires an APFS snapshot. Never duplicate a
    # multi-GB failed upload in RAM/on disk, or fetch a cloud placeholder merely
    # to protect it. Pin the source inode before checking and cloning it.
    descriptor = os.open(source, os.O_EVTONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_flags & 0x40000000:
            raise ValueError("备份原件不是已在本地的普通文件，未触发下载")
        destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        parent = os.open(destination.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
            libc.fclonefileat.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
            libc.fclonefileat.restype = ctypes.c_int
            if libc.fclonefileat(descriptor, parent, os.fsencode(destination.name), 0):
                raise OSError(ctypes.get_errno(), "升级原件 APFS 克隆失败，未退回完整正文复制")
        finally:
            os.close(parent)
        destination.chmod(0o600)
    finally:
        os.close(descriptor)


def copy_private_tree(source: Path, destination: Path) -> None:
    if source.is_symlink() or not source.is_dir():
        raise ValueError(f"源目录无效：{source}")
    for child in source.rglob("*"):
        if child.is_symlink():
            raise ValueError(f"备份目录含符号链接：{child}")
        if child.is_file():
            copy_private_file(child, destination / child.relative_to(source))


def backup_database(source: Path, destination: Path) -> None:
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with closing(sqlite3.connect(f"file:{source.resolve()}?mode=ro", uri=True)) as original:
        with closing(sqlite3.connect(destination)) as snapshot:
            original.backup(snapshot)
            result = snapshot.execute("PRAGMA integrity_check").fetchone()[0]
            if result != "ok":
                raise ValueError(f"数据库快照不完整：{source.name}: {result}")
    destination.chmod(0o600)


def backup_local_uploads(source: Path, destination: Path) -> None:
    """Own the journal and immutable capsules together; never copy a user path."""
    if source.is_symlink() or not source.is_dir():
        raise ValueError("本地上传状态目录无效")
    destination.mkdir(mode=0o700, parents=True, exist_ok=True)
    database = source / "uploads.sqlite"
    if database.exists():
        if database.is_symlink() or database.stat().st_nlink != 1:
            raise ValueError("本地上传账本不是独立文件")
        backup_database(database, destination / "uploads.sqlite")
    state = source / "runtime-state.json"
    if state.exists():
        copy_private_file(state, destination / state.name)
    history = source / 'RuntimeHistory'
    if history.exists():
        copy_private_tree(history, destination / 'RuntimeHistory')
    for capture_directory in ("Captures", "NativeCaptures"):
        captures = source / capture_directory
        if captures.exists():
            if captures.is_symlink() or not captures.is_dir():
                raise ValueError("本地上传正文目录无效")
            libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
            libc.clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int]
            libc.clonefile.restype = ctypes.c_int
            for capsule in captures.iterdir():
                info = capsule.lstat()
                if capsule.is_symlink() or not capsule.is_file() or info.st_nlink != 1 or info.st_flags & 0x40000000:
                    raise ValueError("拒绝备份不安全的本地上传正文")
                target = destination / capture_directory / capsule.name
                target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                if libc.clonefile(bytes(capsule), bytes(target), 0) != 0:
                    raise OSError(ctypes.get_errno(), "本地上传正文 APFS 快照失败")
                target.chmod(0o400)


def create_snapshot(
    support: Path, destination: Path, build: int,
    app_preferences: bytes, group_preferences: bytes,
    snapshot_mode: str = "offline",
    cloud_root: Path | None = None,
    allow_missing_originals: bool = False,
) -> dict:
    if snapshot_mode not in ("offline", "preliminary", "quiesced"):
        raise ValueError("未知备份模式")
    if destination.exists():
        raise FileExistsError(f"目标备份目录已存在：{destination}")
    if active_transfer_count(support / "metadata-nas.sqlite"):
        raise ValueError("仍有活动传输；请先等待传输结束")
    failed_uploads = unresolved_upload_failures(support / "metadata-nas.sqlite")
    if failed_uploads and cloud_root is None:
        raise ValueError("仍有最新上传失败的文件；请先恢复上传或单独保存本地原件")
    destination.mkdir(mode=0o700, parents=True)
    destination.chmod(0o700)
    secure_write(destination / "app-preferences.plist", app_preferences)
    secure_write(destination / "group-preferences.plist", group_preferences)
    for name in DATABASES:
        backup_database(support / name, destination / name)
    for name in SUPPORT_FILES:
        source = support / name
        if source.is_file():
            copy_private_file(source, destination / name)
    clipboard = support / "Clipboard History"
    if clipboard.is_dir():
        copy_private_tree(clipboard, destination / "Clipboard History")
    recovery_import = support / "Recovery Import"
    if recovery_import.exists() or recovery_import.is_symlink():
        copy_private_tree(recovery_import, destination / "Recovery Import")
    local_uploads = support / "LocalUploads"
    if local_uploads.exists() or local_uploads.is_symlink():
        backup_local_uploads(local_uploads, destination / "LocalUploads")
    preserved_uploads = preserve_failed_uploads(failed_uploads, cloud_root, destination,
        owned_pending_captures(destination), allow_missing_originals) if failed_uploads else []
    for required in (
        "Tailscale/State/tailscaled.state",
        "Tailscale/nas-target.txt",
        "Clipboard History/history.json",
    ):
        if not (destination / required).is_file():
            raise ValueError(f"缺少本机必需的升级备份项：{required}")
    if active_transfer_count(support / "metadata-nas.sqlite"):
        raise ValueError("备份期间出现活动传输；此快照不能用于升级")
    if unresolved_upload_failures(support / "metadata-nas.sqlite") != failed_uploads:
        raise ValueError("备份期间上传失败状态发生变化；此快照不能用于升级")
    files = {}
    for path in sorted(destination.rglob("*")):
        if not path.is_file():
            continue
        with path.open("rb") as file:
            digest = hashlib.file_digest(file, "sha256").hexdigest()
        files[str(path.relative_to(destination))] = {
            "bytes": path.stat().st_size, "sha256": digest,
        }
    manifest = {
        "sourceBuild": build,
        "createdAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "activeTransfers": 0,
        "unresolvedUploadFailures": len(failed_uploads),
        "pendingUploads": preserved_uploads,
        "snapshotMode": snapshot_mode,
        "files": files,
        "keychainCredentialsIncluded": False,
    }
    secure_write(
        destination / "manifest.json",
        (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8"),
    )
    return manifest


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--installed", type=Path, default=Path("/Applications/BinDrive.app"))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--allow-live-preliminary", action="store_true",
                        help="App 运行时仅生成核验工具用的预备快照，不能用于最终覆盖安装")
    parser.add_argument("--cloud-root", type=Path,
                        help="仍有上传失败时，将对应本地原件复制进私有备份并校验")
    parser.add_argument("--allow-missing-originals", action="store_true",
                        help="已删除本地原件的失败上传只记录，不再中止快照")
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
        group_preferences_domain = str(group_root / "Library/Preferences" / group)
        app_preferences = export_defaults("com.workbuddy.bindrive")
        group_preferences = export_defaults(group_preferences_domain)
        running = bindrive_processes_running()
        if running and not args.allow_live_preliminary:
            raise ValueError("BinDrive 或其扩展仍在运行；最终升级备份须先停止写入")
        snapshot_mode = "preliminary" if running else "offline"
        if args.output.exists():
            raise FileExistsError(f"目标备份目录已存在：{args.output}")
        args.output.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".bindrive-upgrade-", dir=args.output.parent) as staging:
            snapshot = Path(staging) / "snapshot"
            manifest = create_snapshot(
                support, snapshot, int(info["CFBundleVersion"]),
                app_preferences, group_preferences,
                snapshot_mode,
                args.cloud_root,
                allow_missing_originals=args.allow_missing_originals,
            )
            if snapshot_mode == "offline" and bindrive_processes_running():
                raise ValueError("备份期间 BinDrive 或扩展重新启动；最终快照无效")
            snapshot.rename(args.output)
    except (OSError, ValueError, KeyError, sqlite3.DatabaseError, subprocess.CalledProcessError) as error:
        print(f"本机升级备份失败：{error}")
        return 1
    print(f"备份完成：{args.output}；模式 {manifest['snapshotMode']}；"
          f"{len(manifest['files'])} 个文件。钥匙串密码未导出。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

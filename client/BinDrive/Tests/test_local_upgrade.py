import hashlib
import importlib.util
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import subprocess


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/verify-local-upgrade.py"
SPEC = importlib.util.spec_from_file_location("verify_local_upgrade", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
SNAPSHOT_SCRIPT = SCRIPT.with_name("prepare-update-snapshot.py")
SNAPSHOT_SPEC = importlib.util.spec_from_file_location("prepare_update_snapshot", SNAPSHOT_SCRIPT)
SNAPSHOT = importlib.util.module_from_spec(SNAPSHOT_SPEC)
SNAPSHOT_SPEC.loader.exec_module(SNAPSHOT)


class LocalUpgradeTests(unittest.TestCase):
    def setUp(self):
        self.current = {
            "bundle": "com.workbuddy.bindrive", "build": 452, "team": "OLDTEAM01",
            "designatedRequirement": "app requirement",
            "extensionDesignatedRequirement": "extension requirement",
            "appGroups": ["OLDTEAM01.com.workbuddy.bindrive.shared"],
            "keychainGroups": ["OLDTEAM01.com.workbuddy.bindrive.credentials"],
            "extensionGroups": ["OLDTEAM01.com.workbuddy.bindrive.shared"],
            "extensionKeychainGroups": ["OLDTEAM01.com.workbuddy.bindrive.credentials"],
            "documentGroup": "OLDTEAM01.com.workbuddy.bindrive.shared",
        }
        self.candidate = dict(self.current, build=453)

    def test_same_identity_newer_build_passes(self):
        self.assertEqual(MODULE.identity_problems(self.current, self.candidate), [])

    def test_changed_team_or_group_blocks_upgrade(self):
        candidate = dict(self.candidate, team="NEWTEAM01", keychainGroups=["NEWTEAM01.credentials"])
        problems = MODULE.identity_problems(self.current, candidate)
        self.assertTrue(any("Team ID" in problem for problem in problems))
        self.assertTrue(any("钥匙串访问组" in problem for problem in problems))

    def test_changed_designated_requirement_blocks_upgrade(self):
        candidate = dict(self.candidate, designatedRequirement="new app requirement")
        problems = MODULE.identity_problems(self.current, candidate)
        self.assertTrue(any("完全磁盘访问" in problem for problem in problems))

    def test_unsigned_candidate_stops_before_reading_identity(self):
        with patch.object(MODULE.subprocess, "run", side_effect=subprocess.CalledProcessError(1, "codesign")) as run:
            with self.assertRaisesRegex(ValueError, "签名无效"):
                MODULE.signed_identity(Path("/tmp/unsigned/BinDrive.app"))
        self.assertEqual(run.call_args.args[0][:4], ["codesign", "--verify", "--deep", "--strict"])

    def test_update_snapshot_reads_committed_wal_before_opening_clone(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "source.sqlite"
            target = Path(directory) / "snapshot.sqlite"
            with sqlite3.connect(source) as connection:
                connection.execute("PRAGMA journal_mode=WAL")
                connection.execute("CREATE TABLE items (value TEXT)")
                connection.execute("INSERT INTO items VALUES ('committed')")
                connection.commit()
                self.assertTrue(source.with_name(source.name + "-wal").exists())
                SNAPSHOT.copy_database(source, target)
            with sqlite3.connect(f"file:{target}?mode=ro", uri=True) as snapshot:
                self.assertEqual(snapshot.execute("SELECT value FROM items").fetchone()[0], "committed")

    def test_checkpoint_between_main_and_wal_cannot_drop_committed_rows(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "source.sqlite"
            target = Path(directory) / "snapshot.sqlite"
            with sqlite3.connect(source) as connection:
                connection.execute("PRAGMA journal_mode=WAL")
                connection.execute("CREATE TABLE events (id INTEGER PRIMARY KEY)")
                connection.execute("INSERT INTO events VALUES (1)")
                connection.commit()
                connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                connection.execute("INSERT INTO events VALUES (2)")
                connection.commit()
                run = subprocess.run
                def interleave(*args, **kwargs):
                    result = run(*args, **kwargs)
                    connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                    return result
                with patch.object(SNAPSHOT.subprocess, "run", side_effect=interleave):
                    SNAPSHOT.copy_database(source, target, full_verify=True)
            with sqlite3.connect(target) as snapshot:
                self.assertEqual(snapshot.execute("SELECT id FROM events ORDER BY id").fetchall(), [(1,), (2,)])

    def test_frozen_readers_pin_both_databases_while_writers_resume(self):
        with tempfile.TemporaryDirectory() as directory:
            sources = [Path(directory) / name for name in ("catalog", "kernel")]
            for path in sources:
                with sqlite3.connect(path) as db:
                    db.execute("PRAGMA journal_mode=WAL")
                    db.execute("CREATE TABLE events AS SELECT 1 AS id")
            with SNAPSHOT.frozen_readers(sources) as readers:
                for path in sources:
                    with sqlite3.connect(path, timeout=0) as db:
                        db.execute("INSERT INTO events VALUES (2)")
                for path in sources:
                    target = path.with_suffix(".copy")
                    SNAPSHOT.copy_database(path, target, reader=readers[path])
                    with sqlite3.connect(target) as snapshot:
                        self.assertEqual(snapshot.execute("SELECT * FROM events").fetchall(), [(1,)])
                    self.assertFalse(Path(str(target) + "-wal").exists())

    def test_backup_manifest_and_database_must_be_intact(self):
        with tempfile.TemporaryDirectory() as directory:
            backup = Path(directory)
            (backup / "app-preferences.plist").write_bytes(b"app")
            (backup / "group-preferences.plist").write_bytes(b"group")
            (backup / "Clipboard History").mkdir()
            (backup / "Clipboard History/history.json").write_text("[]", encoding="utf-8")
            (backup / "Tailscale/State").mkdir(parents=True)
            (backup / "Tailscale/State/tailscaled.state").write_bytes(b"state")
            (backup / "Tailscale/nas-target.txt").write_text("target", encoding="utf-8")
            with sqlite3.connect(backup / "metadata-nas.sqlite") as connection:
                connection.execute("CREATE TABLE items (id INTEGER PRIMARY KEY)")
            with sqlite3.connect(backup / "onedrive-archive.sqlite") as connection:
                connection.execute("CREATE TABLE items (id INTEGER PRIMARY KEY)")
            files = {}
            for file in backup.rglob("*"):
                if not file.is_file():
                    continue
                data = file.read_bytes()
                files[str(file.relative_to(backup))] = {
                    "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()
                }
            (backup / "manifest.json").write_text(
                json.dumps({"sourceBuild": 452, "snapshotMode": "offline",
                            "unresolvedUploadFailures": 0, "files": files}), encoding="utf-8"
            )
            self.assertEqual(MODULE.backup_problems(backup, 452), [])
            manifest = json.loads((backup / "manifest.json").read_text(encoding="utf-8"))
            manifest["snapshotMode"] = "quiesced"
            (backup / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            self.assertEqual(MODULE.backup_problems(backup, 452), [])
            manifest["snapshotMode"] = "preliminary"
            (backup / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            self.assertTrue(any("最终快照" in item for item in MODULE.backup_problems(backup, 452)))
            (backup / "app-preferences.plist").write_bytes(b"changed")
            self.assertTrue(any("校验失败" in item for item in MODULE.backup_problems(backup, 452)))




class SnapshotRetentionTests(unittest.TestCase):
    def test_missing_kernel_never_retires_prior_snapshot(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            before = root / "local-upgrade-before"
            current = root / "local-upgrade-current"
            name = "LocalUploads/Kernel/kernel.sqlite"
            for path in (before, current):
                path.mkdir()
                names = ["metadata-nas.sqlite"] + ([name] if path == before else [])
                for file in names:
                    (path / file).parent.mkdir(parents=True, exist_ok=True)
                    (path / file).write_bytes(b"fixture")
                (path / "manifest.json").write_text(json.dumps({
                    "kind": "slim-update-snapshot", "retentionClass": "local-update-state-v1",
                    "databaseSnapshot": "common-sqlite-read-point",
                    "files": {file: {"bytes": 7} for file in names}
                }))
            subprocess.run(["python3", str(SCRIPT.with_name("prune-managed-update-snapshots.py")),
                            "--root", str(root), "--keep", str(current)], check=True)
            self.assertEqual((before / name).read_bytes(), b"fixture")

    def test_only_redundant_complete_managed_state_is_retired(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "local-upgrade-current"
            for tag in ("current", "prior", "with-body", "linked", "rollback"):
                folder = root / ("local-upgrade-" + tag)
                folder.mkdir()
                (folder / "metadata-nas.sqlite").write_bytes(b"fixture")
                (folder / "manifest.json").write_text(json.dumps({
                    "kind": "slim-update-snapshot", "retentionClass": "local-update-state-v1",
                    "sourceBuild": 42 if tag == "rollback" else 50,
                    "databaseSnapshot": "common-sqlite-read-point",
                    "files": {"metadata-nas.sqlite": {"bytes": 7}}
                }))
            (root / "local-upgrade-with-body/body").write_text("not uploaded")
            (root / "local-upgrade-linked/link").symlink_to(target)
            subprocess.run(["python3", str(SCRIPT.with_name("prune-managed-update-snapshots.py")),
                            "--root", str(root), "--keep", str(target), "--keep-source-build", "42"],
                           check=True, capture_output=True)
            self.assertEqual({path.name for path in root.iterdir()},
                             {"local-upgrade-" + tag for tag in ("current", "with-body", "linked", "rollback")})


if __name__ == "__main__":
    unittest.main()

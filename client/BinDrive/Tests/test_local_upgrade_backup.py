import importlib.util
import hashlib
import json
import sqlite3
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/prepare-local-upgrade-backup.py"
SPEC = importlib.util.spec_from_file_location("prepare_local_upgrade_backup", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
VERIFY_SCRIPT = SCRIPT.with_name("verify-local-upgrade.py")
VERIFY_SPEC = importlib.util.spec_from_file_location("verify_local_upgrade", VERIFY_SCRIPT)
VERIFY = importlib.util.module_from_spec(VERIFY_SPEC)
VERIFY_SPEC.loader.exec_module(VERIFY)


class LocalUpgradeBackupTests(unittest.TestCase):
    def test_captured_pending_generation_is_backed_up_without_reopening_finder_path(self):
        scope, path, generation = 'fixture', 'offline/path.bin', 'captured-generation'
        intent_id = hashlib.sha256((scope+'\0'+path+'\0'+generation).encode()).hexdigest()
        uploads = self.support / 'LocalUploads'
        captures = uploads / 'Captures'
        captures.mkdir(parents=True)
        body = b'owned pending generation'
        (captures / 'owned.body').write_bytes(body)
        payload = {'id':intent_id,'scopeID':scope,'relativePath':path,'sourceGeneration':generation,
                   'byteCount':len(body),'snapshotName':'owned.body','expectedMD5':hashlib.md5(body).hexdigest()}
        with sqlite3.connect(uploads / 'uploads.sqlite') as db:
            db.execute('CREATE TABLE local_upload_intents(id TEXT PRIMARY KEY,payload TEXT)')
            db.execute('INSERT INTO local_upload_intents VALUES(?,?)',(intent_id,json.dumps(payload)))
        (uploads / 'runtime-state.json').write_text(json.dumps({'schema':1,'build':'608','phase':'stopped','pid':123}))
        with sqlite3.connect(self.support / 'metadata-nas.sqlite') as db:
            db.execute('CREATE TABLE transfer_current(id TEXT,direction TEXT,relative_path TEXT,status TEXT,owner_pid INTEGER,total_bytes INTEGER,started_at REAL,updated_at REAL)')
            db.execute('INSERT INTO transfer_current VALUES(?,?,?,?,?,?,?,?)',('transfer','upload',path,'failed',123,len(body),0,1))
            db.execute('CREATE TABLE pending_uploads(id TEXT,relative_path TEXT,size INTEGER,intent TEXT)')
            db.execute('INSERT INTO pending_uploads VALUES(?,?,?,?)',('local-engine:'+intent_id,path,len(body),'captured-local-creation'))
        cloud = self.root / 'Cloud'
        cloud.mkdir()
        target = self.root / 'snapshot'
        manifest = MODULE.create_snapshot(self.support,target,608,b'app',b'group',cloud_root=cloud)
        entry = manifest['pendingUploads'][0]
        self.assertEqual(entry['source'],'owned-pending-capture')
        self.assertEqual(entry['intentID'],intent_id)
        self.assertEqual((target / entry['backupFile']).read_bytes(),body)
        self.assertFalse((cloud / path).exists(), 'No live source or implicit download was needed')
        self.assertEqual(VERIFY.backup_problems(target,608),[])
        # A transfer-ID binding survives app/PID changes without relying on
        # whichever process last wrote runtime-state.json.
        with sqlite3.connect(uploads / 'uploads.sqlite') as db:
            db.execute('CREATE TABLE local_upload_transfer_bindings(transfer_id TEXT,intent_id TEXT,owner_pid INTEGER)')
            db.execute('INSERT INTO local_upload_transfer_bindings VALUES(?,?,?)',('transfer',intent_id,123))
        (uploads / 'runtime-state.json').write_text(json.dumps({'schema':1,'build':'610','phase':'stopped','pid':999}))
        bound = MODULE.create_snapshot(self.support,self.root/'bound-snapshot',610,b'app',b'group',cloud_root=cloud)
        self.assertEqual(bound['pendingUploads'][0]['intentID'],intent_id)
        (captures / 'owned.body').write_bytes(b'wrong data')
        with self.assertRaises(ValueError):
            MODULE.create_snapshot(self.support,self.root/'bad-snapshot',608,b'app',b'group',cloud_root=cloud)

    def test_private_copy_clones_without_reading_body_into_memory(self):
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "source"
            target = Path(folder) / "target"
            source.write_bytes(b"original")
            with patch.object(Path, "read_bytes", side_effect=AssertionError("body read")):
                MODULE.copy_private_file(source, target)
            self.assertEqual(target.read_bytes(), b"original")
            self.assertNotEqual(source.stat().st_ino, target.stat().st_ino)
            target.write_bytes(b"independent")
            self.assertEqual(source.read_bytes(), b"original")

    def test_private_copy_rejects_placeholder_before_clone(self):
        from types import SimpleNamespace
        import stat
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "source"
            target = Path(folder) / "target"
            source.write_bytes(b"fixture")
            with patch.object(MODULE.os, "fstat", return_value=SimpleNamespace(st_mode=stat.S_IFREG, st_flags=0x40000000)):
                with self.assertRaisesRegex(ValueError, "未触发下载"):
                    MODULE.copy_private_file(source, target)
            self.assertFalse(target.exists())

    def test_private_copy_never_overwrites_existing_target(self):
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "source"
            target = Path(folder) / "target"
            source.write_bytes(b"source")
            target.write_bytes(b"keep")
            with self.assertRaises(OSError):
                MODULE.copy_private_file(source, target)
            self.assertEqual(target.read_bytes(), b"keep")

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.support = self.root / "support"
        self.support.mkdir()
        for name in MODULE.DATABASES:
            with sqlite3.connect(self.support / name) as database:
                database.execute("CREATE TABLE transfer_history (direction TEXT, relative_path TEXT, status TEXT, updated_at REAL)")
        for name in (
            "Tailscale/State/tailscaled.state",
            "Tailscale/nas-target.txt",
            "Clipboard History/history.json",
        ):
            path = self.support / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"test")

    def test_local_upload_capsules_and_durable_journal_are_preserved_together(self):
        uploads = self.support / "LocalUploads"
        captures = uploads / "Captures"
        captures.mkdir(parents=True)
        capsule = captures / "owned.body"
        capsule.write_bytes(b"retained local upload version")
        capsule.chmod(0o400)
        with sqlite3.connect(uploads / "uploads.sqlite") as db:
            db.execute("CREATE TABLE retained (payload TEXT)")
            db.execute("INSERT INTO retained VALUES ('owned.body')")
        (uploads / "runtime-state.json").write_text('{"phase":"stopped"}')
        target = self.root / "snapshot"
        manifest = MODULE.create_snapshot(self.support, target, 606, b"app", b"group")
        saved = target / "LocalUploads/Captures/owned.body"
        self.assertEqual(saved.read_bytes(), capsule.read_bytes())
        self.assertNotEqual(saved.stat().st_ino, capsule.stat().st_ino)
        self.assertEqual(saved.stat().st_nlink, 1)
        self.assertIn("LocalUploads/uploads.sqlite", manifest["files"])
        with sqlite3.connect(target / "LocalUploads/uploads.sqlite") as db:
            self.assertEqual(db.execute("SELECT payload FROM retained").fetchone()[0], "owned.body")

    def test_local_upload_backup_rejects_capsule_symlinks(self):
        uploads = self.support / "LocalUploads"
        captures = uploads / "Captures"
        captures.mkdir(parents=True)
        original = self.root / "user-original"
        original.write_bytes(b"must remain untouched")
        (captures / "alias.body").symlink_to(original)
        with self.assertRaises(ValueError):
            MODULE.backup_local_uploads(uploads, self.root / "snapshot")
        self.assertEqual(original.read_bytes(), b"must remain untouched")

    def test_snapshot_is_private_and_valid(self):
        route = self.support / "Tailscale/nas-route-override.json"
        route.write_text('{"mode":"auto"}', encoding="utf-8")
        recovered = self.support / "Recovery Import" / "unsynced.txt"
        recovered.parent.mkdir()
        recovered.write_text("unsynced", encoding="utf-8")
        destination = self.root / "snapshot"
        manifest = MODULE.create_snapshot(self.support, destination, 452, b"app", b"group")
        self.assertFalse(manifest["keychainCredentialsIncluded"])
        self.assertEqual(manifest["activeTransfers"], 0)
        self.assertEqual(manifest["unresolvedUploadFailures"], 0)
        self.assertEqual(manifest["snapshotMode"], "offline")
        self.assertEqual(destination.stat().st_mode & 0o777, 0o700)
        self.assertEqual((destination / "metadata-nas.sqlite").stat().st_mode & 0o777, 0o600)
        self.assertIn("Clipboard History/history.json", json.loads((destination / "manifest.json").read_text())["files"])
        self.assertEqual((destination / "Tailscale/nas-route-override.json").read_bytes(), route.read_bytes())
        self.assertEqual((destination / "Recovery Import/unsynced.txt").read_bytes(), recovered.read_bytes())
        with sqlite3.connect(destination / "metadata-nas.sqlite") as database:
            self.assertEqual(database.execute("PRAGMA integrity_check").fetchone()[0], "ok")

    def test_active_transfer_blocks_snapshot(self):
        with sqlite3.connect(self.support / "metadata-nas.sqlite") as database:
            database.execute("INSERT INTO transfer_history(status) VALUES ('active')")
        with self.assertRaisesRegex(ValueError, "活动传输"):
            MODULE.create_snapshot(self.support, self.root / "snapshot", 452, b"app", b"group")
        self.assertFalse((self.root / "snapshot").exists())

    def test_latest_failed_upload_blocks_snapshot_until_retry_succeeds(self):
        with sqlite3.connect(self.support / "metadata-nas.sqlite") as database:
            database.execute("INSERT INTO transfer_history VALUES ('upload', 'document.txt', 'failed', 1)")
            database.execute("INSERT INTO transfer_history VALUES ('upload', 'older.txt', 'failed', 1)")
            database.execute("INSERT INTO transfer_history VALUES ('upload', 'older.txt', 'completed', 2)")
        with self.assertRaisesRegex(ValueError, "上传失败"):
            MODULE.create_snapshot(self.support, self.root / "snapshot", 452, b"app", b"group")
        with sqlite3.connect(self.support / "metadata-nas.sqlite") as database:
            database.execute("INSERT INTO transfer_history VALUES ('upload', 'document.txt', 'completed', 2)")
        self.assertEqual(MODULE.unresolved_upload_failure_count(self.support / "metadata-nas.sqlite"), 0)
        MODULE.create_snapshot(self.support, self.root / "snapshot", 452, b"app", b"group")

    def test_failed_upload_original_is_preserved_and_verified(self):
        cloud_root = self.root / "CloudStorage"
        original = cloud_root / "work" / "sheet.xlsx"
        original.parent.mkdir(parents=True)
        original.write_bytes(b"local unsynced work")
        with sqlite3.connect(self.support / "metadata-nas.sqlite") as database:
            database.execute("INSERT INTO transfer_history VALUES ('upload', 'work/sheet.xlsx', 'failed', 1)")
        snapshot = self.root / "snapshot"
        manifest = MODULE.create_snapshot(self.support, snapshot, 452, b"app", b"group",
                                          cloud_root=cloud_root)
        self.assertEqual(manifest["unresolvedUploadFailures"], 1)
        self.assertEqual(manifest["pendingUploads"][0]["relativePath"], "work/sheet.xlsx")
        preserved = snapshot / manifest["pendingUploads"][0]["backupFile"]
        self.assertEqual(preserved.read_bytes(), original.read_bytes())
        self.assertEqual(VERIFY.backup_problems(snapshot, 452), [])
        preserved.write_bytes(b"corrupted")
        self.assertTrue(VERIFY.backup_problems(snapshot, 452))

    def test_missing_failed_upload_original_blocks_snapshot(self):
        with sqlite3.connect(self.support / "metadata-nas.sqlite") as database:
            database.execute("INSERT INTO transfer_history VALUES ('upload', 'missing.txt', 'failed', 1)")
        with self.assertRaisesRegex(ValueError, "原件不可读取"):
            MODULE.create_snapshot(self.support, self.root / "snapshot", 452, b"app", b"group",
                                   cloud_root=self.root)

    def test_current_failed_original_survives_pruned_history(self):
        cloud = self.root / "CloudStorage"
        cloud.mkdir()
        (cloud / "older.txt").write_bytes(b"must not lose an older unsynced original")
        with sqlite3.connect(self.support / "metadata-nas.sqlite") as database:
            database.execute("CREATE TABLE transfer_current (direction TEXT, relative_path TEXT, status TEXT, updated_at REAL)")
            database.execute("INSERT INTO transfer_current VALUES ('upload','older.txt','failed',1)")
            database.execute("INSERT INTO transfer_history VALUES ('upload','newer.txt','completed',2)")
        snapshot = self.root / "snapshot"
        manifest = MODULE.create_snapshot(self.support, snapshot, 452, b"app", b"group", cloud_root=cloud)
        self.assertEqual(manifest["unresolvedUploadFailures"], 1)
        self.assertEqual(manifest["pendingUploads"][0]["relativePath"], "older.txt")
        self.assertEqual(VERIFY.backup_problems(snapshot, 452), [])
        # A manifest built only from bounded history must be rejected.
        manifest["pendingUploads"] = []
        manifest["unresolvedUploadFailures"] = 0
        (snapshot / "manifest.json").write_text(json.dumps(manifest))
        self.assertTrue(any("上传失败原件" in problem for problem in VERIFY.backup_problems(snapshot, 452)))

    def test_active_current_state_blocks_even_when_history_has_no_active_row(self):
        with sqlite3.connect(self.support / "metadata-nas.sqlite") as database:
            database.execute("CREATE TABLE transfer_current (direction TEXT, relative_path TEXT, status TEXT, updated_at REAL)")
            database.execute("INSERT INTO transfer_current VALUES ('upload','waiting.txt','active',1)")
        with self.assertRaisesRegex(ValueError, "活动传输"):
            MODULE.create_snapshot(self.support, self.root / "snapshot", 452, b"app", b"group")




class NativePayloadUpgradeBackupTests(unittest.TestCase):
    def test_native_staging_capsules_and_journal_are_preserved_together(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'LocalUploads'
            native = source / 'NativeCaptures'
            native.mkdir(parents=True)
            body = b'old native staging body retained before callback completion'
            capsule = native / 'native.body'
            capsule.write_bytes(body)
            capsule.chmod(0o400)
            with sqlite3.connect(source / 'uploads.sqlite') as db:
                db.execute('CREATE TABLE native_file_payloads(id TEXT PRIMARY KEY,payload TEXT)')
                db.execute('INSERT INTO native_file_payloads VALUES(?,?)', ('owned-native', json.dumps({'snapshotName':'native.body','md5':hashlib.md5(body).hexdigest()})))
            target = root / 'snapshot'
            MODULE.backup_local_uploads(source, target)
            self.assertEqual((target / 'NativeCaptures/native.body').read_bytes(), body)
            self.assertEqual(capsule.read_bytes(), body)
            with sqlite3.connect(target / 'uploads.sqlite') as db:
                self.assertEqual(db.execute('SELECT id FROM native_file_payloads').fetchone()[0], 'owned-native')
            self.assertEqual((target / 'NativeCaptures/native.body').stat().st_nlink, 1)


if __name__ == "__main__":
    unittest.main()

import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

MODULE = Path(__file__).resolve().parents[1] / 'scripts/release-provenance.py'
spec = importlib.util.spec_from_file_location('provenance', MODULE)
p = importlib.util.module_from_spec(spec)
spec.loader.exec_module(p)


class ProvenanceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / 'source'
        for name in (*p.ROOTS, 'TailscaleHelperSource'):
            (self.root / name).mkdir(parents=True)
        (self.root / 'project.yml').write_text('version: 396')
        self.source = self.root / 'Sources/main.swift'
        self.source.write_text('original')
        self.derived = self.root / 'work/derived'
        self.app = self.derived / 'Build/Products/Release/BinDrive.app'
        self.app.mkdir(parents=True)
        (self.app / 'binary').write_bytes(b'build')

    def stamp(self):
        with patch.object(p.subprocess, 'run'):
            p.build(self.root, self.app, self.derived)

    def test_roundtrip_and_frozen_layout(self):
        self.stamp()
        p.verify(self.root, self.app)

    def test_same_version_source_edit_rejected(self):
        self.stamp()
        self.source.write_text('changed without version bump')
        with self.assertRaisesRegex(ValueError, '源码'):
            p.verify(self.root, self.app)

    def test_added_source_rejected(self):
        self.stamp()
        (self.root / 'Sources/added.swift').write_text('new')
        with self.assertRaises(ValueError):
            p.verify(self.root, self.app)

    def test_generated_python_and_finder_files_are_ignored(self):
        self.stamp()
        cache = self.root / 'scripts/__pycache__'
        cache.mkdir()
        (cache / 'tool.cpython-311.pyc').write_bytes(b'generated')
        (self.root / 'Sources/.DS_Store').write_bytes(b'finder metadata')
        p.verify(self.root, self.app)

    def test_modified_binary_rejected(self):
        self.stamp()
        (self.app / 'binary').write_bytes(b'other')
        with self.assertRaisesRegex(ValueError, 'App'):
            p.verify(self.root, self.app)

    def test_failed_build_preserves_previous_receipt(self):
        self.stamp()
        with patch.object(p.subprocess, 'run', side_effect=RuntimeError('build failed')):
            with self.assertRaises(RuntimeError):
                p.build(self.root, self.app, self.derived)
        # The previous receipt still certifies the artifact on disk; deleting
        # it up front would leave a valid build unverifiable after any failure.
        self.assertTrue(p.receipt_path(self.app).exists())
        p.verify(self.root, self.app)

    def test_edit_during_build_rejected(self):
        def mutate(*args, **kwargs):
            self.source.write_text('changed during compilation')
        with patch.object(p.subprocess, 'run', side_effect=mutate):
            with self.assertRaisesRegex(ValueError, '期间'):
                p.build(self.root, self.app, self.derived)
        self.assertFalse(p.receipt_path(self.app).exists())

    def test_package_input_snapshot_detects_uncommitted_source_change(self):
        snapshot = Path(self.temp.name) / 'source-inputs.json'
        p.snapshot_inputs(self.root, snapshot)
        p.verify_input_snapshot(self.root, snapshot)
        self.source.write_text('edited while packaging')
        with self.assertRaisesRegex(ValueError, '源码与打包前清单不一致'):
            p.verify_input_snapshot(self.root, snapshot)

if __name__ == '__main__':
    unittest.main()

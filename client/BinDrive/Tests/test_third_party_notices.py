import importlib.util
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/generate-third-party-notices.py"
SPEC = importlib.util.spec_from_file_location("generate_third_party_notices", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class ThirdPartyNoticesTests(unittest.TestCase):
    def test_linked_modules_use_binary_metadata_and_reject_duplicates(self):
        metadata = "/tmp/helper: go1.27.0\n\tdep\ttailscale.com\tv1.102.3\th1:x\n"
        self.assertEqual(MODULE.linked_modules(metadata), ("1.27.0", [("tailscale.com", "v1.102.3")]))
        with self.assertRaises(ValueError):
            MODULE.linked_modules(metadata + "\tdep\ttailscale.com\tv1.102.3\th1:x\n")

    def test_only_license_and_notice_files_are_included(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ("LICENSE", "NOTICE.txt", "license_test.go", "README.md"):
                (root / name).write_text(name)
            self.assertEqual([path.name for path in MODULE.license_files(root)], ["LICENSE", "NOTICE.txt"])

    def test_original_license_bytes_are_preserved(self):
        license_bytes = b"Copyright holder\nPermission terms\n"
        document = MODULE.notice_document([("example@v1 - LICENSE", license_bytes)])
        self.assertIn(license_bytes, document)
        self.assertEqual(document.count(license_bytes), 1)


if __name__ == "__main__":
    unittest.main()

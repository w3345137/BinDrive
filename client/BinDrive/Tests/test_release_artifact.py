import importlib.util
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/release-artifact.py"
SPEC = importlib.util.spec_from_file_location("release_artifact", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"


class ReleaseArtifactTests(unittest.TestCase):
    def test_different_builds_never_reuse_a_download_url(self):
        self.assertNotEqual(MODULE.dmg_filename("0.1.0", "452"), MODULE.dmg_filename("0.1.0", "453"))
        self.assertNotEqual(
            MODULE.dmg_filename("0.1.0", "452"),
            MODULE.dmg_filename("0.1.0", "452", unnotarized=True),
        )

    def test_cli_appcast_item_matches_release_filename_and_signature(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "appcast-item.xml"
            subprocess.run(
                ["python3", str(SCRIPT), "item", str(output), "0.1.0", "452", "Sun, 20 Sep 2026 10:00:00 +0800",
                 "https://github.com/w3345137/BinDrive", "12345", "test&signature"],
                check=True,
            )
            root = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{output.read_text()}</rss>')
            item = root.find("item")
            self.assertEqual(item.find(f"{{{SPARKLE}}}version").text, "452")
            enclosure = item.find("enclosure")
            self.assertEqual(enclosure.attrib["url"], "https://github.com/w3345137/BinDrive/releases/BinDrive-0.1.0-452.dmg")
            self.assertEqual(enclosure.attrib[f"{{{SPARKLE}}}edSignature"], "test&signature")

    def test_invalid_version_cannot_become_an_artifact_path(self):
        with self.assertRaises(ValueError):
            MODULE.dmg_filename("../0.1.0", "452")

    def test_existing_dmg_blocks_reuse(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            feed = root / "appcast.xml"
            feed.write_text('<rss><channel/></rss>', encoding="utf-8")
            artifact = root / MODULE.dmg_filename("0.1.0", "500")
            artifact.write_bytes(b"released")
            self.assertTrue(any("镜像已存在" in item for item in
                                MODULE.release_conflicts(feed, artifact, "0.1.0", "500")))

    def test_appcast_rejects_reused_build_but_allows_new_build_of_same_version(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            feed = root / "appcast.xml"
            feed.write_text(
                f'<rss xmlns:sparkle="{SPARKLE}"><channel><item>'
                '<sparkle:version>500</sparkle:version>'
                '<sparkle:shortVersionString>0.1.0</sparkle:shortVersionString>'
                '</item></channel></rss>', encoding="utf-8")
            problems = MODULE.release_conflicts(feed, root / "new.dmg", "0.1.0", "500")
            self.assertTrue(any("构建号" in item for item in problems))
            older = MODULE.release_conflicts(feed, root / "new.dmg", "0.1.0", "499")
            self.assertTrue(any("大于现有最大" in item for item in older))
            self.assertEqual(MODULE.release_conflicts(feed, root / "new.dmg", "0.1.0", "501"), [])

    def test_malformed_existing_build_blocks_release(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            feed = root / "appcast.xml"
            feed.write_text(
                f'<rss xmlns:sparkle="{SPARKLE}"><channel><item>'
                '<sparkle:version>not-a-build</sparkle:version>'
                '</item></channel></rss>', encoding="utf-8"
            )
            self.assertTrue(any("无效构建号" in item for item in
                                MODULE.release_conflicts(feed, root / "new.dmg", "0.1.0", "501")))

    def test_invalid_appcast_structure_blocks_release(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            feed = root / "appcast.xml"
            feed.write_text("<rss/>", encoding="utf-8")
            self.assertTrue(MODULE.release_conflicts(feed, root / "new.dmg", "0.1.0", "500"))


if __name__ == "__main__":
    unittest.main()

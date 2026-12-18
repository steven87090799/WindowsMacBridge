import hashlib
import importlib.util
import json
import shutil
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("publisher", ROOT / "scripts/publish-archive.py")
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class ReleaseIntegrityTests(unittest.TestCase):
    def test_notices_are_complete_and_pinned(self):
        folder = ROOT / "Resources/Licenses/VirtualHID"
        manifest = json.loads((folder / "sources.json").read_bytes())
        self.assertEqual(set(manifest), {p.name for p in folder.glob("*.txt")})
        for name, entry in manifest.items():
            self.assertRegex(entry["revision"], r"^[a-f0-9]{40}$")
            self.assertIn("/" + entry["revision"] + "/", entry["source"])
            self.assertEqual(entry["sha256"], hashlib.sha256((folder / name).read_bytes()).hexdigest())

    def test_first_publish_creates_missing_single_app_parent(self):
        with tempfile.TemporaryDirectory() as root:
            stage = Path(root) / "stage"
            stage.mkdir()
            archive = stage / "fixture.zip"
            archive.write_bytes(b"fixture")
            ready = stage / "ready"
            (ready / "Fixture.app").mkdir(parents=True)
            output = Path(root) / "SingleApp" / "Fixture"
            final = Path(root) / archive.name
            publisher.publish(archive, final, ready, output)
            self.assertTrue((output / "Fixture.app").is_dir())
            self.assertEqual(final.read_bytes(), b"fixture")

    def test_publish_failure_leaves_no_partial_output(self):
        with tempfile.TemporaryDirectory() as root:
            stage = Path(root) / "stage"
            stage.mkdir()
            archive = stage / "result.zip"
            archive.write_bytes(b"fixture")
            final = Path(root) / archive.name
            ready = stage / "ready"
            ready.mkdir()
            output = Path(root) / "ready"
            import os
            link = os.link
            def fail(source, dest):
                if dest == final:
                    raise OSError("fixture")
                link(source, dest)
            with patch.object(publisher.os, "link", fail), self.assertRaises(OSError):
                publisher.publish(archive, final, ready, output)
            self.assertTrue(ready.is_dir())
            self.assertFalse(output.exists() or final.exists() or final.with_suffix(".zip.sha256").exists())

    def test_publish_never_overwrites_existing_archive(self):
        with tempfile.TemporaryDirectory() as root:
            stage = Path(root) / "stage"
            stage.mkdir()
            archive = stage / "result.dmg"
            archive.write_bytes(b"fixture")
            final = Path(root) / archive.name
            publisher.publish(archive, final)
            self.assertEqual(final.read_bytes(), b"fixture")
            self.assertEqual(final.with_suffix(".dmg.sha256").read_text(),
                             hashlib.sha256(b"fixture").hexdigest() + "  result.dmg\n")
            if shutil.which("shasum"):
                subprocess.run(["shasum", "-a", "256", "-c", "result.dmg.sha256"],
                               cwd=root, check=True, capture_output=True, timeout=5)
            second = stage / "second.dmg"
            second.write_bytes(b"new")
            with self.assertRaises(FileExistsError):
                publisher.publish(second, final)
            self.assertEqual(final.read_bytes(), b"fixture")

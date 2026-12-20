"""Synthetic archive metadata only. No keychain, signing, uploads or mounts."""
import importlib.util
import os
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("packages", ROOT / "scripts/verify-packages.py")
packages = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(packages)


class DistributionTests(unittest.TestCase):
    def setUp(self):
        self.sha = "1" * 40
        self.source = {"CFBundleVersion": "72", "CFBundleShortVersionString": "1.0.4", "LSMinimumSystemVersion": "14.0"}
        self.info = dict(self.source, CFBundleIdentifier="local.WindowsMacBridge", WMBGitRevision=self.sha,
                         WMBSourceState="clean", WMBDistribution="development", WMBBuildDateUTC="fixture")
        self.extension = dict(self.source, CFBundleIdentifier="local.WindowsMacBridge.FinderSync")

    def test_metadata_is_bound_to_build_commit_and_flavor(self):
        packages.check_metadata(self.info, self.extension, self.source, self.sha, "development", "")
        for mutation in [dict(WMBSourceState="modified"), dict(CFBundleVersion="71"), dict(WMBGitRevision="2"*40),
                         dict(WMBDistribution="public"), dict(WMBPublisherTeamID="X123456789")]:
            with self.assertRaises(ValueError):
                packages.check_metadata(dict(self.info, **mutation), self.extension, self.source, self.sha, "development", "")
        with self.assertRaises(ValueError):
            packages.check_metadata(self.info, dict(self.extension, CFBundleVersion="71"), self.source, self.sha, "development", "")

    def test_public_distribution_does_not_take_its_trust_anchor_from_the_artifact(self):
        info = dict(self.info, WMBDistribution="public", WMBPublisherTeamID="A123456789")
        for team in ("", "B123456789", "A123"):
            with self.assertRaises(ValueError):
                packages.check_metadata(info, self.extension, self.source, self.sha, "public", team)
        packages.check_metadata(info, self.extension, self.source, self.sha, "public", "A123456789")

    def test_mismatched_archive_content_is_rejected(self):
        with self.assertRaises(ValueError):
            packages.compare({"content_sha256": "zip"}, {"content_sha256": "dmg"})

    def test_signature_reads_runtime_from_code_directory_not_a_path(self):
        fixture = "Executable=/tmp/runtime/x\nCodeDirectory v=20500 size=100 flags=0x10002(adhoc,runtime) hashes=4\n"
        fixture += "Signature=adhoc\nCDHash=abcd\nTeamIdentifier=not set\n"
        with patch.object(packages, "run") as verify, patch.object(packages.subprocess, "run") as details:
            details.return_value.stderr = fixture
            self.assertEqual(packages.signature(Path("fixture"), "")["signing"], "adhoc")
            verify.assert_called_once()
            details.return_value.stderr = fixture.replace("(adhoc,runtime)", "(adhoc)")
            with self.assertRaises(ValueError):
                packages.signature(Path("fixture"), "")

    def test_public_signature_requires_matching_team_and_timestamp(self):
        fixture = ("CodeDirectory v=20500 size=100 flags=0x10000(runtime) hashes=4\nCDHash=abcd\n"
                   "Authority=Developer ID Application: Fixture (A123456789)\n"
                   "TeamIdentifier=A123456789\nTimestamp=fixture\n")
        with patch.object(packages, "run"), patch.object(packages.subprocess, "run") as details:
            details.return_value.stderr = fixture
            self.assertEqual(packages.signature(Path("fixture"), "A123456789")["team"], "A123456789")
            with self.assertRaises(ValueError):
                packages.signature(Path("fixture"), "B123456789")
            details.return_value.stderr = fixture.replace("Timestamp=fixture", "Timestamp=")
            with self.assertRaises(ValueError):
                packages.signature(Path("fixture"), "A123456789")

    def test_unconfigured_public_build_rejects_before_running_signing_tools(self):
        for profile in ("public", "other"):
            result = subprocess.run(["/bin/bash", "-euc", 'source "$1"', "test", str(ROOT/"scripts/distribution.sh")],
                                    env={"PATH": os.defpath, "BRIDGE_DISTRIBUTION": profile},
                                    capture_output=True, text=True, timeout=3)
            self.assertNotEqual(result.returncode, 0)

    def test_public_requirement_includes_exact_team_not_a_shell_placeholder(self):
        # Only exercise the inline requirement with recording stubs.
        source = (ROOT/"scripts/distribution.sh").read_text()
        source = source.replace("/usr/bin/codesign", "echo").replace("/usr/sbin/spctl", "echo")
        result = subprocess.run(["/bin/bash", "-euc", source + '\nbridge_check_publisher fixture'],
                                env={"PATH": os.defpath, "BRIDGE_DISTRIBUTION": "public",
                                     "BRIDGE_PUBLISHER_TEAM_ID": "A123456789", "CODE_SIGN_IDENTITY": "fake",
                                     "BRIDGE_NOTARY_PROFILE": "fixture"}, capture_output=True, text=True, timeout=3)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('certificate leaf[subject.OU] = "A123456789" and notarized', result.stdout)

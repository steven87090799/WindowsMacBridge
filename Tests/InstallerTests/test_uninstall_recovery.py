"""Run only private copies of removal, with every service and destination isolated."""
import json
import os
from pathlib import Path
import plistlib
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
INSTALLER = ROOT / "Resources/Installer"
LABEL = "local.WindowsMacBridge.HIDHelper"

STUB = r'''#!/usr/bin/env python3
import json, os, pathlib, shutil, signal, stat, sys
root = pathlib.Path(os.environ['WMB_TEST_ROOT']).resolve()
args = sys.argv[1:]
name = pathlib.Path(sys.argv[0]).name
failure = os.environ['FAILURE']
def safe(value):
    path = pathlib.Path(value)
    assert root in path.resolve().parents, 'outside removal fixture'
    return path
if name == 'DriverProcessRunner':
    assert args == ['--lock-transaction']
    assert os.path.samestat(os.fstat(9), (root/'transaction.lock').stat())
    sys.exit(75 if failure == 'busy' else 0)
elif name == 'stat':
    value = safe(args[-1]).lstat()
    print({'%u':'0', '%d':str(value.st_dev), '%l':str(value.st_nlink),
           '%Lp':oct(value.st_mode & 0o777)[2:], '%d:%i':f'{value.st_dev}:{value.st_ino}'}[args[-2]])
elif name == 'find':
    for item in safe(args[0]).rglob('*'):
        if item.is_symlink():
            print('unsafe')
            break
elif name == 'launchctl':
    assert 'VirtualHIDService' not in ' '.join(args)
    state = root/'running'
    with (root/'services').open('a') as log: print(args[0], file=log)
    if args[0] == 'print':
        if failure == 'unknown': sys.exit(78)
        sys.exit(0 if state.exists() else 113)
    if args[0] == 'bootout':
        if failure == 'stop': sys.exit(12)
        state.unlink()
    elif args[0] == 'bootstrap':
        if failure == 'restore': sys.exit(9)
        state.touch()
    else: sys.exit(64)
elif name == 'mv':
    src, dst = map(safe, args[-2:])
    if src.name == 'local.WindowsMacBridge.HIDHelper.plist' and src.parent == root and failure in ['move', 'restore', 'kill', 'rollback-cleanup']:
        if failure == 'kill': os.kill(os.getppid(), signal.SIGKILL)
        sys.exit(12)
    if not dst.exists(): src.rename(dst)
elif name == 'rm':
    for arg in args[1:]:
        path = safe(arg)
        if path.is_dir():
            if failure == 'cleanup': sys.exit(12)
            shutil.rmtree(path)
        else:
            path.unlink(missing_ok=True)
            if failure == 'rollback-cleanup' and path.name == 'was-running':
                os.kill(os.getppid(), signal.SIGKILL)
else:
    sys.exit(64)
'''


@unittest.skipUnless(sys.platform == 'darwin', 'Requires macOS PlistBuddy and BSD stat')
class UninstallRecoveryTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="wmb-uninstall-")
        self.addCleanup(directory.cleanup)
        self.root = root = Path(directory.name).resolve()
        self.helper = helper = root / "helper"
        helper.mkdir(mode=0o755)
        self.pending = helper / ".remove-recovery"
        self.daemon = root / (LABEL + ".plist")
        self.daemon.write_bytes(plistlib.dumps({"Label": LABEL}))
        self.driver = root / "shared.plist"
        self.driver.write_text("shared")
        self.pin = helper / "controller.plist"
        self.pin.write_bytes(plistlib.dumps({"CDHash": b"fixture"}))
        self.runtime = helper / "WindowsMacBridge.app"
        (self.runtime / "Contents").mkdir(parents=True)
        (self.runtime / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.WindowsMacBridge"}))
        (helper / "unrelated").write_text("preserve")
        (root / "running").touch()
        self.script = root / "UninstallBackend.sh"
        for filename in ["DriverTransaction.sh", "UninstallBackend.sh"]:
            text = (INSTALLER / filename).read_text()
            for before, after in [
                ('"$EUID" -eq 0', '1 -eq 1'),
                ("'/Library/Application Support/WindowsMacBridge'", shlex.quote(str(helper))),
                ("'/Library/LaunchDaemons/local.WindowsMacBridge.HIDHelper.plist'", shlex.quote(str(self.daemon))),
                ("/private/var/run/local.WindowsMacBridge.transaction", str(root / "transaction.lock")),
                ("/bin/sync", "/usr/bin/true"),
                ("/usr/bin/codesign", "/usr/bin/false"),
            ]:
                text = text.replace(before, after)
            for name in ["/usr/bin/stat", "/bin/launchctl", "/usr/bin/find", "/bin/mv", "/bin/rm"]:
                stub = root / Path(name).name
                stub.write_text(STUB)
                stub.chmod(0o700)
                # Do not replace /bin/rmdir.
                text = text.replace(name + " ", str(stub) + " ")
            self.assertNotIn("/private/var/run", text)
            self.assertNotIn("/Library/LaunchDaemons/", text)
            (root / filename).write_text(text)
        runner = root / "DriverProcessRunner"
        runner.write_text(STUB)
        runner.chmod(0o700)

    def remove(self, failure=""):
        result = subprocess.run(["/bin/bash", str(self.script)], capture_output=True, text=True, timeout=30,
                                env=dict(os.environ, WMB_TEST_ROOT=str(self.root), FAILURE=failure))
        self.assertEqual(self.driver.read_text(), "shared")
        self.assertEqual((self.helper / "unrelated").read_text(), "preserve")
        return result

    def test_pending_journal_prevents_service_or_file_mutation(self):
        journal = self.helper / ".install-recovery"
        journal.write_text("protected recovery")
        self.assertEqual(self.remove().returncode, 22)
        self.assertFalse((self.root / "services").exists())
        self.assertEqual(journal.read_text(), "protected recovery")
        self.assertTrue(self.daemon.exists() and self.pin.exists())

    def test_unknown_service_and_failed_lock_and_late_unsafe_object_block_removal(self):
        for failure in ["busy", "unknown"]:
            result = self.remove(failure)
            self.assertEqual(result.returncode, 22, result.stderr)
            self.assertTrue(self.pin.exists() and (self.root / "running").exists())
        (self.runtime / "link").symlink_to(self.driver)
        self.assertEqual(self.remove().returncode, 22)
        self.assertTrue(self.pin.exists() and (self.root / "running").exists())

    def test_removal_then_no_components(self):
        result = self.remove()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(path.exists() for path in [self.pin, self.runtime, self.daemon, self.pending]))
        self.assertEqual(self.remove().returncode, 20)

    def test_mid_removal_failure_rolls_back_pin_and_service(self):
        result = self.remove("move")
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertTrue(self.pin.exists() and self.runtime.exists() and (self.root / "running").exists())
        self.assertFalse(self.pending.exists())

    def test_interrupted_or_failed_restore_uses_next_removal_only_for_recovery(self):
        for failure, expected in [("kill", -9), ("restore", 24)]:
            result = self.remove(failure)
            self.assertEqual(result.returncode, expected, result.stderr)
            self.assertTrue(self.pending.exists())
            result = self.remove()
            self.assertEqual(result.returncode, 23, result.stderr)
            self.assertTrue(self.pin.exists() and (self.root / "running").exists())
            self.assertFalse(self.pending.exists())

    def test_kill_after_rollback_before_removing_the_empty_journal_is_recoverable(self):
        self.assertEqual(self.remove("rollback-cleanup").returncode, -9)
        self.assertTrue(self.pending.is_dir())
        self.assertFalse((self.pending / "prepared").exists())
        self.assertTrue(self.pin.exists() and self.runtime.exists() and (self.root / "running").exists())
        self.assertEqual(self.remove().returncode, 23)
        self.assertFalse(self.pending.exists())
        self.assertTrue(self.pin.exists() and self.runtime.exists() and (self.root / "running").exists())

    def test_partial_cleanup_is_reported_and_idempotent(self):
        self.assertEqual(self.remove("cleanup").returncode, 25)
        self.assertTrue((self.pending / "committed").exists())
        self.assertEqual(self.remove().returncode, 0)
        self.assertFalse(self.pending.exists() or self.runtime.exists())

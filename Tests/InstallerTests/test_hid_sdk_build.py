from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest
ROOT = Path(__file__).resolve().parents[2]
class SDKBuildTests(unittest.TestCase):
    def make_checkout(self, root, cache, checksum):
        scripts = root/'scripts'
        scripts.mkdir(parents=True)
        (root/'Tools/HIDBackend').mkdir(parents=True)
        script = (ROOT/'scripts/prepare-hid-backend.sh').read_text().replace(
            'bridge_cache="$HOME/Library/Caches/WindowsMacBridge/HIDSDK/$bridge_revision"', f'bridge_cache="{cache}"')
        entry = scripts/'prepare-hid-backend.sh'
        entry.write_text(re.sub(r'^bridge_checksum=[0-9a-f]+$', 'bridge_checksum='+checksum, script, flags=re.MULTILINE))
        shutil.copy2(ROOT/'scripts/publish-hid-sdk.py', scripts/'publish-hid-sdk.py')
        return entry

    def test_verified_marker_does_not_bypass_archive_integrity(self):
        with tempfile.TemporaryDirectory(prefix='wmb-sdk-') as d:
            root = Path(d); (root/'scripts').mkdir(); (root/'Tools/HIDBackend').mkdir(parents=True)
            cache = root/'cache'; cache.mkdir(); (cache/'verified').write_text('old marker')
            (cache/'source.tar.gz').write_bytes(b'tampered archive')
            script = (ROOT/'scripts/prepare-hid-backend.sh').read_text().replace(
                'bridge_cache="$HOME/Library/Caches/WindowsMacBridge/HIDSDK/$bridge_revision"',
                f'bridge_cache="{cache}"')
            (root/'scripts/prepare-hid-backend.sh').write_text(script)
            result = subprocess.run(['/bin/bash',str(root/'scripts/prepare-hid-backend.sh')], capture_output=True,text=True,
                env=dict(os.environ, WMB_HID_SDK_ARCHIVE=str(cache/'source.tar.gz')))
            self.assertNotEqual(result.returncode,0)
            self.assertIn('checksum mismatch',result.stderr)
            self.assertFalse((root/'Tools/HIDBackend/SDK').exists())

    def test_retry_replaces_old_partial_cache_only_after_verified_download(self):
        with tempfile.TemporaryDirectory(prefix='wmb-sdk-retry-') as directory:
            root = Path(directory)
            cache = root/'cache'; cache.mkdir()
            archive = cache/'source.tar.gz'; archive.write_bytes(b'interrupted by an older script')
            sdk = root/'sdk-test-contents'
            for subdirectory in ['include', 'dist', 'vendor/vendor/include']:
                (sdk/subdirectory).mkdir(parents=True)
            (sdk/'LICENSE.md').write_text('test fixture')
            download = root/'fixture.tar.gz'
            with tarfile.open(download, 'w:gz') as tar:
                tar.add(sdk, arcname='sdk')
            checksum = hashlib.sha256(download.read_bytes()).hexdigest()
            entry = self.make_checkout(root, cache, checksum)
            (root/'scripts/prepare-hid-sdk.py').write_text('import pathlib, sys\npathlib.Path(sys.argv[2]).mkdir()\n')
            curl = root/'curl'
            curl.write_text('''#!/bin/bash
if [[ ! -e "$WMB_TEST_CURL_TRACE" ]]; then
    printf 'attempt 1\\n' > "$WMB_TEST_CURL_TRACE"
    printf 'partial body' > "${@: -1}"
    exit 18
fi
printf 'attempt 2\\n' >> "$WMB_TEST_CURL_TRACE"
cp "$WMB_TEST_CURL_DOWNLOAD" "${@: -1}"
''')
            curl.chmod(0o755)
            trace = root/'trace'
            env = dict(os.environ, PATH=str(root)+os.pathsep+os.environ['PATH'], WMB_HID_SDK_ARCHIVE='',
                       WMB_TEST_CURL_TRACE=str(trace), WMB_TEST_CURL_DOWNLOAD=str(download))
            first = subprocess.run(['/bin/bash', str(entry)], env=env, capture_output=True,text=True)
            self.assertEqual(first.returncode,18,first.stderr)
            self.assertEqual(archive.read_bytes(),b'interrupted by an older script')
            self.assertEqual(list(cache.glob('.archive.*')),[])
            second = subprocess.run(['/bin/bash', str(entry)], env=env, capture_output=True,text=True)
            self.assertEqual(second.returncode,0,second.stderr)
            self.assertEqual(trace.read_text().splitlines(),['attempt 1','attempt 2'])
            self.assertEqual(archive.read_bytes(),download.read_bytes())
            self.assertTrue((root/'Tools/HIDBackend/SDK/include').is_dir())

    def test_switching_home_requires_a_managed_link_and_checks_both_links_first(self):
        with tempfile.TemporaryDirectory(prefix='wmb-sdk-home-') as directory:
            root = Path(directory)
            package = root/'checkout'; package.mkdir()
            sdk, override = package/'SDK', package/'SDKOverride'
            adapter = root/'adapter.py'; adapter.write_bytes(b'fixture')
            suffix = Path('Library/Caches/WindowsMacBridge/HIDSDK') / ('a' * 40)
            first, second, foreign = (root/name/suffix for name in ('first', 'second', 'foreign'))

            def prepare(cache, success=True):
                cache.mkdir(parents=True, exist_ok=True)
                with tempfile.TemporaryDirectory(dir=cache) as stage:
                    for name in ('source', 'bounded-include'):
                        (Path(stage)/name).mkdir()
                    result = subprocess.run(['python3', str(ROOT/'scripts/publish-hid-sdk.py'),
                                             stage, str(cache), str(package), str(adapter)],
                                            capture_output=True, text=True)
                if success:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    for link in (sdk, override):
                        self.assertEqual(Path(os.readlink(link)).parent, cache)
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn('points elsewhere', result.stderr)

            # A matching revision in an unrelated HOME is not evidence of ownership.
            keep = foreign/'source/include/keep.h'
            keep.parent.mkdir(parents=True); keep.write_bytes(b'foreign')
            sdk.symlink_to(foreign/'source')
            prepare(first, success=False)
            self.assertEqual(os.readlink(sdk), str(foreign/'source'))
            self.assertEqual(keep.read_bytes(), b'foreign')
            self.assertFalse(override.is_symlink())
            sdk.unlink()

            # A legacy link into a removed HOME remains recoverable.
            sdk.symlink_to(root/'gone'/suffix/'source')
            prepare(first)
            prepare(second)
            prepare(first)
            shutil.rmtree(root/'first')
            prepare(second)

            # Replacing either link invalidates its previously recorded identity.
            sdk.unlink(); sdk.symlink_to(foreign/'source')
            prepare(first, success=False)
            self.assertEqual(os.readlink(sdk), str(foreign/'source'))
            self.assertEqual(keep.read_bytes(), b'foreign')
            sdk.unlink()
            prepare(second)
            original = os.readlink(sdk)
            override.unlink(); override.symlink_to(foreign/'bounded-include')
            prepare(first, success=False)
            self.assertEqual(os.readlink(sdk), original)
            self.assertEqual(os.readlink(override), str(foreign/'bounded-include'))

    def test_another_checkout_can_read_the_previous_sdk_until_publication(self):
        with tempfile.TemporaryDirectory(prefix='wmb-sdk-publish-') as directory:
            root = Path(directory)
            cache = root/'cache'
            contents = root/'fixture'
            for name in ['include', 'dist', 'vendor/vendor/include']:
                (contents/name).mkdir(parents=True)
            (contents/'include/pinned.h').write_text('upstream')
            (contents/'LICENSE.md').touch()
            archive = root/'verified.tar.gz'
            with tarfile.open(archive, 'w:gz') as tar:
                tar.add(contents, arcname='sdk')
            checksum = hashlib.sha256(archive.read_bytes()).hexdigest()
            first = self.make_checkout(root/'first', cache, checksum)
            second = self.make_checkout(root/'second', cache, checksum)
            adapter = """from pathlib import Path
import sys
output = Path(sys.argv[2])
output.mkdir()
(output/'ready.h').write_text('complete')
"""
            (first.parent/'prepare-hid-sdk.py').write_text(adapter)
            env = dict(os.environ, WMB_HID_SDK_ARCHIVE=str(archive))
            live = first.parent.parent/'Tools/HIDBackend'
            (live/'SDK').symlink_to(cache/'source')
            (live/'SDKOverride').symlink_to(cache/'bounded-include')
            subprocess.run(['/bin/bash', str(first)], env=env, capture_output=True, check=True)
            def check_live_headers():
                self.assertEqual((live/'SDK/include/pinned.h').read_text(), 'upstream')
                self.assertEqual((live/'SDKOverride/ready.h').read_text(), 'complete')
            check_live_headers()
            pinned = live/'SDK/include/pinned.h'
            adapted = live/'SDKOverride/ready.h'
            original_inodes = (pinned.stat().st_ino, adapted.stat().st_ino)
            # Probe through the first checkout's links while the second is still preparing.
            probe = f"from pathlib import Path\nlive = Path({str(live)!r})\n"
            probe += "assert (live/'SDK/include/pinned.h').read_text() == 'upstream'\n"
            probe += "assert (live/'SDKOverride/ready.h').read_text() == 'complete'\n"
            (second.parent/'prepare-hid-sdk.py').write_text(probe + "raise SystemExit(17)\n")
            failed = subprocess.run(['/bin/bash', str(second)], env=env, capture_output=True)
            self.assertEqual(failed.returncode, 17, failed.stderr)
            check_live_headers()
            (second.parent/'prepare-hid-sdk.py').write_text(probe + adapter)
            with ThreadPoolExecutor(max_workers=4) as pool:
                builds = [pool.submit(subprocess.run, ['/bin/bash', str(entry)], env=env, capture_output=True)
                          for entry in (first, second, first, second)]
                for build in builds:
                    result = build.result()
                    self.assertEqual(result.returncode, 0, result.stderr)
            check_live_headers()
            # Clang indexes #pragma once by file identity while it compiles.
            self.assertEqual((pinned.stat().st_ino, adapted.stat().st_ino), original_inodes)
            # The same path is repaired from the verified input if bytes differ.
            adapted.write_text('tampered')
            subprocess.run(['/bin/bash', str(first)], env=env, capture_output=True, check=True)
            check_live_headers()
            self.assertEqual(pinned.stat().st_ino, original_inodes[0])

    def test_optimized_python_still_rejects_header_shape_drift(self):
        with tempfile.TemporaryDirectory(prefix='wmb-header-') as d:
            root=Path(d); p=root/'include/pqrs/karabiner/driverkit/virtual_hid_device_service/client.hpp'
            p.parent.mkdir(parents=True); p.write_text('upstream incompatible header')
            result=subprocess.run(['python3',str(ROOT/'scripts/prepare-hid-sdk.py'),str(root/'include'),str(root/'out')],
                env=dict(os.environ,PYTHONOPTIMIZE='1'),capture_output=True,text=True)
            self.assertNotEqual(result.returncode,0)
            self.assertIn('shape changed',result.stderr)

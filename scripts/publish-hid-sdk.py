"""Publish complete pinned SDK trees without interrupting concurrent macOS builds."""
import ctypes
import errno
import fcntl
import filecmp
import hashlib
import os
from pathlib import Path
import re
import sys
import tempfile


def same_tree(staged: Path, destination: Path) -> bool:
    if destination.is_symlink() or not destination.is_dir():
        return False
    expected = sorted(staged.iterdir())
    current = sorted(destination.iterdir())
    if [entry.name for entry in expected] != [entry.name for entry in current]:
        return False
    for entry, installed in zip(expected, current):
        if entry.is_symlink():
            if not installed.is_symlink() or os.readlink(entry) != os.readlink(installed):
                return False
        elif installed.is_symlink():
            return False
        elif entry.is_dir():
            if not same_tree(entry, installed):
                return False
        elif not installed.is_file() or not filecmp.cmp(entry, installed, shallow=False):
            return False
    return True


def publish(staged: Path, destination: Path) -> None:
    # Compilers need stable file identities for #pragma once during an entire build.
    if same_tree(staged, destination):
        return
    try:
        staged.rename(destination)
        return
    except OSError as error:
        if error.errno not in (errno.EEXIST, errno.ENOTEMPTY):
            raise

    # rename cannot replace a populated directory. On macOS RENAME_SWAP moves
    # the old tree into our private staging directory for the caller to clean up.
    rename_swap = 0x00000002
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(os.fsencode(staged), os.fsencode(destination), rename_swap) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(destination))


def link_sdk(link: Path, destination: Path, legacy: Path) -> None:
    try:
        link.symlink_to(destination)
        return
    except FileExistsError:
        pass
    if not link.is_symlink():
        raise SystemExit(f"Existing {link} points elsewhere")
    previous = Path(os.readlink(link))
    if previous == destination:
        return
    generated_override = link.name == 'SDKOverride' and previous.parent == legacy.parent and re.fullmatch(
        r'bounded-include-[0-9a-f]{64}', previous.name)
    if previous != legacy and not generated_override:
        raise SystemExit(f"Existing {link} points elsewhere")
    # Migrate only symlinks managed by this script. Readers always see a complete target.
    with tempfile.TemporaryDirectory(prefix='.sdk-link.', dir=link.parent) as directory:
        staged_link = Path(directory)/link.name
        staged_link.symlink_to(destination)
        staged_link.replace(link)


if __name__ == '__main__':
    stage, cache, package, adapter = map(Path, sys.argv[1:])
    source = cache/'verified-source'
    adapter_hash = hashlib.sha256(adapter.read_bytes()).hexdigest()
    override = cache/f'bounded-include-{adapter_hash}'
    with (cache/'.publish.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        publish(stage/'source', source)
        publish(stage/'bounded-include', override)
        link_sdk(package/'SDK', source, cache/'source')
        link_sdk(package/'SDKOverride', override, cache/'bounded-include')

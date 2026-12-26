"""Publish complete pinned SDK trees without interrupting concurrent macOS builds."""
import ctypes
import errno
import fcntl
import filecmp
import hashlib
import os
from pathlib import Path
import re
import stat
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


def receipt_path(link: Path) -> Path:
    return link.with_name(f'.{link.name}.wmb-link')


def link_receipt(link: Path) -> bytes:
    # Bind the checkout-local record to this symlink, not to its target's
    # contents. Replacing a link invalidates its record even after a HOME move.
    info = link.lstat()
    identity = f'{info.st_dev}:{info.st_ino}:{info.st_mtime_ns}:'.encode()
    digest = hashlib.sha256(identity + os.fsencode(os.readlink(link))).hexdigest()
    return b'wmb-link-v1 ' + digest.encode() + b'\n'


def read_receipt(link: Path):
    path = receipt_path(link)
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if stat.S_ISREG(info.st_mode) and info.st_size <= 128:
        with path.open('rb') as stream:
            data = stream.read(129)
        if re.fullmatch(rb'wmb-link-v1 [0-9a-f]{64}\n', data):
            return data
    raise SystemExit(f'Unexpected SDK link record: {path}')


def managed_link(link: Path, cache: Path) -> bool:
    receipt = read_receipt(link)
    if not link.is_symlink():
        return not link.exists()
    previous = Path(os.readlink(link))
    if link.name == 'SDK':
        if previous.name not in ('source', 'verified-source'):
            return False
    elif link.name != 'SDKOverride' or not re.fullmatch(r'bounded-include(?:-[0-9a-f]{64})?', previous.name):
        return False
    if previous.parent == cache:
        return True
    suffix = ('Library', 'Caches', 'WindowsMacBridge', 'HIDSDK', cache.name)
    if (not re.fullmatch(r'[0-9a-f]{40}', cache.name)
            or not all(path.is_absolute() and '..' not in path.parts and path.parts[-5:] == suffix
                       for path in (previous.parent, cache))):
        return False
    if receipt is not None:
        return receipt == link_receipt(link)
    # Before receipts existed, a removed HOME could leave a dangling link.
    # A missing target inside an existing HOME is not proof of ownership.
    try:
        previous.parents[len(suffix)].lstat()
    except FileNotFoundError:
        return True
    except OSError:
        return False
    return False


def link_sdk(link: Path, destination: Path) -> None:
    if not managed_link(link, destination.parent):
        raise SystemExit(f"Existing {link} points elsewhere")
    with tempfile.TemporaryDirectory(prefix='.sdk-link.', dir=link.parent) as directory:
        if not link.is_symlink():
            link.symlink_to(destination)
        elif Path(os.readlink(link)) != destination:
            staged_link = Path(directory)/link.name
            staged_link.symlink_to(destination)
            if not link.is_symlink() or not managed_link(link, destination.parent):
                raise SystemExit(f"Existing {link} changed during publication")
            staged_link.replace(link)
        expected = link_receipt(link)
        if Path(os.readlink(link)) != destination:
            raise SystemExit(f"Existing {link} changed during publication")
        if read_receipt(link) == expected:
            return
        record = Path(directory)/'record'
        record.write_bytes(expected)
        record.replace(receipt_path(link))


if __name__ == '__main__':
    stage, cache, package, adapter = map(Path, sys.argv[1:])
    source = cache/'verified-source'
    adapter_hash = hashlib.sha256(adapter.read_bytes()).hexdigest()
    override = cache/f'bounded-include-{adapter_hash}'
    with (cache/'.publish.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        publish(stage/'source', source)
        publish(stage/'bounded-include', override)
        # The cache lock is per HOME. Serialize link updates in this checkout too.
        with Path(__file__).open('rb') as checkout:
            fcntl.flock(checkout, fcntl.LOCK_EX)
            links = ((package/'SDK', source), (package/'SDKOverride', override))
            for link, _ in links:
                if not managed_link(link, cache):
                    raise SystemExit(f"Existing {link} points elsewhere; inspect both SDK links before retrying")
            for link, destination in links:
                link_sdk(link, destination)

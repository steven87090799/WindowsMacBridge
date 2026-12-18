"""Publish a verified local archive last. Refuse replacement, including dangling symlinks."""
import hashlib
import os
from pathlib import Path
import sys


def publish(staged, final, ready=None, output=None):
    digest = hashlib.sha256()
    with staged.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    checksum = staged.with_name(staged.name + ".sha256")
    target = final.with_name(final.name + ".sha256")
    with checksum.open("x") as stream:
        print(f"{digest.hexdigest()}  {final.name}", file=stream)
    if os.path.lexists(final) or (output and os.path.lexists(output)):
        raise FileExistsError(final)
    os.link(checksum, target)
    moved = False
    try:
        if ready:
            output.parent.mkdir(parents=True, exist_ok=True)
            os.rename(ready, output)
            moved = True
        os.link(staged, final)
    except BaseException:
        if moved and not os.path.lexists(ready) and not os.path.lexists(final):
            os.rename(output, ready)
        if os.path.samefile(checksum, target):
            target.unlink()
        raise


if __name__ == "__main__":
    publish(*map(Path, sys.argv[1:]))

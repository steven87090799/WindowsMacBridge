#!/usr/bin/env python3
"""Check each extracted/mounted product. Never infer DMG contents from a ZIP."""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("sdk", ROOT / "scripts/verify-build-sdk.py")
sdk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sdk)
APP = "WindowsMacBridge.app"
IDENTIFIER = "local.WindowsMacBridge"
REQUIRED = ("CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion")
MAGIC = {bytes.fromhex(magic) for magic in ("cefaedfe", "cffaedfe", "feedface", "feedfacf",
                                            "cafebabe", "bebafeca", "cafebabf", "bfbafeca")}


def run(*args: str | Path) -> str:
    result = subprocess.run(args, capture_output=True, text=True, timeout=180)
    if result.returncode:
        raise RuntimeError(f"Failed {args[0]} ({result.returncode}): {result.stderr[-1500:]}")
    return result.stdout


def digest(path: Path) -> str:
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def check_metadata(info: dict, extension: dict, expected: dict, revision: str, flavor: str, team: str) -> None:
    if not re.fullmatch(r"[a-f0-9]{40}", revision):
        raise ValueError("A full checkout commit is required")
    if (info.get("CFBundleIdentifier") != IDENTIFIER or
            extension.get("CFBundleIdentifier") != IDENTIFIER + ".FinderSync" or
            info.get("WMBGitRevision") != revision or info.get("WMBSourceState") != "clean" or
            info.get("WMBDistribution") != flavor or flavor not in ("development", "public") or
            not info.get("WMBBuildDateUTC")):
        raise ValueError("Wrong app, extension, revision, source or distribution")
    if any(not expected.get(k) or info.get(k) != expected[k] or extension.get(k) != expected[k] for k in REQUIRED):
        raise ValueError("App, extension and source version/build/minOS mismatch")
    if flavor == "public":
        if not re.fullmatch("[A-Z0-9]{10}", team) or info.get("WMBPublisherTeamID") != team:
            raise ValueError("An independently configured publisher Team ID is required")
    elif info.get("WMBPublisherTeamID") or team:
        raise ValueError("Development packages must have no privileged publisher")


def signature(binary: Path, team: str) -> dict:
    run("/usr/bin/codesign", "--verify", "--strict", binary)
    details = subprocess.run(["/usr/bin/codesign", "-d", "--verbose=4", binary],
                             check=True, capture_output=True, text=True, timeout=30).stderr
    fields = dict(line.split("=", 1) for line in details.splitlines() if "=" in line)
    actual = fields.get("TeamIdentifier", "")
    if not fields.get("CDHash") or not re.search(r"^CodeDirectory .*flags=.*\([^)]*\bruntime\b", details, re.M):
        raise ValueError(f"Missing code hash or hardened runtime: {binary.name}")
    if team:
        if actual != team or not fields.get("Timestamp") or "Authority=Developer ID Application:" not in details:
            raise ValueError(f"Missing signed distribution identity: {binary.name}")
    elif fields.get("Signature") != "adhoc":
        raise ValueError(f"Expected the isolated ad hoc validation configuration: {binary.name}")
    return {"team": actual, "cdhash": fields["CDHash"], "signing": fields.get("Signature", "Developer ID Application")}


def publisher(app: Path, team: str) -> None:
    requirement = ('=identifier "local.WindowsMacBridge" and anchor apple generic and '
                   'certificate 1[field.1.2.840.113635.100.6.2.6] exists and '
                   'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
                   f'certificate leaf[subject.OU] = "{team}" and notarized')
    run("/usr/bin/codesign", "--verify", "--strict", "-R", requirement, app)
    run("xcrun", "stapler", "validate", app)
    run("/usr/sbin/spctl", "--assess", "--type", "execute", app)


def inspect(app: Path, expected: dict, revision: str, version: str, flavor: str, team: str) -> dict:
    if app.is_symlink() or not app.is_dir():
        raise ValueError("Expected a regular App directory")
    contents = app / "Contents"
    extension = contents / "PlugIns/WindowsMacBridgeFinderSync.appex/Contents"
    resources = contents / "Resources"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    check_metadata(info, plistlib.loads((extension / "Info.plist").read_bytes()), expected, revision, flavor, team)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    if team:
        publisher(app, team)
    required = {"MacOS/WindowsMacBridge", "Helpers/WindowsMacBridgeRecovery",
                "PlugIns/WindowsMacBridgeFinderSync.appex/Contents/MacOS/WindowsMacBridgeFinderSync",
                "Resources/BackendPayload/DriverProcessRunner"}
    for operation in ["Install", "Uninstall"]:
        launcher = resources / f"LaunchEmbedded{operation}.sh"
        if digest(launcher) != info.get(f"WMB{operation}SHA256"):
            raise ValueError("Embedded launcher hash differs from sealed Info.plist")
        template = ROOT / "Resources/Installer"
        prefix = (template / "AppProcess.sh").read_bytes() if operation == "Install" else b""
        body = (template / launcher.name).read_bytes()
        if team:
            body = body.replace(b"@WMB_PUBLISHER_TEAM@", team.encode("ascii"))
        if launcher.read_bytes() != prefix + body:
            raise ValueError("Launcher does not match the checkout and configured publisher")
    for name in ("AppIcon.icns", "MenuBarIcon.png", "MenuBarPausedIcon.png", "UserGuide.md", "AcceptanceGuide.md",
                 "BackendPayload/InstallBackend.sh", "BackendPayload/UninstallBackend.sh",
                 "BackendPayload/DriverTransaction.sh", "BackendPayload/AppProcess.sh"):
        if not (resources / name).is_file():
            raise ValueError(f"Missing resource {name}")
    binaries = {}
    tree = hashlib.sha256()
    for path in sorted(contents.rglob("*")):
        if path.is_symlink():
            raise ValueError("Unexpected link inside App")
        if path.is_dir():
            continue
        if not path.is_file():
            raise ValueError("Unexpected non-file in App")
        name = path.relative_to(contents).as_posix()
        fingerprint = digest(path)
        tree.update((name + "\0" + fingerprint + "\0").encode())
        with path.open("rb") as stream:
            if stream.read(4) not in MAGIC:
                continue
        binaries[name] = {**sdk.verify_binary(path, version), **signature(path, team), "sha256": fingerprint}
    if not required.issubset(binaries):
        raise ValueError("Missing Mach-O components: " + str(sorted(required - binaries.keys())))
    # Only preverified, packaged offline commands are allowed. No GUI or input.
    main = contents / "MacOS/WindowsMacBridge"
    run(main, "--self-check")
    run(contents / "Helpers/WindowsMacBridgeRecovery", "--self-check")
    if json.loads(run(main, "--resource-self-check")).get("loaded_ocr_frameworks") != []:
        raise ValueError("Unexpected resource check")
    return {"commit": info["WMBGitRevision"], "source_state": info["WMBSourceState"],
            "version": info["CFBundleShortVersionString"], "build": info["CFBundleVersion"],
            "build_date_utc": info["WMBBuildDateUTC"], "minimum_macos": info["LSMinimumSystemVersion"],
            "architecture": binaries["MacOS/WindowsMacBridge"]["architecture"],
            "signing": binaries["MacOS/WindowsMacBridge"]["signing"],
            "notarization": "validated" if team else "not-checked-development",
            "distribution": flavor, "content_sha256": tree.hexdigest(), "binaries": binaries}


def compare(zip_app: dict, dmg_app: dict) -> None:
    if zip_app != dmg_app:
        raise ValueError("ZIP and DMG do not contain identical verified app content and metadata")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zip", type=Path, required=True)
    parser.add_argument("--dmg", type=Path, required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--sdk", required=True)
    parser.add_argument("--distribution", choices=["development", "public"], required=True)
    parser.add_argument("--team", default="")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    expected = plistlib.loads((ROOT / "Resources/Info.plist").read_bytes())
    suffix = f"-build.{expected['CFBundleVersion']}-{args.revision[:12]}-{args.distribution}"
    files = {}
    for artifact, ending in [(args.zip, "-app-macos-arm64.zip"), (args.dmg, "-macos-arm64.dmg")]:
        if not artifact.name.endswith(suffix + ending) or artifact.is_symlink():
            raise ValueError("Package name must include the build, revision and distribution")
        checksum = digest(artifact)
        if artifact.with_name(artifact.name + ".sha256").read_text().strip() != checksum + "  " + artifact.name:
            raise ValueError("Mismatched checksum sidecar")
        files[artifact.name] = checksum
    with tempfile.TemporaryDirectory(prefix="wmb-archive-") as scratch:
        zip_root, mount = Path(scratch) / "zip", Path(scratch) / "mount"
        run("/usr/bin/ditto", "-x", "-k", args.zip, zip_root)
        zip_report = inspect(zip_root / APP, expected, args.revision, args.sdk, args.distribution, args.team)
        run("/usr/bin/hdiutil", "verify", args.dmg)
        if args.distribution == "public":
            requirement = ('=identifier "local.WindowsMacBridge.DiskImage" and anchor apple generic and '
                           'certificate 1[field.1.2.840.113635.100.6.2.6] exists and '
                           'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
                           f'certificate leaf[subject.OU] = "{args.team}" and notarized')
            run("/usr/bin/codesign", "--verify", "--strict", "-R", requirement, args.dmg)
            run("xcrun", "stapler", "validate", args.dmg)
            run("/usr/sbin/spctl", "--assess", "--type", "open", "--context", "context:primary-signature", args.dmg)
        mount.mkdir()
        run("/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, args.dmg)
        try:
            dmg_report = inspect(mount / APP, expected, args.revision, args.sdk, args.distribution, args.team)
        finally:
            run("/usr/bin/hdiutil", "detach", mount)
        compare(zip_report, dmg_report)
    if any(digest(path) != files[path.name] for path in (args.zip, args.dmg)):
        raise ValueError("Archive changed during verification")
    report = {**zip_report, "sha256": files, "verified_contents": {"zip": zip_report, "dmg": dmg_report}}
    with args.output.open("x") as stream:
        json.dump(report, stream, indent=2, sort_keys=True)
        stream.write("\n")


if __name__ == "__main__":
    main()

#!/bin/bash
# Drag the selected App into Applications. A single-App bundle may include its
# background payload; users never install its components separately.
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"
source "$task_root/scripts/build-environment.sh"
bridge_path_file="${BRIDGE_APP_PATH_FILE:-build/SINGLE_APP_PATH.txt}"
[[ -f "$bridge_path_file" ]] || { echo 'Build the App first.' >&2; exit 1; }
bridge_app="$(cat "$bridge_path_file")"
codesign --verify --strict "$bridge_app"
[[ -f "$bridge_app/Contents/Resources/BackendPayload/InstallBackend.sh" ]] || { echo 'DMG requires the complete single App.' >&2; exit 1; }
source scripts/distribution.sh
bridge_package_identity "$bridge_app"
if [[ "$bridge_distribution" == public ]]; then bridge_check_publisher "$bridge_app"; fi
bridge_name="WindowsMacBridge-$bridge_release-macos-arm64"
bridge_output="$task_root/build/download/$bridge_name.dmg"
[[ ! -e "$bridge_output" && ! -e "$bridge_output.sha256" ]] || { echo 'DMG output exists; left unchanged.' >&2; exit 1; }
mkdir -p "$task_root/build/download"
bridge_stage="$(mktemp -d "$task_root/build/download/.drag-install.XXXXXX")"
trap 'rm -rf "$bridge_stage"' EXIT
mkdir -p "$bridge_stage/Volume" "$task_root/build/download"
ditto --noextattr --norsrc "$bridge_app" "$bridge_stage/Volume/WindowsMacBridge.app"
ln -s /Applications "$bridge_stage/Volume/Applications"
cp Resources/DragInstall.txt "$bridge_stage/Volume/開始使用.txt"
codesign --verify --strict "$bridge_stage/Volume/WindowsMacBridge.app"
echo 'Creating drag-install DMG'
hdiutil create -volname WindowsMacBridge -srcfolder "$bridge_stage/Volume" \
    -format UDZO "$bridge_stage/$bridge_name.dmg"
if [[ "$bridge_distribution" == public ]]; then
    /usr/bin/codesign --force --timestamp --sign "$CODE_SIGN_IDENTITY" --identifier local.WindowsMacBridge.DiskImage "$bridge_stage/$bridge_name.dmg"
    bridge_notarize "$bridge_stage/$bridge_name.dmg" "$bridge_stage/$bridge_name.dmg" "$bridge_stage/notary.json"
    /usr/bin/codesign --verify --strict "$bridge_stage/$bridge_name.dmg"
    /usr/sbin/spctl --assess --type open --context context:primary-signature "$bridge_stage/$bridge_name.dmg"
fi
echo 'Verifying drag-install DMG'
hdiutil verify "$bridge_stage/$bridge_name.dmg"
python3 scripts/publish-archive.py "$bridge_stage/$bridge_name.dmg" "$bridge_output"
printf '%s\n' "$bridge_output" > build/DMG_PATH.txt
printf 'Packaged drag-install App (not installed): %s\n' "$bridge_output"

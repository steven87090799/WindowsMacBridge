#!/bin/bash
set -euo pipefail
bridge_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$bridge_root"
task_root="$bridge_root"
source scripts/build-environment.sh
bridge_app="$(cat build/APP_PATH.txt)"
bridge_sdk="$bridge_root/Tools/HIDBackend/SDK"
source scripts/distribution.sh
bridge_package_identity "$bridge_app"
bridge_stage="$(/usr/bin/mktemp -d "$task_scratch/Artifacts/.single-app.XXXXXX")"
bridge_archive_dir=''
trap '/bin/rm -rf "$bridge_stage"; if [[ -n "$bridge_archive_dir" ]]; then /bin/rm -rf "$bridge_archive_dir"; fi' EXIT
bridge_single_app="$bridge_stage/WindowsMacBridge.app"
/usr/bin/ditto --noextattr --norsrc "$bridge_app" "$bridge_single_app"
bridge_payload="$bridge_single_app/Contents/Resources/BackendPayload"
[[ ! -e "$bridge_payload" ]] || { echo 'Build a fresh App before embedding its payload.' >&2; exit 1; }
/bin/mkdir -p "$bridge_payload/Driver" "$bridge_payload/Licenses"
bridge_rollback_pkg="$HOME/Library/Caches/WindowsMacBridge/DriverRollback/Karabiner-DriverKit-VirtualHIDDevice-7.3.0.pkg"
bridge_rollback_cache="$(dirname "$bridge_rollback_pkg")"
mkdir -p "$bridge_rollback_cache"
if [[ ! -f "$bridge_rollback_pkg" ]]; then
    bridge_rollback_download="$(mktemp "$bridge_rollback_cache/.download.XXXXXX")"
    if ! curl --fail --location --proto '=https' --tlsv1.2 --max-time 120 \
        https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/releases/download/v7.3.0/Karabiner-DriverKit-VirtualHIDDevice-7.3.0.pkg \
        -o "$bridge_rollback_download"; then rm -f "$bridge_rollback_download"; exit 1; fi
    if [[ "$(shasum -a 256 "$bridge_rollback_download" | cut -d ' ' -f 1)" != 4ccd9b11628f4c319b17452927827a8313728fe60292e4f789ef4ba626e09ba0 ]]; then
        rm -f "$bridge_rollback_download"; echo 'Rollback package checksum mismatch.' >&2; exit 1
    fi
    mv "$bridge_rollback_download" "$bridge_rollback_pkg"
fi
[[ "$(shasum -a 256 "$bridge_rollback_pkg" | cut -d ' ' -f 1)" == 4ccd9b11628f4c319b17452927827a8313728fe60292e4f789ef4ba626e09ba0 ]] || exit 1
/usr/sbin/pkgutil --check-signature "$bridge_rollback_pkg"
[[ "$(/usr/bin/shasum -a 256 "$bridge_sdk/dist/Karabiner-DriverKit-VirtualHIDDevice-8.6.0.pkg" | /usr/bin/cut -d ' ' -f 1)" == ff8c7fdc5e25387c7805fc7509a0fa9cf98f69ba582704f717fddcae47424387 ]] || exit 1
[[ "$(/usr/bin/shasum -a 256 "$bridge_rollback_pkg" | /usr/bin/cut -d ' ' -f 1)" == 4ccd9b11628f4c319b17452927827a8313728fe60292e4f789ef4ba626e09ba0 ]] || exit 1
/bin/cp "$bridge_sdk/dist/Karabiner-DriverKit-VirtualHIDDevice-8.6.0.pkg" "$bridge_rollback_pkg" "$bridge_payload/Driver/"
/usr/bin/ditto Resources/Licenses "$bridge_payload/Licenses"
/usr/bin/ditto "$bridge_sdk/include" "$bridge_payload/Licenses/SDKHeaders"
/usr/bin/ditto "$bridge_sdk/vendor/vendor/include" "$bridge_payload/Licenses/VendorHeaders"
for bridge_file in InstallBackend.sh AppProcess.sh DriverTransaction.sh UninstallBackend.sh local.WindowsMacBridge.HIDHelper.plist local.WindowsMacBridge.VirtualHIDService.plist; do
    /bin/cp "Resources/Installer/$bridge_file" "$bridge_payload/"
done
bridge_sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
/usr/bin/clang -target arm64-apple-macos14.0 -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
    -Wl,-platform_version,macos,14.0,"$bridge_sdk_version" -O2 -Wall -Wextra -Werror Resources/Installer/DriverProcessRunner.c -o "$bridge_payload/DriverProcessRunner"
/usr/bin/xattr -dr com.apple.FinderInfo "$bridge_single_app" 2>/dev/null || true
/usr/bin/xattr -dr com.apple.ResourceFork "$bridge_single_app" 2>/dev/null || true
/usr/bin/codesign "${bridge_sign[@]}" "$bridge_payload/DriverProcessRunner"
/usr/bin/codesign "${bridge_sign[@]}" --entitlements Resources/AppEntitlements.plist "$bridge_single_app"
/usr/bin/codesign --verify --deep --strict "$bridge_single_app"
python3 scripts/verify-build-sdk.py "$bridge_sdk_version" "$bridge_payload/DriverProcessRunner"
if [[ "$bridge_distribution" == public ]]; then
    /usr/bin/ditto -c -k --noextattr --norsrc --keepParent "$bridge_single_app" "$bridge_stage/notary.zip"
    bridge_notarize "$bridge_stage/notary.zip" "$bridge_single_app" "$bridge_stage/notary.json"
    bridge_check_publisher "$bridge_single_app"
fi
bridge_output="$task_scratch/Artifacts/SingleApp/WindowsMacBridge-$bridge_release"
bridge_zip="$bridge_root/build/download/WindowsMacBridge-$bridge_release-app-macos-arm64.zip"
[[ ! -e "$bridge_output" && ! -e "$bridge_zip" && ! -e "$bridge_zip.sha256" ]] || { echo 'Output exists; use a fresh release version.' >&2; exit 1; }
/bin/mkdir -p "$bridge_root/build/download"
bridge_archive_dir="$(mktemp -d "$bridge_root/build/download/.single-app.XXXXXX")"
bridge_staged_zip="$bridge_archive_dir/$(basename "$bridge_zip")"
/usr/bin/ditto -c -k --noextattr --norsrc --keepParent "$bridge_single_app" "$bridge_staged_zip"
/usr/bin/unzip -tq "$bridge_staged_zip"
mkdir "$bridge_stage/ready"
mv "$bridge_single_app" "$bridge_stage/ready/WindowsMacBridge.app"
python3 scripts/publish-archive.py "$bridge_staged_zip" "$bridge_zip" "$bridge_stage/ready" "$bridge_output"
printf '%s\n' "$bridge_output/WindowsMacBridge.app" > build/SINGLE_APP_PATH.txt
printf '%s\n' "$bridge_zip" > build/SINGLE_APP_RELEASE_PATH.txt
printf 'Single App: %s\n' "$bridge_zip"

#!/bin/bash
set -euo pipefail
bridge_root="$(cd "$(dirname "$0")/.." && pwd)"
bridge_revision=ba98de7fae2d529b9debe82890765dc66246f4ff
bridge_checksum=a682e6a6afa1f06014e8065bde1adf42da1f1eaf81cc9a95943a2337581f667f
bridge_cache="$HOME/Library/Caches/WindowsMacBridge/HIDSDK/$bridge_revision"
bridge_sdk="$bridge_cache/source"
bridge_package="$bridge_root/Tools/HIDBackend"
mkdir -p "$bridge_cache"
bridge_archive="$bridge_cache/source.tar.gz"
bridge_archive_stage=''
bridge_sdk_stage=''
bridge_cleanup() {
    if [[ -n "$bridge_archive_stage" ]]; then rm -f "$bridge_archive_stage"; fi
    if [[ -n "$bridge_sdk_stage" ]]; then rm -rf "$bridge_sdk_stage"; fi
}
trap bridge_cleanup EXIT
bridge_archive_valid() {
    local bridge_actual
    bridge_actual="$(shasum -a 256 "$1" | cut -d ' ' -f 1)" && [[ "$bridge_actual" == "$bridge_checksum" ]]
}
bridge_require_valid_archive() {
    if ! bridge_archive_valid "$1"; then
        echo 'VirtualHID SDK checksum mismatch; nothing was built or installed.' >&2
        return 1
    fi
}
bridge_supplied_archive="${WMB_HID_SDK_ARCHIVE:-}"
if [[ "$bridge_supplied_archive" == "$bridge_archive" ]]; then
    bridge_require_valid_archive "$bridge_archive"
elif [[ -n "$bridge_supplied_archive" ]] || [[ ! -f "$bridge_archive" ]] || ! bridge_archive_valid "$bridge_archive"; then
    bridge_archive_stage="$(mktemp "$bridge_cache/.archive.XXXXXX")"
    if [[ -n "$bridge_supplied_archive" ]]; then
        cp "$bridge_supplied_archive" "$bridge_archive_stage"
    else
        curl --fail --location --proto '=https' --tlsv1.2 --max-time 120 \
            "https://api.github.com/repos/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice/tarball/$bridge_revision" \
            -o "$bridge_archive_stage"
    fi
    bridge_require_valid_archive "$bridge_archive_stage"
    # Only verified bytes replace the cache, so interrupted transfers can be retried.
    mv -f "$bridge_archive_stage" "$bridge_archive"
    bridge_archive_stage=''
fi
# Reconstruct from verified bytes; a stale marker or edited cache cannot become build input.
bridge_sdk_stage="$(mktemp -d "$bridge_cache/.source-stage.XXXXXX")"
tar -xzf "$bridge_archive" -C "$bridge_sdk_stage" --strip-components=1
if [[ -d "$bridge_sdk" ]]; then mv "$bridge_sdk" "$bridge_sdk_stage/old-source"; fi
mkdir -p "$bridge_sdk"
# ditto preserves archive structure while SDK always points to the same stable directory.
/usr/bin/ditto "$bridge_sdk_stage/include" "$bridge_sdk/include"
/usr/bin/ditto "$bridge_sdk_stage/dist" "$bridge_sdk/dist"
/usr/bin/ditto "$bridge_sdk_stage/vendor/vendor/include" "$bridge_sdk/vendor/vendor/include"
cp "$bridge_sdk_stage/LICENSE.md" "$bridge_sdk/LICENSE.md"
rm -rf "$bridge_cache/bounded-include"
if [ ! -e "$bridge_package/SDK" ] && [ ! -L "$bridge_package/SDK" ]; then
    ln -s "$bridge_sdk" "$bridge_package/SDK"
elif [ "$(readlink "$bridge_package/SDK")" != "$bridge_sdk" ]; then
    echo 'Existing SDK path differs; left unchanged.' >&2
    exit 1
fi
python3 "$bridge_root/scripts/prepare-hid-sdk.py" "$bridge_sdk/include" "$bridge_cache/bounded-include"
if [ ! -e "$bridge_package/SDKOverride" ] && [ ! -L "$bridge_package/SDKOverride" ]; then
    ln -s "$bridge_cache/bounded-include" "$bridge_package/SDKOverride"
elif [ "$(readlink "$bridge_package/SDKOverride")" != "$bridge_cache/bounded-include" ]; then
    echo 'Existing SDKOverride differs; left unchanged.' >&2; exit 1
fi

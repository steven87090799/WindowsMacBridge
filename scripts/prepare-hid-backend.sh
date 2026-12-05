#!/bin/bash
set -euo pipefail
bridge_root="$(cd "$(dirname "$0")/.." && pwd)"
bridge_revision=ba98de7fae2d529b9debe82890765dc66246f4ff
bridge_checksum=a682e6a6afa1f06014e8065bde1adf42da1f1eaf81cc9a95943a2337581f667f
bridge_cache="$HOME/Library/Caches/WindowsMacBridge/HIDSDK/$bridge_revision"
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
bridge_upstream="$bridge_sdk_stage/upstream"
bridge_prepared="$bridge_sdk_stage/source"
mkdir -p "$bridge_upstream" "$bridge_prepared/vendor/vendor"
tar -xzf "$bridge_archive" -C "$bridge_upstream" --strip-components=1
mv "$bridge_upstream/include" "$bridge_upstream/dist" "$bridge_upstream/LICENSE.md" "$bridge_prepared/"
mv "$bridge_upstream/vendor/vendor/include" "$bridge_prepared/vendor/vendor/"
bridge_adapter="$bridge_sdk_stage/prepare-hid-sdk.py"
cp "$bridge_root/scripts/prepare-hid-sdk.py" "$bridge_adapter"
python3 "$bridge_adapter" "$bridge_prepared/include" "$bridge_sdk_stage/bounded-include"
python3 "$bridge_root/scripts/publish-hid-sdk.py" "$bridge_sdk_stage" "$bridge_cache" "$bridge_package" "$bridge_adapter"

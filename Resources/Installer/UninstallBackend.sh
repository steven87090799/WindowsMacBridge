#!/bin/bash
# Only the signed, privately staged bootstrap may run this entrypoint.
set -euo pipefail
umask 077
[[ "$EUID" -eq 0 ]] || exit 77
bridge_payload="$(cd "$(/usr/bin/dirname "$0")" && pwd -P)"
source "$bridge_payload/DriverTransaction.sh"
bridge_lock_transaction "$bridge_payload" || exit 22
bridge_root='/Library/Application Support/WindowsMacBridge'
bridge_daemon='/Library/LaunchDaemons/local.WindowsMacBridge.HIDHelper.plist'
bridge_pending="$bridge_root/.remove-recovery"
bridge_label=local.WindowsMacBridge.HIDHelper
bridge_items=(BridgeHIDHelper controller.plist local.WindowsMacBridge.HIDHelper.plist BridgeHIDHelper.app WindowsMacBridge.app)
bridge_path() {
    if [[ "$1" == local.WindowsMacBridge.HIDHelper.plist ]]; then printf '%s' "$bridge_daemon"
    else printf '%s' "$bridge_root/$1"; fi
}
bridge_identity() { /usr/bin/stat -f '%d:%i' "$1" 2>/dev/null; }
bridge_protected() {
    local mode
    [[ ! -L "$1" && "$(/usr/bin/stat -f '%u' "$1")" == 0 ]] || return 1
    mode="$(/usr/bin/stat -f '%Lp' "$1")" || return 1
    [[ "$((8#$mode & 022))" == 0 ]]
}
bridge_preflight() {
    local item="$1" path="$2" expected unsafe
    bridge_protected "$path" || return 1
    case "$item" in
        *.app)
            [[ -d "$path" ]] || return 1
            unsafe="$(/usr/bin/find "$path" \( -type l -o ! -user root -o -perm -002 -o -perm -020 \) -print -quit)" || return 1
            [[ -z "$unsafe" ]] || return 1
            expected=local.WindowsMacBridge
            if [[ "$item" == BridgeHIDHelper.app ]]; then expected=local.WindowsMacBridge.HIDHelper; fi
            [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$path/Contents/Info.plist")" == "$expected" ]] || return 1
            ;;
        *)
            [[ -f "$path" && "$(/usr/bin/stat -f '%l' "$path")" == 1 ]] || return 1
            case "$item" in
                local.WindowsMacBridge.HIDHelper.plist)
                    [[ "$(/usr/libexec/PlistBuddy -c 'Print :Label' "$path")" == "$bridge_label" ]] || return 1 ;;
                controller.plist) /usr/libexec/PlistBuddy -c 'Print :CDHash' "$path" >/dev/null || return 1 ;;
                BridgeHIDHelper) /usr/bin/codesign --verify --strict -R '=identifier "local.WindowsMacBridge.HIDHelper"' "$path" || return 1 ;;
            esac
            ;;
    esac
}
bridge_move() {
    [[ ! -e "$2" && ! -L "$2" && ! -L "$1" && "$(bridge_identity "$1")" == "$3" ]] || return 1
    /bin/mv -n "$1" "$2" || return 1
    [[ ! -e "$1" && ! -L "$1" && "$(bridge_identity "$2")" == "$3" ]]
}
# A pre-commit failure restores only recorded objects, with no overwrites.
bridge_restore_removal() {
    local item path identity current service
    [[ -f "$bridge_pending/prepared" ]] || return 1
    for item in "${bridge_items[@]}"; do
        [[ -f "$bridge_pending/$item.identity" ]] || continue
        path="$(bridge_path "$item")"
        identity="$(/bin/cat "$bridge_pending/$item.identity")" || return 1
        [[ "$identity" =~ ^-?[0-9]+:[0-9]+$ ]] || return 1
        if [[ -e "$bridge_pending/$item" ]]; then
            bridge_move "$bridge_pending/$item" "$path" "$identity" || return 1
        else
            [[ ! -L "$path" && "$(bridge_identity "$path")" == "$identity" ]] || return 1
        fi
    done
    service="$(/bin/cat "$bridge_pending/was-running")" || return 1
    [[ "$service" == 1 || "$service" == 0 ]] || return 1
    current="$(bridge_service_state "$bridge_label")" || return 1
    if [[ "$service" == 1 && "$current" == 0 ]]; then
        /bin/launchctl bootstrap system "$bridge_daemon" || return 1
        [[ "$(bridge_service_state "$bridge_label")" == 1 ]] || return 1
    fi
}
bridge_cleanup_removal() {
    local item path
    if [[ -f "$bridge_pending/committed" ]]; then
        for item in "${bridge_items[@]}"; do
            path="$bridge_pending/$item"
            [[ -e "$path" || -L "$path" ]] || continue
            [[ ! -L "$path" && -f "$path.identity" && "$(bridge_identity "$path")" == "$(/bin/cat "$path.identity")" ]] || return 1
            /bin/rm -rf "$path" || return 1
        done
    fi
    # Once rollback has restored and verified the original state, retire
    # its intent before its metadata. A crash during cleanup must never try
    # to restore a second time from a half-deleted set of identity records.
    /bin/sync
    /bin/rm -f "$bridge_pending/prepared" || return 1
    /bin/sync
    for item in "${bridge_items[@]}"; do /bin/rm -f "$bridge_pending/$item.identity" || return 1; done
    /bin/rm -f "$bridge_pending/was-running" || return 1
    /bin/rm -f "$bridge_pending/committed" || return 1
    /bin/rmdir "$bridge_pending"
}
[[ ! -L "$bridge_root" && ! -L "$bridge_daemon" ]] || exit 22
[[ ! -e "$bridge_root/.install-recovery" && ! -L "$bridge_root/.install-recovery" ]] || exit 22
if [[ ! -e "$bridge_root" ]]; then
    [[ ! -e "$bridge_daemon" && "$(bridge_service_state "$bridge_label")" == 0 ]] || exit 22
    exit 20
fi
[[ -d "$bridge_root" ]] && bridge_protected "$bridge_root" || exit 22
if [[ -e "$bridge_pending" || -L "$bridge_pending" ]]; then
    [[ -d "$bridge_pending" ]] && bridge_protected "$bridge_pending" || exit 24
    bridge_unsafe="$(/usr/bin/find "$bridge_pending" -type l -print -quit)" || exit 24
    [[ -z "$bridge_unsafe" ]] || exit 24
    if [[ -f "$bridge_pending/committed" ]]; then
        bridge_cleanup_removal || exit 25
        exit 0
    fi
    if [[ -f "$bridge_pending/prepared" ]]; then bridge_restore_removal || exit 24; fi
    bridge_cleanup_removal || exit 24
    exit 23
fi

# Validate every target and the service before the first stop or move. Shared
# VirtualHID files, licenses, backups, user settings and unrelated files stay.
bridge_count=0
for item in "${bridge_items[@]}"; do
    path="$(bridge_path "$item")"
    [[ -e "$path" || -L "$path" ]] || continue
    bridge_preflight "$item" "$path" || exit 22
    [[ "$(/usr/bin/stat -f '%d' "$path")" == "$(/usr/bin/stat -f '%d' "$bridge_root")" ]] || exit 22
    bridge_count=$((bridge_count + 1))
done
bridge_running="$(bridge_service_state "$bridge_label")" || exit 22
[[ "$bridge_running" == 0 || -f "$bridge_daemon" ]] || exit 22
[[ "$bridge_count" -gt 0 ]] || exit 20

bridge_finish_removal() {
    local status=$?
    trap - EXIT
    if [[ -f "$bridge_pending/committed" ]]; then
        bridge_cleanup_removal || exit 25
        exit 0
    fi
    if [[ -f "$bridge_pending/prepared" ]]; then bridge_restore_removal || exit 24; fi
    bridge_cleanup_removal || exit 24
    if [[ "$status" == 22 ]]; then exit 22; fi
    exit 23
}
/bin/mkdir -m 700 "$bridge_pending" || exit 22
trap bridge_finish_removal EXIT
printf '%s\n' "$bridge_running" > "$bridge_pending/was-running"
for item in "${bridge_items[@]}"; do
    path="$(bridge_path "$item")"
    [[ -e "$path" ]] || continue
    bridge_preflight "$item" "$path" || exit 22
    bridge_identity "$path" > "$bridge_pending/$item.identity"
done
: > "$bridge_pending/prepared"
/bin/sync
if [[ "$bridge_running" == 1 ]]; then /bin/launchctl bootout system "$bridge_daemon"; fi
[[ "$(bridge_service_state "$bridge_label")" == 0 ]] || exit 22
for item in "${bridge_items[@]}"; do
    [[ -f "$bridge_pending/$item.identity" ]] || continue
    bridge_move "$(bridge_path "$item")" "$bridge_pending/$item" "$(/bin/cat "$bridge_pending/$item.identity")"
done
/bin/sync
: > "$bridge_pending/committed"
/bin/sync

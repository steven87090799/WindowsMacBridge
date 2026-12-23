#!/bin/bash
set -euo pipefail
umask 077
[[ "$#" == 1 || ( "$#" == 2 && "${2:-}" == --recover-only ) ]] || exit 64
# A development build has no publisher pin and never prompts for elevation.
[[ '@WMB_PUBLISHER_TEAM@' =~ ^[A-Z0-9]{10}$ ]] || exit 77
/usr/bin/codesign --verify --deep --strict "$1" || exit 77
/usr/bin/codesign --verify --strict -R '=identifier "local.WindowsMacBridge" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "@WMB_PUBLISHER_TEAM@" and notarized' "$1" || exit 77
bridge_source_app="$1"
[[ -d "$bridge_source_app/Contents/Resources/BackendPayload" ]] || exit 1
bridge_mode="${2:-install}"
bridge_phase=preflight
bridge_journal='/Library/Application Support/WindowsMacBridge/.install-recovery'
# Never retain raw administrator output or paths. No success/cancel logs.
# Use five bounded failure slots. A recovery journal has its own immutable
# evidence record, separate from rotation, until inspected by an administrator.
bridge_record_failure() {
    local folder="$HOME/Library/Logs/WindowsMacBridge/Installer" now path temp key
    /bin/mkdir -p "$folder" || return 1
    [[ ! -L "$folder" && -O "$folder" ]] || return 1
    now="$(/bin/date +%s)" || return 1
    if [[ -e "$bridge_journal" || -L "$bridge_journal" ]]; then
        key="$(/usr/bin/stat -f '%d-%i' "$bridge_journal")" || return 1
        [[ "$key" =~ ^-?[0-9]+-[0-9]+$ ]] || return 1
        path="$folder/recovery-$key.log"
        [[ ! -e "$path" && ! -L "$path" ]] || return 0
    else
        path="$folder/failure-$((now % 5)).log"
    fi
    [[ ! -L "$path" && ( ! -e "$path" || ( -f "$path" && -O "$path" ) ) ]] || return 1
    temp="$(/usr/bin/mktemp "$folder/.failure.XXXXXX")" || return 1
    if ! printf 'time=%s operation=%s phase=%s status=%s\n' "$now" "$bridge_mode" "$bridge_phase" "$1" > "$temp"; then
        /bin/rm -f "$temp"; return 1
    fi
    if [[ -n "${key:-}" ]]; then
        /bin/ln "$temp" "$path" || true
        /bin/rm -f "$temp"
    else
        /bin/mv -f "$temp" "$path" || { /bin/rm -f "$temp"; return 1; }
    fi
}
bridge_finish_setup() {
    local bridge_result=$? bridge_message
    trap - EXIT
    if [[ "$bridge_result" != 0 && "$bridge_result" != 21 ]]; then
        bridge_record_failure "$bridge_result" || true
        bridge_message='安裝或復原尚未完成。請檢查 App 簽章、版本與其他安裝程序。失敗摘要位於使用者記錄的 WindowsMacBridge/Installer。'
        if [[ -e "$bridge_journal" || -L "$bridge_journal" ]]; then
            bridge_message='更新留下待確認的復原資料。請保留 /Library/Application Support/WindowsMacBridge/.install-recovery 及其中指定的備份，交由管理員檢查。請勿拖入另一份 App 或移除背景元件。'
        elif [[ "$bridge_phase" == reopen ]]; then
            bridge_message='安裝已完成，但 App 未能重新開啟。請從「應用程式」手動開啟。'
        fi
        /usr/bin/osascript - "$bridge_message" <<'APPLESCRIPT' || true
on run arguments
    display alert "背景元件狀態" message (item 1 of arguments) as critical
end run
APPLESCRIPT
    fi
    exit "$bridge_result"
}
trap bridge_finish_setup EXIT
# Installation must not replace an executing App or overlap its key ownership.
# build-app.sh includes this function in the authenticated launcher bytes.
declare -F bridge_gui_running >/dev/null || exit 77
for bridge_attempt in {1..50}; do
    if bridge_gui_running; then /bin/sleep 0.2
    else
        bridge_query=$?
        [[ "$bridge_query" == 1 ]] || exit "$bridge_query"
        break
    fi
done
if bridge_gui_running; then exit 1
else
    bridge_query=$?
    [[ "$bridge_query" == 1 ]] || exit "$bridge_query"
fi
# Root never executes or stages a user-writable file in place: bash reads a
# script incrementally, so a same-user process could rewrite it mid-run, and a
# user-built payload/manifest is not bound to the signed App. The bootstrap is
# fixed at authorization time; it copies the App into a private root-owned
# stage, verifies that copy and builds the payload only from its sealed
# BackendPayload. Recheck the fixed publisher and notarization after the copy.
read -r -d '' bridge_bootstrap <<'BOOTSTRAP' || true
set -euo pipefail
umask 077
bridge_boot="$(/usr/bin/mktemp -d /private/var/tmp/WindowsMacBridge-boot.XXXXXX)"
trap '/bin/rm -rf "$bridge_boot"' EXIT
/usr/bin/ditto --noextattr --norsrc "$1" "$bridge_boot/WindowsMacBridge.app"
/usr/bin/codesign --verify --deep --strict "$bridge_boot/WindowsMacBridge.app"
/usr/bin/codesign --verify --strict -R '=identifier "local.WindowsMacBridge" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "@WMB_PUBLISHER_TEAM@" and notarized' "$bridge_boot/WindowsMacBridge.app"
/usr/bin/ditto --noextattr --norsrc "$bridge_boot/WindowsMacBridge.app/Contents/Resources/BackendPayload" "$bridge_boot/payload"
/bin/mv "$bridge_boot/WindowsMacBridge.app" "$bridge_boot/payload/WindowsMacBridge.app"
(cd "$bridge_boot/payload" && /usr/bin/find . -type f -exec /usr/bin/shasum -a 256 {} + > "$bridge_boot/manifest")
/bin/mv "$bridge_boot/manifest" "$bridge_boot/payload/PAYLOAD-SHA256SUMS"
case "${2:-install}" in
    install) /bin/bash "$bridge_boot/payload/WindowsMacBridge.app/Contents/Resources/BackendPayload/InstallBackend.sh" "$bridge_boot/payload" ;;
    --recover-only) /bin/bash "$bridge_boot/payload/WindowsMacBridge.app/Contents/Resources/BackendPayload/InstallBackend.sh" "$bridge_boot/payload" --recover-only ;;
    *) exit 64 ;;
esac
BOOTSTRAP
bridge_phase=authorization-or-transaction
bridge_result="$(/usr/bin/osascript - "$bridge_bootstrap" "$bridge_source_app" "$bridge_mode" 2>/dev/null <<'APPLESCRIPT'
on run arguments
    try
        do shell script "/bin/bash -c " & quoted form of item 1 of arguments & " WindowsMacBridge-install " & quoted form of item 2 of arguments & " " & quoted form of item 3 of arguments & " >/dev/null 2>&1" with administrator privileges
        return 0
    on error errText number errCode
        if errCode is -128 then return 21
        return errCode
    end try
end run
APPLESCRIPT
)"
case "$bridge_result" in
    0) ;;
    21) exit 21 ;;
    66|73|75|77) exit "$bridge_result" ;;
    *) exit 1 ;;
esac
if [[ "$bridge_mode" == --recover-only ]]; then
    /usr/bin/osascript -e 'display alert "已完成中斷交易的復原" message "請確認還原的版本，從「應用程式」手動開啟。本次未安裝新版。"' || true
else
    bridge_phase=reopen
    /usr/bin/open -n /Applications/WindowsMacBridge.app
fi

#!/bin/bash
set -euo pipefail
[[ "$#" == 1 ]] || exit 64
# A development build has no publisher pin and never prompts for elevation.
[[ '@WMB_PUBLISHER_TEAM@' =~ ^[A-Z0-9]{10}$ ]] || exit 77
/usr/bin/codesign --verify --deep --strict "$1" || exit 77
/usr/bin/codesign --verify --strict -R '=identifier "local.WindowsMacBridge" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "@WMB_PUBLISHER_TEAM@" and notarized' "$1" || exit 77
[[ -f "$1/Contents/Resources/BackendPayload/UninstallBackend.sh" && ! -L "$1/Contents/Resources/BackendPayload/UninstallBackend.sh" ]] || exit 1
# Same boundary as installation: root runs only a sealed copy in a private stage.
read -r -d '' bridge_bootstrap <<'BOOTSTRAP' || true
set -euo pipefail
umask 077
bridge_boot="$(/usr/bin/mktemp -d /private/var/tmp/WindowsMacBridge-boot.XXXXXX)"
trap '/bin/rm -rf "$bridge_boot"' EXIT
/usr/bin/ditto --noextattr --norsrc "$1" "$bridge_boot/WindowsMacBridge.app"
/usr/bin/codesign --verify --deep --strict "$bridge_boot/WindowsMacBridge.app"
/usr/bin/codesign --verify --strict -R '=identifier "local.WindowsMacBridge" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "@WMB_PUBLISHER_TEAM@" and notarized' "$bridge_boot/WindowsMacBridge.app"
/bin/bash "$bridge_boot/WindowsMacBridge.app/Contents/Resources/BackendPayload/UninstallBackend.sh"
BOOTSTRAP
bridge_result="$(/usr/bin/osascript - "$bridge_bootstrap" "$1" 2>/dev/null <<'APPLESCRIPT'
on run arguments
    try
        do shell script "/bin/bash -c " & quoted form of item 1 of arguments & " WindowsMacBridge-uninstall " & quoted form of item 2 of arguments & " >/dev/null 2>&1" with administrator privileges
        return 0
    on error errText number errCode
        if errCode is -128 then return 21
        return errCode
    end try
end run
APPLESCRIPT
)"
case "$bridge_result" in
    0|20|21|22|23|24|25) exit "$bridge_result" ;;
    *) exit 1 ;;
esac

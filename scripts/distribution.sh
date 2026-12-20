# Sourced at all build/packaging entry points. Development artifacts do not
# contain a usable privileged launcher, even when a local signing key is set.
bridge_distribution="${BRIDGE_DISTRIBUTION:-development}"
bridge_sign=(--force --sign "${CODE_SIGN_IDENTITY:--}" --options runtime)
case "$bridge_distribution" in
    development) ;;
    public)
        [[ "${BRIDGE_PUBLISHER_TEAM_ID:-}" =~ ^[A-Z0-9]{10}$ &&
           -n "${CODE_SIGN_IDENTITY:-}" && "$CODE_SIGN_IDENTITY" != - &&
           -n "${BRIDGE_NOTARY_PROFILE:-}" && "${CONFIGURATION:-release}" == release &&
           -z "${SOURCE_REVISION:-}" ]] || {
            echo 'Public distribution requires the expected Team ID, Developer ID Application identity, notary profile and a release checkout.' >&2
            return 1
        }
        bridge_sign+=(--timestamp)
        ;;
    *) echo 'Unknown BRIDGE_DISTRIBUTION.' >&2; return 1 ;;
esac

bridge_require_checkout() {
    [[ "$bridge_distribution" == public ]] || return 0
    local current changes
    current="$(git -C "$task_root" rev-parse HEAD)" || return 1
    changes="$(git -C "$task_root" status --porcelain --untracked-files=normal)" || return 1
    [[ -d "$task_root/.git" || -f "$task_root/.git" ]] &&
        [[ -z "$changes" && "$current" == "$1" && "$2" == clean ]] || {
            echo 'A public package must match the current clean checkout.' >&2; return 1
        }
}
bridge_package_identity() {
    local plist="$1/Contents/Info.plist" version build revision state flavor label
    version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
    build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"
    revision="$(/usr/libexec/PlistBuddy -c 'Print :WMBGitRevision' "$plist")"
    state="$(/usr/libexec/PlistBuddy -c 'Print :WMBSourceState' "$plist")"
    flavor="$(/usr/libexec/PlistBuddy -c 'Print :WMBDistribution' "$plist")"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[0-9]+$ &&
       "$revision" =~ ^(archive|[[:xdigit:]]{7,64})$ && "$flavor" == "$bridge_distribution" ]] || return 1
    bridge_require_checkout "$revision" "$state"
    if [[ "$flavor" == public ]]; then
        [[ "$(/usr/libexec/PlistBuddy -c 'Print :WMBPublisherTeamID' "$plist")" == "$BRIDGE_PUBLISHER_TEAM_ID" ]] || return 1
    fi
    label="${BRIDGE_RELEASE_VERSION:-$version}"
    [[ "$label" == "$version" || "$label" == "$version"-* ]] && [[ "$label" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$ ]] || return 1
    bridge_release="$label-build.$build-${revision:0:12}-$flavor"
}
bridge_notarize() {
    local upload="$1" staple="$2" receipt="$3"
    xcrun notarytool submit "$upload" --keychain-profile "$BRIDGE_NOTARY_PROFILE" --wait --timeout 30m --output-format json > "$receipt"
    python3 - "$receipt" <<'PY'
import json, sys
with open(sys.argv[1]) as stream:
    result = json.load(stream)
if result.get("status") != "Accepted" or not result.get("id"):
    raise SystemExit("Notarization was not accepted")
PY
    xcrun stapler staple "$staple"
    xcrun stapler validate "$staple"
}
bridge_check_publisher() {
    local requirement='=identifier "local.WindowsMacBridge" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "'"$BRIDGE_PUBLISHER_TEAM_ID"'" and notarized'
    /usr/bin/codesign --verify --deep --strict "$1"
    /usr/bin/codesign --verify --strict -R "$requirement" "$1"
    /usr/sbin/spctl --assess --type execute "$1"
}

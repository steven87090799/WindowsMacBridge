#!/bin/bash
# Explicit distribution request only. No provisioning, publication or installation.
set -euo pipefail
task_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$task_root"
[[ "${BRIDGE_DISTRIBUTION:-}" == public ]] || { echo 'Set BRIDGE_DISTRIBUTION=public explicitly.' >&2; exit 64; }
source scripts/distribution.sh
source scripts/source-version.sh
bridge_require_checkout "$bridge_revision" "$bridge_source_state"
bash scripts/build-app.sh
bash scripts/package-single-app.sh
bash scripts/package-app-dmg.sh
bridge_require_checkout "$bridge_revision" "$bridge_source_state"
bridge_package_identity "$(cat build/SINGLE_APP_PATH.txt)"
python3 scripts/verify-packages.py \
    --zip "$(cat build/SINGLE_APP_RELEASE_PATH.txt)" --dmg "$(cat build/DMG_PATH.txt)" \
    --revision "$bridge_revision" --sdk "$(xcrun --sdk macosx --show-sdk-version)" \
    --distribution public --team "$BRIDGE_PUBLISHER_TEAM_ID" \
    --output "build/download/WindowsMacBridge-$bridge_release-build-info.json"
echo 'Both packages passed the distribution checks. No upload to a release channel was made.'

#!/bin/zsh
# Builds SoloVolume with the Developer ID and installs it to /Applications, for trying a
# change before a release. The Developer ID lives in the release keychain, which stays
# locked: this unlocks it (asking for its password), builds, then locks it again.
#   scripts/install-local.sh
# A build signed any other way would lose the audio and Accessibility permissions
# macOS has granted to the released app, so this refuses to install one.
set -euo pipefail
cd "${0:A:h}/.."

RELEASE_KEYCHAIN="$HOME/Library/Keychains/pane-release.keychain-db"
[[ -f "$RELEASE_KEYCHAIN" ]] || { echo "No release keychain at $RELEASE_KEYCHAIN" >&2; exit 1; }

SEARCH_LIST=()
while read -r KEYCHAIN; do SEARCH_LIST+=("$KEYCHAIN"); done \
    < <(security list-keychains -d user | sed 's/^ *"//; s/"$//')
cleanup() {
    security list-keychains -d user -s "${SEARCH_LIST[@]}"
    security lock-keychain "$RELEASE_KEYCHAIN" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> Unlocking the release keychain (locked again when this finishes)"
security unlock-keychain "$RELEASE_KEYCHAIN"
security list-keychains -d user -s "${SEARCH_LIST[@]}" "$RELEASE_KEYCHAIN"

./build.sh
# Captured first: with pipefail, "codesign | grep -q" fails when grep exits early.
SIGNATURE="$(codesign -dv build/SoloVolume.app 2>&1)"
[[ "$SIGNATURE" == *"TeamIdentifier=DHGK36B2V9"* ]] \
    || { echo "The build isn't signed by team DHGK36B2V9; not installing it" >&2; exit 1; }

pkill -x SoloVolume || true
rm -rf /Applications/SoloVolume.app
cp -R build/SoloVolume.app /Applications/
open /Applications/SoloVolume.app
echo "Installed to /Applications/SoloVolume.app and launched it"

#!/bin/zsh
# Build Nabi, install it on an iPhone and launch it, over USB or the same Wi-Fi network.
#
#   TEAM_ID=<your team ID> ./run-on-iphone.sh [launch arguments, e.g. --res medium]
#
# The phone must be unlocked. The app ID is org.nabi.app.<team ID>, the same one Sideloadly
# gives the CI build, so this replaces a Sideloadly install instead of adding a second Nabi
# and keeps its Meta AI registration. Set DEVELOPER_DIR if Xcode isn't the selected one, and
# DEVICE to pick a phone when more than one is connected.
#
# Saved frames and the log can be copied off the phone afterwards with
#   xcrun devicectl device copy from --device <id> --domain-type appDataContainer \
#     --domain-identifier org.nabi.app.<team ID> --source Documents/frames --destination frames
set -euo pipefail
cd "$(dirname "$0")"

: "${TEAM_ID:?Set TEAM_ID to your Apple team ID}"
BUNDLE_ID="org.nabi.app.$TEAM_ID"
BUILD="${BUILD_DIR:-build-device}"

if [[ -z "${DEVICE:-}" ]]; then
  DEVICE=$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && /physical/ && !/unavailable/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$/) {print $i; exit}}')
  [[ -n "$DEVICE" ]] || { echo "No iPhone found. Unlock it and check it is paired in Xcode."; exit 1; }
fi

./get-mobileclip.sh
xcodegen generate >/dev/null
xcodebuild -project Nabi.xcodeproj -scheme Nabi -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath "$BUILD" -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" build \
  | grep -E "error:|BUILD" || true
xcrun devicectl device install app --device "$DEVICE" "$BUILD/Build/Products/Debug-iphoneos/Nabi.app"
xcrun devicectl device process launch --terminate-existing --device "$DEVICE" "$BUNDLE_ID" "$@"

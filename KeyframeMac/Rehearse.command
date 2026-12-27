#!/bin/bash
# Build the same SwiftUI windows around a disposable, silent Mac show.
set -euo pipefail
cd "$(dirname "$0")"

usage() {
    echo "Usage: Rehearse.command [--check|--build-only]"
}
if [[ $# -gt 1 ]]; then
    usage >&2
    exit 2
fi
case "${1:-}" in
    ""|--check|--build-only) ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

name="Keyframe Rehearsal"
bundle=com.keyframe.qa.mac.rehearsal
derived="${KEYFRAME_REHEARSAL_DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData/Keyframe-Mac-Rehearsal}"
app="$derived/Build/Products/Debug/$name.app"
echo "Building the offline Mac show…"
# Override the app name only. A global PRODUCT_NAME would give every
# Swift package target the same object file.
xcodebuild -quiet -project KeyframeMac.xcodeproj -scheme KeyframeMac -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" \
    SWIFT_ACTIVE_COMPILATION_CONDITIONS="DEBUG KEYFRAME_REHEARSAL" \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle" KEYFRAME_MAC_PRODUCT_NAME="$name" \
    INFOPLIST_FILE= INFOPLIST_KEY_CFBundleDisplayName="$name" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
    CODE_SIGN_ENTITLEMENTS=Debug/Rehearsal.entitlements build
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "$bundle"
codesign --verify --strict "$app"

case "${1:-}" in
    --build-only) echo "$app" ;;
    --check) "$app/Contents/MacOS/$name" --check ;;
    *)
        echo "Opening a silent show. Quit the sample app and reopen it to reset."
        open "$app"
        ;;
esac

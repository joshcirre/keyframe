#!/bin/bash
# Open a disposable show in a dedicated iPad simulator. The rehearsal bundle
# starts in the sample library even when opened later from the Home Screen.
set -euo pipefail
cd "$(dirname "$0")"

usage() {
    echo 'Usage: Rehearse.command [stage|empty|band|stress|offline|midi-unavailable|missing|mac-show|sync|remote-six] [--no-window]'
}
if [[ $# -eq 1 && $1 == --no-window ]]; then
    set -- stage --no-window
fi
scenario=${1:-stage}
case "$scenario" in
    stage|empty|band|stress|offline|midi-unavailable|missing|mac-show|sync|remote-six) ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
if [[ $# -gt 2 || ( $# -eq 2 && $2 != --no-window ) ]]; then
    usage >&2
    exit 2
fi

name="Keyframe Rehearsal"
bundle=com.keyframe.qa.rehearsal
derived="$HOME/Library/Developer/Xcode/DerivedData/Keyframe-Rehearsal"

device=$(xcrun simctl list -j | /usr/bin/python3 -c '
import json, subprocess, sys
inventory = json.load(sys.stdin)
name = sys.argv[1]
runtimes = sorted(
    (r for r in inventory["runtimes"] if r["isAvailable"] and r["name"].startswith("iOS ")),
    key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True
)
choice = None
for runtime in runtimes:
    if int(runtime["version"].split(".")[0]) < 18:
        continue
    tablets = [t for t in runtime["supportedDeviceTypes"] if t["productFamily"] == "iPad"]
    if not tablets:
        continue
    for device in inventory["devices"].get(runtime["identifier"], []):
        if (device["name"] == name and device["isAvailable"]
                and any(t["identifier"] == device["deviceTypeIdentifier"] for t in tablets)):
            print(device["udid"])
            sys.exit(0)
    if choice is None:
        tablet = next((t for t in tablets if "Pro 11-inch" in t["name"]), tablets[0])
        choice = (tablet["identifier"], runtime["identifier"])
if not choice:
    sys.exit("Install an iOS 18 or later simulator runtime with iPad support in Xcode.")
subprocess.run(["xcrun", "simctl", "create", name, *choice], check=True)
' "$name")

printf 'Building the sample show for %s…\n' "$name"
xcodebuild -quiet -project Keyframe.xcodeproj -scheme Keyframe -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$derived" \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle" CODE_SIGN_ENTITLEMENTS= build
app="$derived/Build/Products/Debug-iphonesimulator/Keyframe.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$bundle"

xcrun simctl bootstatus "$device" -b >/dev/null
if [[ ${2:-} != --no-window ]]; then
    open -a Simulator --args -CurrentDeviceUDID "$device"
fi
xcrun simctl install "$device" "$app"
if [[ "$scenario" == mac-show ]]; then
    export SIMCTL_CHILD_KEYFRAME_UI_PACKAGE="$(cat KeyframeUITests/FridaySoundcheck.json)"
fi
echo "Opening $scenario. Audio is offline and each launch starts a fresh sample session."
SIMCTL_CHILD_KEYFRAME_UI_THEME="${KEYFRAME_UI_THEME:-studio}" \
    SIMCTL_CHILD_KEYFRAME_UI_APPEARANCE="${KEYFRAME_UI_APPEARANCE:-Auto}" \
    SIMCTL_CHILD_KEYFRAME_UI_SCENARIO="$scenario" \
    xcrun simctl launch --terminate-running-process "$device" "$bundle"

#!/bin/bash
# Open a disposable show in a dedicated simulator. The rehearsal bundle
# starts in the sample library even when opened later from the Home Screen.
set -euo pipefail
launch_dir=$PWD
cd "$(dirname "$0")"

usage() {
    echo 'Usage: Rehearse.command [stage|switchboard|duo-guitar|empty|band|stress|offline|midi-unavailable|missing|mac-show|sync|remote-six] [--no-window]'
    echo 'For duo-guitar, set KEYFRAME_BLOOM_SIM_APP to an iPhone Simulator build of Bloom.app on first use.'
}
if [[ $# -eq 1 && $1 == --no-window ]]; then
    set -- stage --no-window
fi
scenario=${1:-stage}
case "$scenario" in
    stage|switchboard|duo-guitar|empty|band|stress|offline|midi-unavailable|missing|mac-show|sync|remote-six) ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
if [[ $# -gt 2 || ( $# -eq 2 && $2 != --no-window ) ]]; then
    usage >&2
    exit 2
fi

name="Keyframe Rehearsal"
bundle=com.keyframe.qa.rehearsal
check_bloom() {
    /usr/bin/python3 - "$1" <<'PY'
from pathlib import Path
import plistlib, sys

app = Path(sys.argv[1])
def check(path, identifier):
    try:
        with (path / "Info.plist").open("rb") as f:
            info = plistlib.load(f)
    except (OSError, plistlib.InvalidFileException):
        sys.exit(f"Missing or invalid {path.name}. Build Bloom and its AUv3 for iPhone Simulator.")
    if (info.get("CFBundleIdentifier") != identifier or
            "iPhoneSimulator" not in info.get("CFBundleSupportedPlatforms", []) or
            1 not in info.get("UIDeviceFamily", [])):
        sys.exit(f"{path.name} must be an iPhone Simulator build of {identifier}.")

check(app, "com.joshcirre.bloom")
check(app / "PlugIns" / "BloomAU.appex", "com.joshcirre.bloom.AU")
PY
}
if [[ "$scenario" == duo-guitar ]]; then
    name="Keyframe Duo Rehearsal"
    bundle=com.keyframe.qa.rehearsal.guitar
    bloom_app=${KEYFRAME_BLOOM_SIM_APP:-}
    if [[ -n "$bloom_app" ]]; then
        [[ "$bloom_app" == /* ]] || bloom_app="$launch_dir/$bloom_app"
        check_bloom "$bloom_app"
    fi
fi
derived="${KEYFRAME_REHEARSAL_DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData/Keyframe-Rehearsal}"

device=$(xcrun simctl list -j | /usr/bin/python3 -c '
import json, subprocess, sys
inventory = json.load(sys.stdin)
name = sys.argv[1]
duo = sys.argv[2] == "duo-guitar"
runtimes = sorted(
    (r for r in inventory["runtimes"] if r["isAvailable"] and r["name"].startswith("iOS ")),
    key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True
)
choice = None
for runtime in runtimes:
    if int(runtime["version"].split(".")[0]) < 18:
        continue
    models = [t for t in runtime["supportedDeviceTypes"]
              if (t["identifier"].endswith(".iPhone-Duo") if duo else t["productFamily"] == "iPad")]
    if not models:
        continue
    for device in inventory["devices"].get(runtime["identifier"], []):
        if (device["name"] == name and device["isAvailable"]
                and any(t["identifier"] == device["deviceTypeIdentifier"] for t in models)):
            print(device["udid"])
            sys.exit(0)
    if choice is None:
        model = next((t for t in models if "Pro 11-inch" in t["name"]), models[0])
        choice = (model["identifier"], runtime["identifier"])
if not choice:
    if duo:
        sys.exit("Install the iPhone Duo simulator runtime in Xcode.")
    sys.exit("Install an iOS 18 or later simulator runtime with iPad support in Xcode.")
subprocess.run(["xcrun", "simctl", "create", name, *choice], check=True)
' "$name" "$scenario")

if [[ "$scenario" == duo-guitar ]]; then
    xcrun simctl bootstatus "$device" -b >/dev/null
    if [[ -n "$bloom_app" ]]; then
        xcrun simctl install "$device" "$bloom_app"
    fi
    if ! installed=$(xcrun simctl get_app_container "$device" com.joshcirre.bloom app 2>/dev/null); then
        echo "Install Bloom on $name or set KEYFRAME_BLOOM_SIM_APP to a simulator build of Bloom.app." >&2
        exit 1
    fi
    check_bloom "$installed"
fi

printf 'Building the sample show for %s…\n' "$name"
xcodebuild -quiet -jobs 3 -project Keyframe.xcodeproj -scheme Keyframe -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$derived" \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle" CODE_SIGN_ENTITLEMENTS= build
app="$derived/Build/Products/Debug-iphonesimulator/Keyframe.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$bundle"

if [[ "$scenario" != duo-guitar ]]; then
    xcrun simctl bootstatus "$device" -b >/dev/null
fi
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

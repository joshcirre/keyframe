#!/bin/bash
# Install the test pedal on an empty, dedicated simulator only.
set -euo pipefail
device="${1:?Pass a booted Keyframe MIDI Check simulator UUID}"
if [[ "$(xcrun simctl getenv "$device" SIMULATOR_DEVICE_NAME)" != "Keyframe MIDI Check" ]]; then
    echo "Use a fresh simulator named Keyframe MIDI Check." >&2
    exit 1
fi
cd "$(dirname "$0")"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
app="$build/MIDIPeer.app"
mkdir "$app"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>MIDIPeer</string>
    <key>CFBundleIdentifier</key><string>com.keyframe.qa.MIDIPeer</string>
    <key>CFBundleName</key><string>Soundcheck pedal</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
    <key>MinimumOSVersion</key><string>18.0</string>
    <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
    <key>UIApplicationSceneManifest</key>
    <dict>
        <key>UIApplicationSupportsMultipleScenes</key><false/>
        <key>UISceneConfigurations</key><dict/>
    </dict>
    <key>UILaunchScreen</key><dict/>
    <key>UIBackgroundModes</key><array><string>audio</string></array>
</dict>
</plist>
PLIST
xcrun --sdk iphonesimulator swiftc -O -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -target "$(uname -m)-apple-ios18.0-simulator" -parse-as-library MIDIPeer.swift -o "$app/MIDIPeer"
codesign --force --sign - "$app"
xcrun simctl install "$device" "$app"

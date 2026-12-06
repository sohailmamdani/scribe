#!/bin/bash
# Loads the production WebKit page without requesting microphone access.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
SIMULATOR=${1:?Pass the UDID of a booted iOS simulator}
WORK=$(mktemp -d /tmp/scribe-web-capture.XXXXXX)
BUNDLE_ID=sohail.Scribe.CaptureProbe
cleanup() {
    xcrun simctl terminate "$SIMULATOR" "$BUNDLE_ID" >/dev/null 2>&1 || true
    xcrun simctl uninstall "$SIMULATOR" "$BUNDLE_ID" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/CaptureProbe.app"
cat > "$WORK/CaptureProbe.app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>sohail.Scribe.CaptureProbe</string>
<key>CFBundleExecutable</key><string>CaptureProbe</string>
<key>CFBundleName</key><string>CaptureProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>18.0</string>
<key>LSRequiresIPhoneOS</key><true/>
</dict></plist>
PLIST
xcrun --sdk iphonesimulator swiftc -parse-as-library \
    -target "$(uname -m)-apple-ios18.0-simulator" \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    ScribeKeyboard/WebAudioCapture.swift Tests/WebAudioCapture/Probe.swift \
    -o "$WORK/CaptureProbe.app/CaptureProbe"
xcrun simctl terminate "$SIMULATOR" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl install "$SIMULATOR" "$WORK/CaptureProbe.app"
CONTAINER=$(xcrun simctl get_app_container "$SIMULATOR" "$BUNDLE_ID" data)
rm -f "$CONTAINER/Documents/result.txt"
xcrun simctl launch "$SIMULATOR" "$BUNDLE_ID"
python3 - "$CONTAINER/Documents/result.txt" <<'PY'
import pathlib, sys, time
result = pathlib.Path(sys.argv[1])
for _ in range(20):
    if result.exists():
        text = result.read_text()
        print(text)
        sys.exit(0 if text.startswith('PASS:') else 1)
    time.sleep(1)
raise SystemExit('FAIL: WebKit probe did not report a result')
PY

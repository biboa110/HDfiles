#!/usr/bin/env bash
# An explicitly selected disposable simulator, driven without opening Simulator.app.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
: "${HD_SIMULATOR_UDID:?Set HD_SIMULATOR_UDID to a disposable booted iOS simulator}"
OUT=$(mktemp -d "$ROOT/.work/tests/ui.XXXXXX")
APP="$OUT/HDScanUITests.app"
mkdir -p "$APP"
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
FLAGS=(-fobjc-arc -fmodules "-fmodules-cache-path=$OUT/modules" -target arm64-apple-ios26.0-simulator -isysroot "$SDK" -Wall -Wextra -Werror -O1)
xcrun --sdk iphonesimulator clang "${FLAGS[@]}" -Dmain=HDProductionMain -c main.m -o "$OUT/main.o"
xcrun --sdk iphonesimulator clang "${FLAGS[@]}" -framework UIKit -framework Foundation -framework Security -framework UniformTypeIdentifiers -framework JavaScriptCore -lsqlite3 -lz \
    HDCore.m HDAccess.m HDScanTask.m HDLocalization.m HDLaunchServices.m HDUI.m HDSharing.m HDApps.m HDCache.m HDPlistEditor.m HDHexViewer.m HDSQLiteViewer.m HDSQLiteSave.m HDHealth.m HDTrash.m HDArchive.m HDSyntax.m HDMediaStream.m HDWebServer.m HDTheme.m HDInspector.m HDShortcuts.m HDCrash.m tests/HDScanUITests.m "$OUT/main.o" -o "$APP/HDScanUITests"
cat > "$APP/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>cz.kolbi.wqfiles.scan-tests</string><key>CFBundleExecutable</key><string>HDScanUITests</string><key>CFBundleName</key><string>HD Scan Tests</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1.0</string><key>MinimumOSVersion</key><string>26.0</string><key>LSRequiresIPhoneOS</key><true/><key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict><key>UILaunchScreen</key><dict/>
</dict></plist>
PLIST
codesign --force --sign - "$APP"
BUNDLE=cz.kolbi.wqfiles.scan-tests
xcrun simctl terminate "$HD_SIMULATOR_UDID" "$BUNDLE" 2>/dev/null || true
xcrun simctl uninstall "$HD_SIMULATOR_UDID" "$BUNDLE" 2>/dev/null || true
xcrun simctl install "$HD_SIMULATOR_UDID" "$APP"
DATA=$(xcrun simctl get_app_container "$HD_SIMULATOR_UDID" "$BUNDLE" data)
wait_marker() {
    for ((attempt=0; attempt<60; attempt++)); do
        if [[ -f "$DATA/Documents/$1" ]]; then return 0; fi
        if compgen -G "$DATA/Documents/FAIL-*" >/dev/null; then ls "$DATA/Documents/FAIL-"*; return 1; fi
        sleep 1
    done
    echo "Timed out waiting for $1; app data: $DATA" >&2
    return 1
}
xcrun simctl launch "$HD_SIMULATOR_UDID" "$BUNDLE"
wait_marker ready-for-background
xcrun simctl launch "$HD_SIMULATOR_UDID" com.apple.Preferences
wait_marker background-paused
xcrun simctl launch "$HD_SIMULATOR_UDID" "$BUNDLE"
wait_marker ready-to-terminate
xcrun simctl terminate "$HD_SIMULATOR_UDID" "$BUNDLE"
xcrun simctl launch "$HD_SIMULATOR_UDID" "$BUNDLE" recover
wait_marker recovery-passed
xcrun simctl io "$HD_SIMULATOR_UDID" screenshot "$OUT/recovered-screen.png"
xcrun simctl terminate "$HD_SIMULATOR_UDID" "$BUNDLE"
printf 'UIKit navigation, reconstruction, background/foreground and relaunch checks: PASS\nArtifacts: %s\n' "$OUT"

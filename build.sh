#!/usr/bin/env bash
# Builds HDFiles.ipa (arm64, ad-hoc signed; no entitlement is needed because
# the hotd0g engine reaches folders through the bookmark service, not through
# an App Group). Any signer works, including the free-Apple-ID ones that drop
# App Groups.
# The app policy is iOS 17.0 or later (the engine itself covers iOS 15.0 and
# later; see PORTING.md for the two UIKit APIs that hold the shell at 17).
# Set HDFILES_FINAL_IPA to override the publication path.
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$ROOT"
MINIMUM_IOS_VERSION=17.0
FINAL_IPA=${HDFILES_FINAL_IPA:-HDFiles.ipa}

# Publish only after the host regression suite passes. The packaged artifact
# still needs device validation, but this prevents a known-broken source tree
# from replacing the release IPA. The runner is required: a missing runner
# fails the build. HD_SKIP_PREFLIGHT=1 is the only bypass and says so loudly.
PREFLIGHT_RUNNER="$ROOT/tests/run_all_tests.sh"
if [[ "${HD_SKIP_PREFLIGHT:-0}" == 1 ]]; then
    {
        echo "************************************************************"
        echo "WARNING: host regression preflight SKIPPED (HD_SKIP_PREFLIGHT=1)."
        echo "This IPA has not passed tests/run_all_tests.sh."
        echo "************************************************************"
    } >&2
else
    if [[ ! -f "$PREFLIGHT_RUNNER" ]]; then
        echo "preflight runner missing: $PREFLIGHT_RUNNER" >&2
        echo "restore it, or set HD_SKIP_PREFLIGHT=1 to build without the regression gate" >&2
        exit 1
    fi
    # Through bash, so a lost executable bit cannot silently skip the gate.
    bash "$PREFLIGHT_RUNNER" || {
        echo "preflight failed: $PREFLIGHT_RUNNER (no IPA written)" >&2
        exit 1
    }
fi
if [[ "$FINAL_IPA" != /* ]]; then
    FINAL_IPA="$ROOT/$FINAL_IPA"
fi
FINAL_DIR=$(dirname -- "$FINAL_IPA")
if [[ ! -d "$FINAL_DIR" ]]; then
    echo "final IPA directory does not exist: $FINAL_DIR" >&2
    exit 1
fi

plist_value() {
    plutil -extract "$1" raw -o - "$2"
}

fail() {
    echo "build validation failed: $*" >&2
    exit 1
}

# Every action HDShortcuts.swift declares has to be in the metadata: a file
# that is there but lists nothing gives an app without actions.
check_shortcut_actions() {
    local metadata="$1/Metadata.appintents/extract.actionsdata" intent count=0
    for intent in $(sed -n 's/^struct \([A-Za-z0-9_]*\): AppIntent.*/\1/p' "$ROOT/HDShortcuts.swift"); do
        grep -q "\"$intent\"" "$metadata" || fail "the Shortcuts metadata does not list $intent"
        count=$((count + 1))
    done
    [[ "$count" -gt 0 ]] || fail "HDShortcuts.swift declares no Shortcuts actions"
}

EXPECTED_BUNDLE_ID=$(plist_value CFBundleIdentifier Info.plist)
EXPECTED_VERSION=$(plist_value CFBundleShortVersionString Info.plist)
EXPECTED_BUILD=$(plist_value CFBundleVersion Info.plist)
EXPECTED_MINIMUM_OS=$(plist_value MinimumOSVersion Info.plist)
# The engine needs no App Group; a stale one in the entitlements would only
# make signing fail for free-Apple-ID tools.
APP_GROUP=$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups:0' entitlements.plist 2>/dev/null || true)
[[ -z "$APP_GROUP" ]] || fail "entitlements.plist must not carry an App Group any more"
# HD Files' folder (Backups, AppBackups) shows in the Files app only with both
# keys on; 0.9.12 and 0.9.13 shipped without it.
for key in UIFileSharingEnabled LSSupportsOpeningDocumentsInPlace; do
    [[ "$(plist_value "$key" Info.plist)" == "true" ]] || \
        fail "Info.plist $key must be true (HD Files' folder in the Files app)"
done
[[ "$EXPECTED_MINIMUM_OS" == "$MINIMUM_IOS_VERSION" ]] || \
    fail "Info.plist minimum OS $EXPECTED_MINIMUM_OS does not match build policy $MINIMUM_IOS_VERSION"

OUT=$(mktemp -d "$FINAL_DIR/.HDFiles-build.XXXXXX")
IPA_TMP=$(mktemp "$FINAL_DIR/.HDFiles.ipa.XXXXXX")
rm -f -- "$IPA_TMP"
CHECK_DIR=""
cleanup() {
    if [[ -n "${OUT:-}" && -d "$OUT" ]]; then rm -rf -- "$OUT"; fi
    if [[ -n "${IPA_TMP:-}" && -e "$IPA_TMP" ]]; then rm -f -- "$IPA_TMP"; fi
    if [[ -n "${CHECK_DIR:-}" && -d "$CHECK_DIR" ]]; then rm -rf -- "$CHECK_DIR"; fi
}
trap cleanup EXIT

APP="$OUT/Payload/HDFiles.app"
mkdir -p "$APP"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
# Shortcuts actions: App Intents exist in Swift only, so the one Swift file is
# compiled here and linked with the Objective-C sources. The compiler also
# writes what the actions declare (titles, parameters) for the metadata step
# further down.
SWIFT_TARGET="arm64-apple-ios$MINIMUM_IOS_VERSION"
SWIFT_OBJECT="$OUT/HDShortcutsIntents.o"
cat > "$OUT/appintents-protocols.json" <<'JSON'
["AppIntent","EntityQuery","AppEntity","TransientEntity","AppEnum","AppShortcutProviding","AppShortcutsProvider","AnyResolverProviding","AppIntentsPackage","DynamicOptionsProvider","_IntentValueRepresentable","_AssistantIntentsProvider","_GenerativeFunctionExtractable","IntentValueQuery","Resolver"]
JSON
xcrun --sdk iphoneos swiftc -target "$SWIFT_TARGET" -sdk "$SDK" -module-name HDFiles -parse-as-library -O \
    -swift-version 5 -warnings-as-errors -module-cache-path "$OUT/ModuleCache" -import-objc-header HDShortcuts.h \
    -emit-const-values-path "$OUT/HDShortcutsIntents.swiftconstvalues" \
    -Xfrontend -const-gather-protocols-file -Xfrontend "$OUT/appintents-protocols.json" \
    -c HDShortcuts.swift -o "$SWIFT_OBJECT"
[[ -f "$SWIFT_OBJECT" ]] || fail "swiftc wrote no Shortcuts object"
# The SwiftUI shell (Aurora). One module, one object: whole-module mode keeps
# the cross-file references in a single compilation.
UI_SWIFT_OBJECT="$OUT/HDSwiftUI.o"
xcrun --sdk iphoneos swiftc -target "$SWIFT_TARGET" -sdk "$SDK" -module-name HDFilesUI -parse-as-library -O \
    -swift-version 5 -warnings-as-errors -module-cache-path "$OUT/ModuleCache" -import-objc-header HDSwiftUI.h \
    -wmo -c HDAurora.swift HDHomeView.swift HDBrowseView.swift HDAppsView.swift HDRootView.swift HDPathView.swift HDDiagnostics.swift HDPickerProbe.swift HDPickedFolder.swift HDEditorView.swift \
    -o "$UI_SWIFT_OBJECT"
[[ -f "$UI_SWIFT_OBJECT" ]] || fail "swiftc wrote no SwiftUI shell object"
SHORTCUTS_METADATA=1
XCODE_MAJOR=$(xcodebuild -version 2>/dev/null | awk '/^Xcode/ { split($2, v, "."); print v[1] }')
if [[ "${HD_REQUIRE_SHORTCUTS_METADATA:-0}" != 1 ]] &&
   { [[ -n "$XCODE_MAJOR" && "$XCODE_MAJOR" -lt 26 ]] || [[ ! -f "$OUT/HDShortcutsIntents.swiftconstvalues" ]]; }; then
    # Xcode 16 and older cannot produce the const-values file the metadata
    # processor needs, and its scanner then rejects the binary. The actions
    # stay compiled in; only the Shortcuts app's list of them is missing.
    SHORTCUTS_METADATA=0
    echo "WARNING: App Intents metadata needs Xcode 26 (this is Xcode ${XCODE_MAJOR:-unknown}); building without the Shortcuts list" >&2
fi
xcrun --sdk iphoneos clang -fobjc-arc -fmodules -fmodules-cache-path="$OUT/ModuleCache" -arch arm64 \
    -miphoneos-version-min="$MINIMUM_IOS_VERSION" \
    -isysroot "$SDK" -Wall -Wextra -Werror -O2 ${HD_EXTRA_CFLAGS:-} \
    -framework UIKit -framework Foundation -framework Security -framework UniformTypeIdentifiers -framework JavaScriptCore \
    HDCore.m HDAccess.m HDEngine.m HDScanTask.m HDLocalization.m HDLaunchServices.m HDUI.m HDSharing.m HDApps.m HDCache.m HDPlistEditor.m HDHexViewer.m HDSQLiteViewer.m HDSQLiteSave.m HDHealth.m HDTrash.m HDArchive.m HDSyntax.m HDMediaStream.m HDWebServer.m HDTheme.m HDInspector.m HDShortcuts.m HDCrash.m main.m "$SWIFT_OBJECT" "$UI_SWIFT_OBJECT" \
    -L "$SDK/usr/lib/swift" -Xlinker -rpath -Xlinker /usr/lib/swift -lsqlite3 -lz -o "$APP/HDFiles"
cp Info.plist "$APP/Info.plist"
# What the Shortcuts app reads to list the actions: without this folder in the
# app, the Swift code is there but no action shows up.
SWIFT_TOOLCHAIN=$(dirname "$(dirname "$(dirname "$(xcrun --sdk iphoneos --find swiftc)")")")
XCODE_BUILD=$(xcodebuild -version 2>/dev/null | awk '/Build version/ { print $3 }') || true
printf '%s\n' "$ROOT/HDShortcuts.swift" > "$OUT/appintents-sources.txt"
printf '%s\n' "$OUT/HDShortcutsIntents.swiftconstvalues" > "$OUT/appintents-constvalues.txt"
if [[ "$SHORTCUTS_METADATA" == 1 ]]; then
# Xcode 16's processor wants the linked binary; newer toolchains extract the
# same metadata from the const-values file and drop the flag. Ask the tool.
METADATA_ARGS=(--output "$APP" --toolchain-dir "$SWIFT_TOOLCHAIN" --module-name HDFiles
    --sdk-root "$SDK" --xcode-version "${XCODE_BUILD:-unknown}" --platform-family iOS
    --deployment-target "$MINIMUM_IOS_VERSION" --target-triple "$SWIFT_TARGET"
    --source-file-list "$OUT/appintents-sources.txt" --swift-const-vals-list "$OUT/appintents-constvalues.txt"
    --force)
# `--help` exits 1, and pipefail would make that a failed pipeline.
METADATA_HELP=$(xcrun appintentsmetadataprocessor --help 2>&1 || true)
case "$METADATA_HELP" in
    *--binary-file*) METADATA_ARGS+=(--binary-file "$APP/HDFiles") ;;
esac
xcrun appintentsmetadataprocessor "${METADATA_ARGS[@]}" >"$OUT/appintents.log" 2>&1 || {
    cat "$OUT/appintents.log" >&2
    fail "the Shortcuts metadata could not be written"
}
fi
if [[ "$SHORTCUTS_METADATA" == 1 ]]; then
    [[ -f "$APP/Metadata.appintents/extract.actionsdata" ]] || fail "the app has no Shortcuts metadata (Metadata.appintents)"
    check_shortcut_actions "$APP"
fi
# App icon with the iOS 18+ dark and tinted variants (issue #47): a catalog
# built from icons/ and compiled by actool into Assets.car plus the classic
# PNGs; its CFBundleIcons replace the plain PNG list in Info.plist.
ICON_CATALOG="$OUT/Icons.xcassets"
mkdir -p "$ICON_CATALOG/AppIcon.appiconset"
cp icons/AppIcon1024.png icons/AppIcon1024-dark.png icons/AppIcon1024-tinted.png "$ICON_CATALOG/AppIcon.appiconset/"
cat > "$ICON_CATALOG/Contents.json" <<'JSON'
{ "info" : { "author" : "xcode", "version" : 1 } }
JSON
cat > "$ICON_CATALOG/AppIcon.appiconset/Contents.json" <<'JSON'
{
  "images" : [
    { "filename" : "AppIcon1024.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" },
    { "appearances" : [ { "appearance" : "luminosity", "value" : "dark" } ],
      "filename" : "AppIcon1024-dark.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" },
    { "appearances" : [ { "appearance" : "luminosity", "value" : "tinted" } ],
      "filename" : "AppIcon1024-tinted.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
if xcrun actool "$ICON_CATALOG" --compile "$APP" --platform iphoneos \
        --minimum-deployment-target "$MINIMUM_IOS_VERSION" --target-device iphone --target-device ipad \
        --app-icon AppIcon --output-partial-info-plist "$OUT/icon-info.plist" \
        --errors --warnings --output-format human-readable-text >"$OUT/actool.log" 2>&1 &&
   [[ -f "$APP/Assets.car" ]]; then
    for key in CFBundleIcons 'CFBundleIcons~ipad'; do
        /usr/libexec/PlistBuddy -c "Delete :$key" "$APP/Info.plist" >/dev/null 2>&1 || true
    done
    /usr/libexec/PlistBuddy -c "Merge $OUT/icon-info.plist" "$APP/Info.plist" >/dev/null
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "$APP/Info.plist")" == AppIcon ]] || \
        fail "Info.plist has no catalog app icon"
else
    # actool on a machine without a simulator runtime exits 1 and writes no
    # Assets.car. The classic PNG list in Info.plist is still there, so the
    # sizes it names are rendered from the 1024 master instead.
    cat "$OUT/actool.log" >&2 || true
    echo "WARNING: no icon catalog (actool needs a simulator runtime here); using PNG icons" >&2
    for spec in "AppIcon40x40@2x:80" "AppIcon40x40@3x:120" "AppIcon60x60@2x:120" "AppIcon60x60@3x:180" \
                "AppIcon76x76@2x~ipad:152" "AppIcon83.5x83.5@2x~ipad:167"; do
        name=${spec%%:*}
        size=${spec##*:}
        sips -z "$size" "$size" "$ROOT/icons/AppIcon1024.png" --out "$APP/$name.png" >/dev/null || \
            fail "could not render $name.png"
    done
fi
for lproj in "$ROOT"/*.lproj; do
    [[ -d "$lproj" ]] && cp -R "$lproj" "$APP/"
done
# The example themes ship in the app (Settings → Theme shows them built in).
if compgen -G "$ROOT/themes/*.wqtheme" >/dev/null; then
    mkdir -p "$APP/Themes"
    cp "$ROOT"/themes/*.wqtheme "$APP/Themes/"
fi
# Every version's release notes ship in the app (Settings → Release Notes, #75).
if compgen -G "$ROOT/RELEASE_NOTES_*.md" >/dev/null; then
    mkdir -p "$APP/ReleaseNotes"
    cp "$ROOT"/RELEASE_NOTES_*.md "$APP/ReleaseNotes/"
fi
plutil -convert binary1 "$APP/Info.plist"
codesign -f -s - --entitlements entitlements.plist "$APP"

validate_app() {
    local app_path=$1
    [[ -x "$app_path/HDFiles" ]] || fail "missing executable in $app_path"
    [[ -f "$app_path/Info.plist" ]] || fail "missing Info.plist in $app_path"
    if [[ "$SHORTCUTS_METADATA" == 1 ]]; then
        [[ -f "$app_path/Metadata.appintents/extract.actionsdata" ]] || fail "missing Shortcuts metadata in $app_path"
        check_shortcut_actions "$app_path"
    fi
    [[ "$(plist_value CFBundleIdentifier "$app_path/Info.plist")" == "$EXPECTED_BUNDLE_ID" ]] || \
        fail "bundle identifier does not match source metadata"
    [[ "$(plist_value CFBundleShortVersionString "$app_path/Info.plist")" == "$EXPECTED_VERSION" ]] || \
        fail "short version does not match source metadata"
    [[ "$(plist_value CFBundleVersion "$app_path/Info.plist")" == "$EXPECTED_BUILD" ]] || \
        fail "build version does not match source metadata"
    [[ "$(plist_value MinimumOSVersion "$app_path/Info.plist")" == "$EXPECTED_MINIMUM_OS" ]] || \
        fail "minimum OS does not match source metadata"
    codesign --verify --deep --strict "$app_path"
    local signed_entitlements
    signed_entitlements=$(codesign -d --entitlements :- "$app_path" 2>&1) || \
        fail "unable to inspect signed entitlements"
    [[ "$signed_entitlements" != *"application-groups"* ]] || \
        fail "signed app carries an App Group; the engine needs none"
}

# Package to a same-directory temporary sibling, then validate the actual ZIP
# contents and signature. The final path is untouched until all checks pass.
(cd "$OUT" && zip -qry "$IPA_TMP" Payload)
unzip -tqq "$IPA_TMP"
CHECK_DIR=$(mktemp -d "$OUT/ipa-check.XXXXXX")
unzip -q "$IPA_TMP" -d "$CHECK_DIR"
validate_app "$CHECK_DIR/Payload/HDFiles.app"
mv -f -- "$IPA_TMP" "$FINAL_IPA"
IPA_TMP=""
echo "wrote $FINAL_IPA"

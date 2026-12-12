#!/usr/bin/env bash
# All host-side fixtures are disposable; no iOS app/container operation is run.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
mkdir -p "$ROOT/.work/tests"
OUT=$(mktemp -d "$ROOT/.work/tests/all.XXXXXX")
mkdir -p "$OUT/fixtures"
export TMPDIR="$OUT/fixtures/"
export PYTHONDONTWRITEBYTECODE=1
MAC_SDK=$(xcrun --sdk macosx --show-sdk-path)
ASAN_FLAG=""
if [[ "${HD_ASAN:-0}" == "1" ]]; then
    ASAN_FLAG="-fsanitize=address -fno-omit-frame-pointer"
    export ASAN_OPTIONS="detect_leaks=0"
fi

# Every test program runs with a time limit (seconds; HD_TEST_TIMEOUT
# overrides), so one hung fixture can't stall the suite or build preflight.
TEST_TIMEOUT=${HD_TEST_TIMEOUT:-900}

# Runs "$@" and kills it after $1 seconds. Exit status 124 means it timed out.
# It runs in a process group of its own, and the whole group is killed, so a
# child it started (zip, python, a helper) can't outlive the limit.
run_bounded() {
    local limit=$1
    shift
    local fired
    fired=$(mktemp "${TMPDIR:-/tmp}/wq-timeout.XXXXXX")
    rm -f -- "$fired"
    perl -e 'setpgrp(0, 0); exec @ARGV or die "exec $ARGV[0]: $!\n"' -- "$@" &
    local pid=$!
    (
        sleep "$limit" &
        local sleeper=$!
        trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM
        wait "$sleeper" 2>/dev/null || exit 0
        : > "$fired"
        kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || exit 0
        sleep 5
        kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    ) &
    local watchdog=$!
    local status=0
    wait "$pid" 2>/dev/null || status=$?
    kill "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    if [[ -e "$fired" ]]; then
        rm -f -- "$fired"
        return 124
    fi
    return "$status"
}

compile_run() {
    local name=$1
    shift
    printf '\n== %s ==\n' "$name"
    xcrun --sdk macosx clang -fobjc-arc -fmodules -fmodules-cache-path="$OUT/modules-macos" \
        -isysroot "$MAC_SDK" -Wall -Wextra -Werror $ASAN_FLAG -I. "$@" \
        -framework Foundation -o "$OUT/$name" > "$OUT/$name-build.log" 2>&1 || {
            cat "$OUT/$name-build.log" >&2
            return 1
        }
    local status=0
    local run_env=()
    # The crash recorder test crashes on purpose and checks how: under
    # AddressSanitizer its signal handlers must stay out of the way.
    if [[ -n "$ASAN_FLAG" && "$name" == HDCrashTests ]]; then
        run_env=(env "ASAN_OPTIONS=$ASAN_OPTIONS:handle_segv=0:handle_sigbus=0:handle_abort=0:handle_sigill=0:handle_sigfpe=0")
    fi
    run_bounded "$TEST_TIMEOUT" ${run_env[@]+"${run_env[@]}"} "$OUT/$name" > "$OUT/$name-run.log" 2>&1 || status=$?
    if [[ $status -ne 0 ]]; then
        cat "$OUT/$name-run.log" >&2
        if [[ $status -eq 124 ]]; then
            echo "TIMEOUT: $name did not finish within ${TEST_TIMEOUT}s (last phase above)" >&2
        fi
        return 1
    fi
    tail -3 "$OUT/$name-run.log"
}

compile_run HDEngineTests HDEngine.m tests/HDEngineTests.m
compile_run HDCoreTests HDCore.m tests/HDCoreTests.m
compile_run HDAccessSafetyTests tests/HDAccessSafetyTests.m
compile_run HDAccessMutationTests HDEngine.m HDLocalization.m tests/HDAccessMutationTests.m HDCore.m
compile_run HDAccessTreeTests HDEngine.m HDLocalization.m tests/HDAccessTreeTests.m HDCore.m
compile_run HDAccessMeasureTests HDEngine.m HDLocalization.m tests/HDAccessMeasureTests.m HDCore.m
compile_run HDAccessCopyTests HDEngine.m HDLocalization.m tests/HDAccessCopyTests.m HDCore.m
compile_run HDAccessScanTests HDEngine.m HDLocalization.m tests/HDAccessScanTests.m HDCore.m
compile_run HDScanRecoveryTests -DHD_ACCESS_TESTING HDEngine.m HDScanTask.m HDLocalization.m tests/HDScanRecoveryTests.m HDCore.m
compile_run HDScanInodeCheckpointTests HDEngine.m HDLocalization.m tests/HDScanInodeCheckpointTests.m HDCore.m
compile_run HDAppsCopyTests HDEngine.m HDLocalization.m tests/HDAppsCopyTests.m HDCore.m
compile_run HDAppsSupportTests HDLocalization.m tests/HDAppsSupportTests.m
compile_run HDStoreIconsTests HDLocalization.m tests/HDStoreIconsTests.m
compile_run HDTextSupportTests tests/HDTextSupportTests.m
compile_run HDCacheSafetyTests tests/HDCacheSafetyTests.m
compile_run HDPlistEditorSupportTests tests/HDPlistEditorSupportTests.m
compile_run HDHexViewerHelpersTests tests/HDHexViewerHelpersTests.m
compile_run HDArchiveTests HDArchive.m HDLocalization.m tests/HDArchiveTests.m -lz
compile_run HDSyntaxTests HDSyntax.m tests/HDSyntaxTests.m
compile_run HDWebSupportTests tests/HDWebSupportTests.m
compile_run HDMediaStreamTests HDMediaStream.m tests/HDMediaStreamTests.m -framework AVFoundation -framework UniformTypeIdentifiers
compile_run HDSQLiteSaveTests HDEngine.m HDLocalization.m HDCore.m tests/HDSQLiteSaveTests.m -lsqlite3
compile_run HDSQLiteSupportTests HDLocalization.m tests/HDSQLiteSupportTests.m -lsqlite3
compile_run HDTrashTests HDEngine.m HDLocalization.m HDCore.m tests/HDTrashTests.m -lsqlite3
compile_run HDInspectorTests -DHD_INSPECTOR_TESTING HDLocalization.m HDArchive.m HDInspector.m tests/HDInspectorTests.m -framework JavaScriptCore -lz
compile_run HDCrashTests HDCrash.m tests/HDCrashTests.m
compile_run HDLaunchServicesTests -DHD_LS_TESTING HDLaunchServices.m HDLocalization.m tests/HDLaunchServicesTests.m

printf '\n== HDLocalizationTests (runtime, all languages) ==\n'
localization_status=0
run_bounded "$TEST_TIMEOUT" tests/run_localization_tests.sh > "$OUT/localization-runtime.log" 2>&1 || localization_status=$?
if [[ $localization_status -ne 0 ]]; then
    cat "$OUT/localization-runtime.log" >&2
    [[ $localization_status -eq 124 ]] && echo "TIMEOUT: localization tests did not finish within ${TEST_TIMEOUT}s" >&2
    exit 1
fi
tail -1 "$OUT/localization-runtime.log"

printf '\n== Python release and static UI checks ==\n'
python_status=0
run_bounded "$TEST_TIMEOUT" python3 -m unittest discover -s tests -p 'test_*.py' -v > "$OUT/python-tests.log" 2>&1 || python_status=$?
if [[ $python_status -ne 0 ]]; then
    cat "$OUT/python-tests.log" >&2
    [[ $python_status -eq 124 ]] && echo "TIMEOUT: Python tests did not finish within ${TEST_TIMEOUT}s" >&2
    exit 1
fi
tail -5 "$OUT/python-tests.log"
browser_status=0
run_bounded "$TEST_TIMEOUT" python3 tests/browser_ui_regressions.py > "$OUT/browser-ui.log" 2>&1 || browser_status=$?
cat "$OUT/browser-ui.log"
if [[ $browser_status -ne 0 ]]; then
    [[ $browser_status -eq 124 ]] && echo "TIMEOUT: browser UI checks did not finish within ${TEST_TIMEOUT}s" >&2
    exit 1
fi

if [[ "${HD_SKIP_IOS_CHECK:-0}" != 1 ]]; then
    printf '\n== Strict iOS arm64 syntax/link checks ==\n'
    IOS_SDK=$(xcrun --sdk iphoneos --show-sdk-path)
    MIN_OS=$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' Info.plist)
    SOURCES=(HDCore.m HDAccess.m HDEngine.m HDScanTask.m HDLocalization.m HDLaunchServices.m HDUI.m HDSharing.m HDApps.m HDCache.m HDPlistEditor.m HDHexViewer.m HDSQLiteViewer.m HDSQLiteSave.m HDHealth.m HDTrash.m HDArchive.m HDSyntax.m HDMediaStream.m HDWebServer.m HDTheme.m HDInspector.m HDShortcuts.m HDCrash.m main.m)
    FLAGS=(-fobjc-arc -fmodules "-fmodules-cache-path=$OUT/modules-ios" -arch arm64 "-miphoneos-version-min=$MIN_OS" -isysroot "$IOS_SDK" -Wall -Wextra -Werror -O2)
    xcrun --sdk iphoneos clang -fsyntax-only "${FLAGS[@]}" "${SOURCES[@]}" > "$OUT/ios-syntax.log" 2>&1 || {
        cat "$OUT/ios-syntax.log" >&2
        exit 1
    }
    xcrun --sdk iphoneos clang "${FLAGS[@]}" -framework UIKit -framework Foundation -framework Security -framework UniformTypeIdentifiers -framework JavaScriptCore -lsqlite3 -lz \
        "${SOURCES[@]}" -o "$OUT/HDFiles-link-check" > "$OUT/ios-link.log" 2>&1 || {
        cat "$OUT/ios-link.log" >&2
        exit 1
    }
    # The Shortcuts actions: the Swift file compiles against the same header
    # the Objective-C side implements, and links with it.
    xcrun --sdk iphoneos swiftc -target "arm64-apple-ios$MIN_OS" -sdk "$IOS_SDK" -module-name HDFiles -parse-as-library -O \
        -swift-version 5 -warnings-as-errors -module-cache-path "$OUT/modules-swift" -import-objc-header HDShortcuts.h \
        -c HDShortcuts.swift -o "$OUT/HDShortcutsIntents.o" > "$OUT/ios-swift.log" 2>&1 || {
        cat "$OUT/ios-swift.log" >&2
        exit 1
    }
    xcrun --sdk iphoneos clang "${FLAGS[@]}" -framework UIKit -framework Foundation -framework Security -framework UniformTypeIdentifiers -framework JavaScriptCore -lsqlite3 -lz \
        -L "$IOS_SDK/usr/lib/swift" "${SOURCES[@]}" "$OUT/HDShortcutsIntents.o" -o "$OUT/HDFiles-link-check-swift" > "$OUT/ios-link-swift.log" 2>&1 || {
        cat "$OUT/ios-link-swift.log" >&2
        exit 1
    }
    printf 'iOS syntax and link checks: PASS\n'
else
    printf '\niOS syntax/link checks explicitly skipped (HD_SKIP_IOS_CHECK=1).\n'
fi
plutil -lint Info.plist entitlements.plist | tee "$OUT/plist-lint.log"
bash -n build.sh tests/run_all_tests.sh tests/run_tests.sh tests/run_apps_tests.sh \
    tests/run_access_safety_tests.sh tests/run_hex_helpers_tests.sh tests/run_plist_tests.sh tests/run_launchservices_tests.sh tests/run_localization_tests.sh tests/run_scan_ui_tests.sh
printf '\nAll requested regression suites passed. Logs retained in: %s\n' "$OUT"

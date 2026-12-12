#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d "${TMPDIR:-/tmp}/wq-plist-tests.XXXXXX")
trap 'rm -rf "$OUT"' EXIT
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx clang -fobjc-arc -fmodules -isysroot "$SDK" \
    -Wall -Wextra -Werror -I. HDCore.m tests/HDCoreTests.m -o "$OUT/HDCoreTests"
xcrun --sdk macosx clang -fobjc-arc -fmodules -isysroot "$SDK" \
    -Wall -Wextra -Werror -I. tests/HDPlistEditorSupportTests.m -o "$OUT/HDPlistEditorSupportTests"
"$OUT/HDCoreTests"
"$OUT/HDPlistEditorSupportTests"

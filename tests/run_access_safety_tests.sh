#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Generated compiler output stays inside this worktree; fixtures use UUID temp paths.
OUT=.work/access-tests
mkdir -p "$OUT/tmp"
export TMPDIR="$PWD/$OUT/tmp/"
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx clang -fobjc-arc -fmodules -fmodules-cache-path="$OUT/ModuleCache" -isysroot "$SDK" \
    -Wall -Wextra -Werror -I. tests/HDAccessSafetyTests.m \
    -framework Foundation -o "$OUT/HDAccessSafetyTests"
"$OUT/HDAccessSafetyTests"
xcrun --sdk macosx clang -fobjc-arc -fmodules -fmodules-cache-path="$OUT/ModuleCache" -isysroot "$SDK" \
    -Wall -Wextra -Werror -I. tests/HDAccessMutationTests.m HDCore.m HDLocalization.m \
    -framework Foundation -o "$OUT/HDAccessMutationTests"
"$OUT/HDAccessMutationTests"
xcrun --sdk macosx clang -fobjc-arc -fmodules -fmodules-cache-path="$OUT/ModuleCache" -isysroot "$SDK" \
    -Wall -Wextra -Werror -I. tests/HDAccessTreeTests.m HDCore.m HDLocalization.m \
    -framework Foundation -o "$OUT/HDAccessTreeTests"
"$OUT/HDAccessTreeTests"
xcrun --sdk macosx clang -fobjc-arc -fmodules -fmodules-cache-path="$OUT/ModuleCache" -isysroot "$SDK" \
    -Wall -Wextra -Werror -I. tests/HDAccessCopyTests.m HDCore.m HDLocalization.m \
    -framework Foundation -o "$OUT/HDAccessCopyTests"
"$OUT/HDAccessCopyTests"

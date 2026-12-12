#!/usr/bin/env bash
# Runtime localization checks against the shipped .lproj tables, one process
# per language (the main bundle picks its language at launch).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d "${TMPDIR:-/tmp}/wq-localization-tests.XXXXXX")
trap 'rm -rf "$OUT"' EXIT
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx clang -fobjc-arc -fmodules -fmodules-cache-path="$OUT/modules" -isysroot "$SDK" \
    -Wall -Wextra -Werror -I. HDLocalization.m tests/HDLocalizationTests.m \
    -framework Foundation -o "$OUT/HDLocalizationTests"
for lproj in ./*.lproj; do
    cp -R "$lproj" "$OUT/"
done
# Every shipped language, taken from the .lproj folders (review DR-52).
for lproj in ./*.lproj; do
    language=$(basename "$lproj" .lproj)
    [ "$language" = Base ] && continue
    "$OUT/HDLocalizationTests" "$language" -AppleLanguages "($language)"
    # Picked in HD Files while iOS launches the app in another language, as
    # inside LiveContainer (#77): the picked table is used. The launch language
    # has to be another *shipped* one, or the bundle falls back to en and the
    # comparison below would be vacuous.
    other=ja; [ "$language" = ja ] && other=ko
    "$OUT/HDLocalizationTests" "$language" -AppleLanguages "($other)" -HDLanguage "$language"
done
# A pick the app doesn't ship (or a path) falls back to the launch language.
"$OUT/HDLocalizationTests" en -AppleLanguages "(en)" -HDLanguage xx
"$OUT/HDLocalizationTests" en -AppleLanguages "(en)" -HDLanguage ../tr

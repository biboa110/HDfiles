#!/usr/bin/env bash
# Publishes a GitHub release with an IPA attached.
#
#   GITHUB_TOKEN=ghp_… ./tools/release.sh ../HD-Files-1.0-beta-unsigned.ipa
#
# The token needs the "repo" scope (or "Contents: write" for a fine-grained
# token). SSH access to git does not cover the API, so the token is required
# here even though pushes work over SSH.
set -euo pipefail

REPO="${REPO:-marksvia/HDfiles}"
TAG="${TAG:-v1.0-beta}"
NAME="${NAME:-HD Files 1.0 beta}"
IPA="${1:?usage: release.sh <ipa>}"
[[ -f "$IPA" ]] || { echo "no such file: $IPA" >&2; exit 1; }
: "${GITHUB_TOKEN:?set GITHUB_TOKEN (repo scope)}"

api="https://api.github.com/repos/$REPO"

echo "== release $TAG"
release=$(curl -fsS -X POST \
    -H "Authorization: Bearer $GITHUB_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    "$api/releases" \
    -d "{\"tag_name\":\"$TAG\",\"name\":\"$NAME\",\"body\":\"HD Files 1.0 beta. Developer sandbox, not for ordinary users; writes to system-owned files are not persistent.\",\"draft\":false,\"prerelease\":true}")
id=$(printf '%s' "$release" | sed -n 's/.*"id": *\([0-9][0-9]*\).*/\1/p' | head -1)
[[ -n "$id" ]] || { echo "could not create the release: $release" >&2; exit 1; }

echo "== upload $(basename "$IPA")"
curl -fsS -X POST \
    -H "Authorization: Bearer $GITHUB_TOKEN" \
    -H "Content-Type: application/octet-stream" \
    --data-binary @"$IPA" \
    "https://uploads.github.com/repos/$REPO/releases/$id/assets?name=$(basename "$IPA")" >/dev/null

echo "== https://github.com/$REPO/releases/tag/$TAG"

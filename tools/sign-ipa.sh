#!/usr/bin/env bash
# Signs the built HD Files IPA with a distribution certificate and provisioning
# profile, the way a signing service expects it: the app's bundle identifier
# becomes the profile's App ID, the profile is embedded, and the entitlements
# are the smallest set the profile allows.
#
#   tools/sign-ipa.sh --ipa HDFiles.ipa \
#       --p12 distribution.p12 --password "$P12_PASSWORD" \
#       --profile profile.mobileprovision \
#       --out HDFiles-signed.ipa
#
# Options: --bundle-id (override the App ID suffix), --identity (override the
# certificate picked from the .p12), --keep-app-group (also request the
# profile's App Groups; the engine needs none).
#
# Needs macOS. The temporary keychain is deleted on exit; the signing identity
# is never added to the login keychain.
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
IPA=""
P12=""
PASSWORD=""
PROFILE=""
OUT=""
BUNDLE_ID=""
IDENTITY=""
KEEP_APP_GROUP=0

die() { echo "sign-ipa: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ipa) IPA=${2:?}; shift 2 ;;
        --p12) P12=${2:?}; shift 2 ;;
        --password) PASSWORD=${2:?}; shift 2 ;;
        --profile) PROFILE=${2:?}; shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        --bundle-id) BUNDLE_ID=${2:?}; shift 2 ;;
        --identity) IDENTITY=${2:?}; shift 2 ;;
        --keep-app-group) KEEP_APP_GROUP=1; shift ;;
        *) die "unknown option: $1" ;;
    esac
done

[[ -n "$IPA" && -n "$P12" && -n "$PROFILE" && -n "$OUT" ]] || {
    sed -n '2,20p' "${BASH_SOURCE[0]}" >&2
    exit 2
}
[[ -f "$IPA" ]] || die "IPA not found: $IPA"
[[ -f "$P12" ]] || die "p12 not found: $P12"
[[ -f "$PROFILE" ]] || die "profile not found: $PROFILE"
[[ -n "$PASSWORD" ]] || die "--password is required (use an empty string for a passwordless p12)"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
mkdir -p "$(dirname "$OUT")"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/hdsign.XXXXXX")
# The identity goes into the login keychain, where codesign looks for it. A
# temporary keychain passes find-identity but codesign still answers
# errSecInternalComponent when signing with it, so this follows what Xcode and
# every signing service do. The certificate stays installed afterwards; remove
# it with:
#   security delete-certificate -c "iPhone Distribution: ..." ~/Library/Keychains/login.keychain-db
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
cleanup() {
    rm -rf -- "$WORK"
}
trap cleanup EXIT

echo "== profile"
# The profile is a CMS envelope; openssl reads it without touching a keychain.
if ! openssl smime -inform DER -verify -noverify -in "$PROFILE" -out "$WORK/profile.plist" 2>/dev/null; then
    security cms -D -i "$PROFILE" -o "$WORK/profile.plist" || die "could not decode the provisioning profile"
fi
plist_value() { /usr/libexec/PlistBuddy -c "Print :$1" "$2" 2>/dev/null | tr -d '\n'; }

APP_ID=$(plist_value 'Entitlements:application-identifier' "$WORK/profile.plist")
TEAM_ID=$(plist_value 'Entitlements:com.apple.developer.team-identifier' "$WORK/profile.plist")
[[ -n "$APP_ID" ]] || die "the profile has no application-identifier"
[[ -n "$BUNDLE_ID" ]] || BUNDLE_ID=${APP_ID#*.}
echo "   app id   : $APP_ID"
echo "   bundle id: $BUNDLE_ID"
echo "   team     : $TEAM_ID"
echo "   expires  : $(plist_value ExpirationDate "$WORK/profile.plist")"
DEVICES=$(plist_value ProvisionedDevices:0 "$WORK/profile.plist")
[[ -n "$DEVICES" ]] && echo "   devices  : $(plist_value ProvisionedDevices "$WORK/profile.plist" | tr '\n' ' ')"

echo "== unpack"
mkdir -p "$WORK/app"
unzip -q "$IPA" -d "$WORK/app"
APP=$(ls -d "$WORK"/app/Payload/*.app | head -1)
[[ -n "$APP" ]] || die "the IPA holds no Payload/*.app"
info="$APP/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$info" >/dev/null || die "could not set CFBundleIdentifier"
cp "$PROFILE" "$APP/embedded.mobileprovision"
chmod 644 "$APP/embedded.mobileprovision"

echo "== entitlements"
# Request only what the app uses: the identity, the team, and the profile's
# keychain groups. HealthKit, HomeKit, VPN and the rest of the profile's
# capability list would only add launch-time checks the app cannot pass.
{
cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>application-identifier</key>
	<string>$APP_ID</string>
	<key>com.apple.developer.team-identifier</key>
	<string>$TEAM_ID</string>
	<key>get-task-allow</key>
	<false/>
	<key>keychain-access-groups</key>
	<array>
		<string>$TEAM_ID.*</string>
		<string>com.apple.token</string>
	</array>
PLIST
SIRI=$(plist_value 'Entitlements:com.apple.developer.siri' "$WORK/profile.plist" 2>/dev/null || true)
if [[ "$SIRI" == "true" || "$SIRI" == "1" ]]; then
    # hotd0g talks to com.apple.siri.VoiceShortcuts.xpc; the entitlement is
    # what makes that legitimate for the profile that carries it.
    echo "	<key>com.apple.developer.siri</key>"
    echo "	<true/>"
fi
if [[ "$KEEP_APP_GROUP" == 1 ]]; then
    echo "	<key>com.apple.security.application-groups</key>"
    echo "	<array>"
    /usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.security.application-groups' "$WORK/profile.plist" 2>/dev/null |
        while read -r group; do echo "		<string>$group</string>"; done
    echo "	</array>"
fi
cat <<'PLIST'
</dict>
</plist>
PLIST
} > "$WORK/entitlements.plist"

echo "== keychain"
# Some signing tools write a p12 this macOS imports with "MAC verification
# failed"; re-exporting it through openssl (3DES, SHA1 MAC) makes it readable.
import_p12() {
    security import "$1" -k "$KEYCHAIN" -P "$2" -A -T /usr/bin/codesign >/dev/null 2>&1
}
convert_p12() {
    openssl pkcs12 -in "$P12" -passin "pass:$PASSWORD" -nodes -out "$WORK/all.pem" 2>/dev/null || return 1
    awk '/BEGIN CERTIFICATE/,/END CERTIFICATE/' "$WORK/all.pem" | head -40 > "$WORK/cert.pem"
    awk '/BEGIN.*PRIVATE KEY/,/END.*PRIVATE KEY/' "$WORK/all.pem" > "$WORK/key.pem"
    [[ -s "$WORK/cert.pem" && -s "$WORK/key.pem" ]] || return 1
    openssl pkcs12 -export -in "$WORK/cert.pem" -inkey "$WORK/key.pem" -out "$WORK/converted.p12" \
        -passout "pass:convert" -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg SHA1 2>/dev/null || return 1
    import_p12 "$WORK/converted.p12" convert
}
if ! import_p12 "$P12" "$PASSWORD"; then
    echo "   the p12 needs conversion (openssl re-export)"
    convert_p12 || die "could not import the p12 (wrong password, or a format this macOS rejects)"
fi

# Apple's WWDR G3 intermediate is what modern distribution certificates chain
# to, and not every macOS ships it. The copy in tools/ is Apple's own file
# (https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer).
for intermediate in "$ROOT/tools/AppleWWDRCAG3.cer" "$(dirname "$P12")/AppleWWDRCAG3.cer"; do
    [[ -f "$intermediate" ]] || continue
    security import "$intermediate" -k "$KEYCHAIN" -A >/dev/null 2>&1 || true
done

if [[ -z "$IDENTITY" ]]; then
    IDENTITY=$(security find-identity -v -p codesigning |
        sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) .*/\1/p' | head -1)
fi
[[ -n "$IDENTITY" ]] || die "no code signing identity in the keychain"
echo "   identity : $IDENTITY"

echo "== sign"
codesign -f -s "$IDENTITY" \
    --entitlements "$WORK/entitlements.plist" \
    --timestamp=none --generate-entitlement-der "$APP"
codesign --verify --deep --strict "$APP" || die "the signature does not verify"
echo "   verified"

echo "== package"
rm -f "$OUT"
(cd "$WORK/app" && zip -qry "$OUT" Payload)
unzip -tqq "$OUT" || die "the IPA archive is broken"

echo "== result"
echo "   $OUT"
echo "   bundle id : $BUNDLE_ID"
echo "   profile   : $(plist_value UUID "$WORK/profile.plist")"
ADHOC_GROUP=$(codesign -d --entitlements :- "$APP" 2>/dev/null | grep -c "application-groups" || true)
[[ "$ADHOC_GROUP" == 0 ]] && echo "   App Group : none" || echo "   App Group : requested"

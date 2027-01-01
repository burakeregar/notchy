#!/bin/bash
# Archives the NotchyMobile iPhone app, exports an IPA signed for the team's registered
# devices, and publishes it where Notchy serves it for over-the-air installs:
#   ~/Library/Application Support/Notchy/Mobile/NotchyMobile.ipa
#   ~/Library/Application Support/Notchy/Mobile/NotchyMobile.json
#
# Usage: scripts/build-mobile.sh
# Environment:
#   NOTCHY_MOBILE_EXPORT_METHOD  export method (default: debugging, i.e. development signing;
#                                release-testing is Ad Hoc)
#   NOTCHY_MOBILE_BUILD          build number (default: current time, YYYYMMDDHHMM)
#   NOTCHY_ASC_KEY_PATH, NOTCHY_ASC_KEY_ID, NOTCHY_ASC_ISSUER_ID
#                                optional App Store Connect API key (.p8) that lets
#                                xcodebuild create profiles without an account in Xcode
#
# Build products stay in .build.noindex/ (hidden from Spotlight). This script never touches
# /Applications or the running Notchy.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOBILE="$ROOT/NotchyMobile"
PROJECT="$MOBILE/NotchyMobile.xcodeproj"
OUT="$ROOT/.build.noindex/mobile"
DERIVED="$ROOT/.build.noindex/mobile-dd"
ARCHIVE="$OUT/NotchyMobile.xcarchive"
EXPORT="$OUT/export"
DEST="$HOME/Library/Application Support/Notchy/Mobile"
METHOD="${NOTCHY_MOBILE_EXPORT_METHOD:-debugging}"
BUILD_NUMBER="${NOTCHY_MOBILE_BUILD:-$(date +%Y%m%d%H%M)}"
LOG="$OUT/xcodebuild.log"

AUTH=()
if [[ -n "${NOTCHY_ASC_KEY_PATH:-}" && -n "${NOTCHY_ASC_KEY_ID:-}" && -n "${NOTCHY_ASC_ISSUER_ID:-}" ]]; then
    AUTH=(-authenticationKeyPath "$NOTCHY_ASC_KEY_PATH" -authenticationKeyID "$NOTCHY_ASC_KEY_ID" -authenticationKeyIssuerID "$NOTCHY_ASC_ISSUER_ID")
fi

TEAM_ID="$(awk '/DEVELOPMENT_TEAM:/ { print $2; exit }' "$MOBILE/project.yml")"

fail() {
    echo "" >&2
    echo "error: $1" >&2
    if [[ -f "$LOG" ]]; then
        echo "" >&2
        echo "Last lines of $LOG:" >&2
        grep -E "error:|Error |requires a provisioning profile|No profiles|No Account|device" "$LOG" | sort -u | tail -15 >&2 || true
    fi
    cat >&2 <<'EOF'

Next steps:
  - The iPhone must be registered in the team before a build can include it. Connect it to
    this Mac once and open Xcode (Window > Devices and Simulators) with the team's account
    signed in (Xcode > Settings > Accounts), or register its UDID with `asc devices register`
    or at developer.apple.com > Devices.
  - "No Account for Team": sign in to Xcode (Xcode > Settings > Accounts) with an account in
    the team, or set NOTCHY_ASC_KEY_PATH, NOTCHY_ASC_KEY_ID and NOTCHY_ASC_ISSUER_ID to an App
    Store Connect API key so xcodebuild can create the profile on its own.
  - "No profiles ... were found": the profile is created on the first successful run once
    the account (or API key) works and at least one device is registered.
  - Then run scripts/build-mobile.sh again.
EOF
    exit 1
}

mkdir -p "$OUT"
: > "$LOG"

# project.yml is the source of truth; regenerate when it changed and xcodegen is present.
if command -v xcodegen >/dev/null 2>&1 && [[ "$MOBILE/project.yml" -nt "$PROJECT/project.pbxproj" ]]; then
    echo "==> Regenerating the Xcode project"
    (cd "$MOBILE" && xcodegen --quiet)
fi

echo "==> Archiving NotchyMobile (Release, build $BUILD_NUMBER)"
rm -rf "$ARCHIVE" "$EXPORT"
if ! xcodebuild archive \
    -project "$PROJECT" \
    -scheme NotchyMobile \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "$ARCHIVE" \
    -derivedDataPath "$DERIVED" \
    -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    >>"$LOG" 2>&1; then
    fail "xcodebuild archive failed."
fi

echo "==> Exporting the IPA (method: $METHOD)"
OPTIONS="$OUT/ExportOptions.plist"
cat > "$OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>$METHOD</string>
    <key>teamID</key>
    <string>$TEAM_ID</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>compileBitcode</key>
    <false/>
    <key>thinning</key>
    <string>&lt;none&gt;</string>
    <key>stripSwiftSymbols</key>
    <true/>
</dict>
</plist>
EOF
if ! xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportPath "$EXPORT" \
    -exportOptionsPlist "$OPTIONS" \
    -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} \
    >>"$LOG" 2>&1; then
    fail "xcodebuild -exportArchive failed."
fi

IPA="$(find "$EXPORT" -maxdepth 1 -name '*.ipa' | head -1)"
[[ -n "$IPA" ]] || fail "The export produced no IPA."

echo "==> Reading the build's version and provisioning profile"
WORK="$(mktemp -d "$OUT/inspect.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
unzip -q "$IPA" 'Payload/*.app/Info.plist' 'Payload/*.app/embedded.mobileprovision' -d "$WORK" \
    || fail "Couldn't read Info.plist and embedded.mobileprovision from the IPA."
APP="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)"
VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Info.plist")"
BUILD="$(plutil -extract CFBundleVersion raw -o - "$APP/Info.plist")"
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw -o - "$APP/Info.plist")"
security cms -D -i "$APP/embedded.mobileprovision" > "$WORK/profile.plist" 2>/dev/null \
    || fail "Couldn't decode the provisioning profile."
EXPIRY_ISO="$(plutil -extract ExpirationDate raw -o - "$WORK/profile.plist")"
EXPIRES_AT="$(TZ=UTC date -j -f "%Y-%m-%dT%H:%M:%SZ" "$EXPIRY_ISO" +%s)"
DEVICE_COUNT="$(plutil -extract ProvisionedDevices raw -o - "$WORK/profile.plist" 2>/dev/null || echo "?")"

echo "==> Publishing to $DEST"
mkdir -p "$DEST"
cp "$IPA" "$DEST/NotchyMobile.ipa.tmp"
mv -f "$DEST/NotchyMobile.ipa.tmp" "$DEST/NotchyMobile.ipa"
cat > "$DEST/NotchyMobile.json.tmp" <<EOF
{"version": "$VERSION", "build": "$BUILD", "bundleId": "$BUNDLE_ID", "expiresAt": $EXPIRES_AT}
EOF
mv -f "$DEST/NotchyMobile.json.tmp" "$DEST/NotchyMobile.json"

echo ""
echo "Done: NotchyMobile $VERSION ($BUILD), $BUNDLE_ID"
echo "  Profile expires $EXPIRY_ISO; devices in the profile: $DEVICE_COUNT"
echo "  IPA:      $DEST/NotchyMobile.ipa"
echo "  Metadata: $DEST/NotchyMobile.json"
echo "On the iPhone: Notchy app > a Mac's controls > Update App (or install from Safari)."

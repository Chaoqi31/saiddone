#!/usr/bin/env bash
# Sign with Developer ID, build a DMG, notarize, and staple — the whole "shippable to strangers"
# pipeline. Needs a paid Apple Developer account (one-time external dependency the agent can't supply).
#
# Set these first:
#   export DEVID="Developer ID Application: Your Name (TEAMID)"   # cert installed in your keychain
#   export APPLE_ID="you@example.com"
#   export TEAM_ID="TEAMID"
#   export APP_PW="xxxx-xxxx-xxxx-xxxx"   # app-specific password from appleid.apple.com
# Then: ./scripts/notarize.sh
set -euo pipefail
cd "$(dirname "$0")/.."
: "${DEVID:?set DEVID}"; : "${APPLE_ID:?set APPLE_ID}"; : "${TEAM_ID:?set TEAM_ID}"; : "${APP_PW:?set APP_PW}"

SAIDDONE_REQUIRE_METAL="${SAIDDONE_REQUIRE_METAL:-1}" ./scripts/bundle.sh
APP="dist/SaidDone.app"; DMG="dist/SaidDone.dmg"

echo "Signing with Developer ID (inside-out, hardened runtime)…"
while IFS= read -r -d '' bin; do
  codesign --force --options runtime --timestamp --sign "$DEVID" "$bin"
done < <(find "$APP/Contents" -type f \( -name '*.dylib' -o -name '*.so' \) -print0)

while IFS= read -r item; do
  [[ -n "$item" ]] || continue
  if [[ "$item" == *.bundle && ! -f "$item/Info.plist" && ! -f "$item/Contents/Info.plist" ]]; then
    continue
  fi
  codesign --force --options runtime --timestamp --sign "$DEVID" "$item"
done < <(
  find "$APP/Contents" -mindepth 1 -maxdepth 4 -type d \
    \( -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o -name '*.app' -o -name '*.bundle' \) \
    | awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2-
)

codesign --force --options runtime --timestamp --entitlements scripts/SaidDone.entitlements --sign "$DEVID" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "Building DMG…"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
hdiutil create -volname "SaidDone" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
codesign --force --timestamp --sign "$DEVID" "$DMG"

echo "Notarizing (waits for Apple)…"
xcrun notarytool submit "$DMG" --apple-id "$APPLE_ID" --team-id "$TEAM_ID" --password "$APP_PW" --wait

echo "Stapling…"
xcrun stapler staple "$APP"
xcrun stapler staple "$DMG"
echo "Done -> $DMG (notarized; others can open it without Gatekeeper warnings)."

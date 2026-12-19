#!/usr/bin/env bash
# Builds, signs, and packages MuMoDesk.app for Apple Silicon into artifacts/macos/:
#   MuMoDesk.app   Release build, Hardened Runtime, no extra entitlements
#   MuMoDesk-<version>.dmg
# Signing identity: $MUMODESK_SIGN_IDENTITY, else the first "Developer ID Application", else the
# first "Apple Development" (runs on this Mac only). With $MUMODESK_NOTARY_PROFILE (a
# `xcrun notarytool store-credentials` profile) and a Developer ID identity, the DMG is notarized
# and stapled. Usage: scripts/release-macos.sh
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="$root/artifacts/macos"
derived="$out/DerivedData"
cd "$root"

identity="${MUMODESK_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  identities="$(security find-identity -v -p codesigning)"
  identity="$(grep -o '"Developer ID Application: [^"]*"' <<<"$identities" | head -1 | tr -d '"' || true)"
  [[ -n "$identity" ]] || identity="$(grep -o '"Apple Development: [^"]*"' <<<"$identities" | head -1 | tr -d '"' || true)"
fi
[[ -n "$identity" ]] || { echo "No code signing identity found." >&2; exit 1; }
team="$(security find-certificate -c "$identity" -p | openssl x509 -noout -subject -nameopt multiline \
  | awk -F' = ' '/organizationalUnitName/ {print $2; exit}')"
distributable=false
[[ "$identity" == "Developer ID Application:"* ]] && distributable=true
echo "Signing with: $identity (team $team)"

scripts/build-macos-ffi.sh
(cd macos/MuMoDesk && xcodegen generate --quiet)
rm -rf "$out"
xcodebuild -quiet -project macos/MuMoDesk/MuMoDesk.xcodeproj -scheme MuMoDesk -configuration Release \
  -derivedDataPath "$derived" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" DEVELOPMENT_TEAM="$team" \
  ENABLE_HARDENED_RUNTIME=YES CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS="--timestamp" \
  build
cp -R "$derived/Build/Products/Release/MuMoDesk.app" "$out/"
app="$out/MuMoDesk.app"

codesign --verify --deep --strict --verbose=2 "$app"
signature="$(codesign -dv "$app" 2>&1)"
grep -q 'flags=.*runtime' <<<"$signature" || { echo "Hardened Runtime is off." >&2; exit 1; }
# No entitlements at all: no sandbox, and get-task-allow would fail notarization.
[[ -z "$(codesign -d --entitlements - "$app" 2>/dev/null)" ]] || { echo "Unexpected entitlements." >&2; exit 1; }

version="$(defaults read "$app/Contents/Info.plist" CFBundleShortVersionString)"
dmg="$out/MuMoDesk-$version.dmg"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
cp -R "$app" "$staging/"
ln -s /Applications "$staging/Applications"
hdiutil create -quiet -volname MuMoDesk -srcfolder "$staging" -format UDZO -ov "$dmg"
codesign --sign "$identity" --timestamp "$dmg"

if [[ "$distributable" == true && -n "${MUMODESK_NOTARY_PROFILE:-}" ]]; then
  xcrun notarytool submit "$dmg" --keychain-profile "$MUMODESK_NOTARY_PROFILE" --wait
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl -a -vv -t open --context context:primary-signature "$dmg"
  spctl -a -vv "$app"
else
  echo "Not notarized: needs a Developer ID identity and MUMODESK_NOTARY_PROFILE."
  echo "Gatekeeper on other Macs will refuse this build; spctl says:"
  spctl -a -vv "$app" 2>&1 || true
fi
du -sh "$app" "$dmg"

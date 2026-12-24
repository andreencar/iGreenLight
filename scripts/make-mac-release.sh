#!/bin/zsh
# Builds the Mac app as a download: signed with Developer ID, notarized by Apple, in a .dmg that opens without a
# Gatekeeper warning.
#   scripts/make-mac-release.sh [--upload] [output-dir]
# The result is <output-dir>/iGreenLight-<version>.dmg. --upload attaches it to the GitHub release of tag v<version>
# (the one the Release workflow makes for the .ipa) and adds it to that release's SHA256SUMS.txt.
#
# Needs, once per Mac:
#   1. A "Developer ID Application" certificate in the keychain (Xcode → Settings → Accounts → Manage Certificates),
#      and its team in Config/Local.xcconfig.
#   2. Notary credentials saved under the profile name iGreenLight-notary:
#        xcrun notarytool store-credentials iGreenLight-notary --apple-id <you> --team-id <team>
#      (it asks for an app-specific password from account.apple.com).
#
# To try the build and packaging without either: SIGN_IDENTITY="Apple Development" NOTARIZE=0 scripts/make-mac-release.sh
# That .dmg only opens on this Mac; --upload refuses it.
set -e
set -o pipefail
ROOT=${0:A:h:h}
UPLOAD=0
if [[ $1 == --upload ]]; then UPLOAD=1; shift; fi
OUT=${1:-$ROOT/build/dmg}
IDENTITY=${SIGN_IDENTITY:-Developer ID Application}
PROFILE=${NOTARY_PROFILE:-iGreenLight-notary}
NOTARIZE=${NOTARIZE:-1}
DERIVED=$ROOT/build
cd "$ROOT"

fail() { echo "error: $*" >&2; exit 1; }

[[ $(security find-identity -v -p codesigning) == *"\"$IDENTITY"* ]] \
  || fail "no \"$IDENTITY\" certificate in the keychain (see the top of this script)"
if [[ $NOTARIZE == 1 ]]; then
  xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 \
    || fail "no working notary credentials under the profile \"$PROFILE\" (see the top of this script)"
fi
if [[ $UPLOAD == 1 ]]; then
  [[ $NOTARIZE == 1 && $IDENTITY == "Developer ID Application"* ]] || fail "--upload needs a notarized Developer ID build"
  [[ -z $(git status --porcelain --untracked-files=no) ]] || fail "--upload needs a clean working tree, so the download matches its tag"
fi

echo "== build"
# A clean build, so that nothing keeps a signature from an earlier build with another identity.
# --timestamp is added to each target's own signing flags (the helper sets --identifier), and notarization requires it.
# Without the base entitlements a plain build would carry get-task-allow, which notarization rejects.
LOG=$(xcodebuild clean build -project iGreenLight.xcodeproj -scheme iGreenLight -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" \
  CODE_SIGN_IDENTITY="$IDENTITY" 'OTHER_CODE_SIGN_FLAGS=$(inherited) --timestamp' \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO 2>&1) || true
echo "$LOG" | grep -E "\.swift:[0-9]+:[0-9]+: error:|error: |\*\* BUILD" || true
echo "$LOG" | grep -q "BUILD SUCCEEDED" || fail "build failed"
APP="$DERIVED/Build/Products/Release/iGreenLight.app"
[ -d "$APP" ] || fail "no app at $APP"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")

SPARKLE_KEY=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$APP/Contents/Info.plist")
SPARKLE_BIN="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"
if [[ -n "$SPARKLE_KEY" ]]; then
  [[ "$NOTARIZE" == 1 ]] || fail "Sparkle releases require notarization"
  [[ "$("$SPARKLE_BIN/generate_keys" --account iGreenLight -p)" == "$SPARKLE_KEY" ]] \
    || fail "the Sparkle signing key does not match SUPublicEDKey"
  if [[ "$UPLOAD" == 1 ]]; then
    export GH_REPO=andreencar/iGreenLight
    gh release view mac-updates >/dev/null || fail "create the mac-updates release first (see CONTRIBUTING.md)"
  fi
else
  echo "No SPARKLE_PUBLIC_KEY configured. Publishing the DMG alone will not update the Sparkle feed."
fi

# Xcode signs Sparkle.framework when it copies it, but not the programs inside: they keep Sparkle's ad-hoc signature,
# which notarization rejects. Sign them from the inside out, then the app, whose seal covers the framework.
# (Not with --deep: it breaks the sandboxed services.) The download service is for apps without network access.
echo "== sign Sparkle's helpers"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
[ -d "$SPARKLE/Versions/B" ] || fail "no Sparkle.framework in the app, or its layout changed"
rm -rf "$SPARKLE/Versions/B/XPCServices/Downloader.xpc"
SPARKLE_CODE=("$SPARKLE/Versions/B/XPCServices/Installer.xpc" "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app")
for CODE in $SPARKLE_CODE "$SPARKLE"; do
  codesign --force --sign "$IDENTITY" --options runtime --timestamp "$CODE"
done
codesign --force --sign "$IDENTITY" --options runtime --timestamp --preserve-metadata=identifier,entitlements "$APP"

echo "== check the signature"
codesign --verify --deep --strict "$APP"
HELPER="$APP/Contents/MacOS/awdl-helper"
ENTITLEMENTS=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)
[[ $ENTITLEMENTS == *com.apple.security.app-sandbox* ]] || fail "the app lost its sandbox entitlement"
[[ $ENTITLEMENTS != *get-task-allow* ]] || fail "the app carries get-task-allow"
if [ -f "$HELPER" ]; then
  [[ $(codesign -d --entitlements - --xml "$HELPER" 2>/dev/null) == *com.apple.security.app-sandbox* ]] \
    || fail "the AWDL helper lost its sandbox entitlement"
  [[ $(codesign -dvv "$HELPER" 2>&1) == *$'\nIdentifier=app.igreenlight.awdl-helper\n'* ]] || fail "the AWDL helper lost its identifier"
fi
for CODE in "$APP" "$HELPER" "$APP"/Contents/Frameworks/*(N) $SPARKLE_CODE; do
  [ -e "$CODE" ] || continue
  [[ $(codesign -dvv "$CODE" 2>&1) == *$'\nTimestamp='* ]] || fail "no secure timestamp on $CODE"
done

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait | tee "$WORK/notary.log"
  [[ $(<"$WORK/notary.log") == *"status: Accepted"* ]] && return 0
  ID=$(awk '/^ *id:/ { print $2; exit }' "$WORK/notary.log")
  [ -n "$ID" ] && xcrun notarytool log "$ID" --keychain-profile "$PROFILE" || true
  fail "Apple did not accept $1"
}

# The app is notarized and stapled by itself first, so that it still opens offline once it is out of the .dmg.
if [[ $NOTARIZE == 1 ]]; then
  echo "== notarize the app"
  ditto -c -k --keepParent "$APP" "$WORK/app.zip"
  notarize "$WORK/app.zip"
  xcrun stapler staple "$APP"
fi

echo "== make the .dmg"
mkdir -p "$WORK/dmg" "$OUT"
ditto "$APP" "$WORK/dmg/iGreenLight.app"
ln -s /Applications "$WORK/dmg/Applications"
DMG="$OUT/iGreenLight-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -quiet -volname "iGreenLight $VERSION" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"

if [[ $NOTARIZE == 1 ]]; then
  echo "== notarize the .dmg"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
fi

TAG="v$VERSION"
if [[ -n "$SPARKLE_KEY" ]]; then
  echo "== sign the final disk image and generate the Sparkle feed"
  mkdir "$WORK/feed"
  cp "$DMG" "$WORK/feed/"
  if [[ -f "$OUT/iGreenLight-$VERSION.html" ]]; then
    cp "$OUT/iGreenLight-$VERSION.html" "$WORK/feed/"
  fi
  "$SPARKLE_BIN/generate_appcast" --account iGreenLight --maximum-deltas 0 \
    --download-url-prefix "https://github.com/andreencar/iGreenLight/releases/download/$TAG/" \
    --embed-release-notes "$WORK/feed"
  grep -q 'sparkle:edSignature=' "$WORK/feed/appcast.xml" || fail "missing Sparkle signature"
  cp "$WORK/feed/appcast.xml" "$OUT/appcast.xml"
fi

if [[ $UPLOAD == 1 ]]; then
  echo "== upload to $TAG"
  [[ $(git rev-parse HEAD) == $(git rev-parse "$TAG^{commit}" 2>/dev/null) ]] || fail "HEAD is not the commit tagged $TAG"
  gh release view "$TAG" >/dev/null 2>&1 || fail "no GitHub release for $TAG yet (the Release workflow makes it from the tag)"
  gh release download "$TAG" --pattern SHA256SUMS.txt --dir "$WORK" 2>/dev/null || true
  touch "$WORK/SHA256SUMS.txt"
  grep -v " ${DMG:t}\$" "$WORK/SHA256SUMS.txt" > "$WORK/sums" || true
  (cd "$OUT" && shasum -a 256 "${DMG:t}") >> "$WORK/sums"
  mv "$WORK/sums" "$WORK/SHA256SUMS.txt"
  gh release upload "$TAG" "$DMG" "$WORK/SHA256SUMS.txt" --clobber
  # Only advertise an update after its disk image is available.
  if [[ -n "$SPARKLE_KEY" ]]; then
    gh release upload mac-updates "$WORK/feed/appcast.xml" --clobber
  fi
fi
echo "$DMG"

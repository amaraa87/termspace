#!/bin/sh
# Builds the Release app and puts it in a disk image: build/Termspace-<version>.dmg
# (open it and drag Termspace to Applications).
# Usage: scripts/package.sh [--sign "<identity>"]
#   default        the app is signed for this Mac only ("ad-hoc"). It runs here; macOS takes
#                  every rebuild for a new app and asks again for folder, microphone and
#                  automation access.
#   --sign ID      signs the app and the image with that identity, e.g.
#                  --sign "Developer ID Application". The keychain asks once for the key, and
#                  the time stamp needs the network. macOS then knows the app across rebuilds,
#                  and it is what notarizing (for other Macs) starts from.
# To update an installed copy: quit it, then replace the whole app (Finder's Replace).
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
IDENTITY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --sign) [ $# -ge 2 ] || { echo "--sign needs an identity" >&2; exit 2; }; IDENTITY=$2; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

PRODUCTS="$ROOT/build/DerivedData/Build/Products/Release"
BUILT="$PRODUCTS/Termspace.app"
xcodegen generate >/dev/null
# A clean product: nothing left over from an older build ends up in the image.
rm -rf "$BUILT" "$BUILT.dSYM"
# The build's own exit status decides, not what a filter of its output returns: a build that
# failed half-way can leave a partial app behind, and that must never be packaged.
LOG=$(mktemp "${TMPDIR:-/tmp}/termspace-build.XXXXXX")
if ! xcodebuild -project Termspace.xcodeproj -scheme Termspace -configuration Release \
  -derivedDataPath build/DerivedData build > "$LOG" 2>&1; then
  grep -E " error|BUILD" "$LOG" | sort -u >&2 || true
  echo "the Release build failed; nothing was packaged (full log: $LOG)" >&2
  exit 1
fi
grep -q "BUILD SUCCEEDED" "$LOG" || { echo "the Release build did not report success (log: $LOG)" >&2; exit 1; }
# The log goes, so what it says about deprecated calls is shown first.
grep -E "warning: .*deprecat" "$LOG" | sort -u >&2 || true
rm -f "$LOG"
[ -d "$BUILT" ] || { echo "the Release build made no app" >&2; exit 1; }
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUILT/Contents/Info.plist")

# Everything from here on works on a copy, so the build folder keeps what xcodebuild made.
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/termspace-dmg.XXXXXX")
MNT=$(mktemp -d "${TMPDIR:-/tmp}/termspace-mnt.XXXXXX")
trap 'hdiutil detach "$MNT" >/dev/null 2>&1 || true; rm -rf "$STAGE" "$MNT"' EXIT
APP="$STAGE/Termspace.app"
DMG="$ROOT/build/Termspace-$VERSION.dmg"
ditto "$BUILT" "$APP"
xattr -cr "$APP"

if [ -n "$IDENTITY" ]; then
  # Inside out: the framework first, then the app with its entitlements. Never --deep.
  # ponytail: the entitlements keep library validation off in this mode too (the ad-hoc build
  # needs that to load its own framework). With app and framework under one team it is not
  # needed: sign with a copy of the file without that key once notarization is set up.
  codesign --force --sign "$IDENTITY" --options runtime --timestamp "$APP/Contents/Frameworks/TerminalAdapter.framework"
  codesign --force --sign "$IDENTITY" --options runtime --timestamp --entitlements "$ROOT/Termspace.entitlements" "$APP"
  app_team=$(codesign -dvv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  framework_team=$(codesign -dvv "$APP/Contents/Frameworks/TerminalAdapter.framework" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  [ -n "$app_team" ] && [ "$app_team" = "$framework_team" ] || { echo "app and framework are not signed by one team ($app_team, $framework_team)" >&2; exit 1; }
fi

# What must be true of the app that goes into the image, whoever signed it.
codesign --verify --deep --strict "$APP"
codesign -dvv "$APP" 2>&1 | grep -q "flags=.*runtime" || { echo "the app is not under the hardened runtime" >&2; exit 1; }
entitlements=$(codesign -d --entitlements - "$APP" 2>/dev/null)
for key in automation.apple-events device.audio-input device.camera cs.disable-library-validation; do
  printf '%s' "$entitlements" | grep -q "com.apple.security.$key" || { echo "entitlement missing: $key" >&2; exit 1; }
done
if printf '%s' "$entitlements" | grep -q "get-task-allow"; then echo "the debugging entitlement is still in the app" >&2; exit 1; fi
[ "$(plutil -p "$APP/Contents/Info.plist" | grep -c UsageDescription)" -ge 13 ] || { echo "usage descriptions are missing from Info.plist" >&2; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" = "com.amaraa87.termspace" ] || { echo "wrong bundle identifier" >&2; exit 1; }
[ "$(ls "$APP/Contents/MacOS")" = "Termspace" ] || { echo "unexpected files beside the executable" >&2; exit 1; }
for notice in licenses/ghostty.txt licenses/gettext-libintl.txt licenses/freetype-FTL.txt LICENSE; do
  [ -s "$APP/Contents/Resources/$notice" ] || { echo "licence text missing from the app: $notice" >&2; exit 1; }
done

ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
# Their own error output shows (set -e stops the script at a failure, and the trap removes the stage).
hdiutil create -volname Termspace -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$DMG" >/dev/null
[ -z "$IDENTITY" ] || codesign --sign "$IDENTITY" --timestamp "$DMG"
hdiutil verify "$DMG" >/dev/null
hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DMG" >/dev/null
codesign --verify --deep --strict "$MNT/Termspace.app"
[ -L "$MNT/Applications" ] || { echo "the image has no Applications link" >&2; exit 1; }
hdiutil detach "$MNT" >/dev/null

# The symbols of this build, for reading a crash report later. The built app itself goes: it has
# the installed app's identity, and macOS could start it in place of the one in Applications.
rm -rf "$ROOT/build/Termspace-$VERSION.dSYM"
[ ! -d "$BUILT.dSYM" ] || mv "$BUILT.dSYM" "$ROOT/build/Termspace-$VERSION.dSYM"
rm -rf "$BUILT"

echo "$DMG"
if [ -n "$IDENTITY" ]; then
  authority=$(codesign -dvv "$DMG" 2>&1 | sed -n 's/^Authority=//p' | head -1)
  echo "signed by: $authority"
  case "$authority" in
    "Developer ID Application:"*) ;;
    *) echo "note: that is not a Developer ID certificate. The app runs on this Mac, but Apple will not notarize it." ;;
  esac
else
  echo "signed for this Mac only; for a Developer ID signature: scripts/package.sh --sign \"Developer ID Application\""
fi

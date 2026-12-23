#!/bin/bash
# Builds "OnSite.app" on this Mac.
# Needs Xcode 16+ or the Command Line Tools (install with: xcode-select --install).
# No Apple Developer account is needed: the app is ad-hoc signed.
set -euo pipefail
cd "$(dirname "$0")"

echo "==> Compiling (first build downloads dependencies and takes a few minutes)"
swift build -c release --product OnSite
BIN_DIR="$(swift build -c release --product OnSite --show-bin-path)"

APP="build/OnSite.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/OnSite" "$APP/Contents/MacOS/OnSite"
cp Packaging/Info.plist "$APP/Contents/Info.plist"
cp -R Web "$APP/Contents/Resources/Web"

echo "==> Making the app icon"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Packaging/AppIcon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Packaging/AppIcon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> Ad-hoc signing"
codesign --force --deep --sign - "$APP"
codesign --verify --verbose "$APP"

echo "==> Making the installer disk image"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Packaging/Info.plist)"
DMG="build/OnSite ${VERSION}.dmg"
STAGE="$(mktemp -d)/OnSite"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "OnSite" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
rm -rf "$(dirname "$STAGE")"
codesign --force --sign - "$DMG"

echo
echo "Done: $(pwd)/$APP"
echo "Installer: $(pwd)/$DMG"
echo "Open the app directly, or share the .dmg: open it and drag OnSite into Applications."
echo "On another Mac: if macOS blocks it, open System Settings > Privacy & Security and click Open Anyway."

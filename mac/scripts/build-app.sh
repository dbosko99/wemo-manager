#!/bin/bash
# Builds the app into mac/dist/.
#   --dmg      also make dist/Wemo Manager <version>.dmg (drag-to-Applications installer)
#   --install  also copy the app into /Applications (replacing an older copy)
# Usage:  scripts/build-app.sh [--dmg] [--install]
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Wemo Manager"            # the name people see; also change Brand.appName in Sources/WemoManagerApp/Brand.swift
APP="dist/${APP_NAME}.app"
VERSION="1.2.1"
BUILD="6"
BUNDLE_ID="com.wemomanager.mac"   # keep this the same: macOS ties permissions to it

echo "Building universal release binary (Apple Silicon + Intel)…"
# Ignore the "x86_64 is deprecated" warning: it refers to the build machine's
# macOS, not the app's minimum (macOS 15, checked below).
LOG="$(mktemp)"
if ! swift build -c release --arch arm64 --arch x86_64 --product WemoManager >"$LOG" 2>&1; then
  cat "$LOG" >&2; echo "Build failed." >&2; exit 1
fi
grep -v "x86_64 architecture is deprecated" "$LOG" | tail -1; rm -f "$LOG"
BIN=".build/release/WemoManager"
ARCHS="$(lipo -archs "$BIN")"
[[ "$ARCHS" == *x86_64* && "$ARCHS" == *arm64* ]] || { echo "Expected a universal binary, got: $ARCHS" >&2; exit 1; }
for a in x86_64 arm64; do
  MINOS="$(vtool -arch "$a" -show-build "$BIN" | awk '/minos/ {print $2}')"
  [[ "$MINOS" == "15.0" ]] || { echo "$a slice needs macOS $MINOS, expected 15.0" >&2; exit 1; }
done
echo "Universal binary OK: $ARCHS, macOS 15.0 or later."

echo "Assembling app bundle…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/WemoManager"

# Icon: 1024 master -> .iconset -> .icns
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Licences travel inside the app (the BSD part of pywemo requires it for binaries).
cp ../LICENSE "$APP/Contents/Resources/LICENSE.txt"
cp ../THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/Acknowledgements.txt"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key><string>WemoManager</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>Personal use. Local only: no cloud, no accounts, no analytics.</string>
  <!-- Shown by macOS the first time the app looks for devices on the network. -->
  <key>NSLocationUsageDescription</key><string>macOS only shows Wi-Fi network names to apps with Location access. ${APP_NAME} uses it to switch this Mac to a Wemo's setup network and back when you ask. Your location is never used or stored.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>macOS only shows Wi-Fi network names to apps with Location access. ${APP_NAME} uses it to switch this Mac to a Wemo's setup network and back when you ask. Your location is never used or stored.</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>${APP_NAME} finds your Wemo switches, dimmers and plugs on your home network. It only talks to devices on your own network.</string>
  <!-- HomeKit advertisements, used to show whether each device is in Apple Home. -->
  <key>NSBonjourServices</key><array><string>_hap._tcp</string></array>
  <!-- Wemo devices only speak plain HTTP on the local network. -->
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST

# Sign with the private certificate from scripts/make-signing-cert.sh, so the app
# keeps the same identity across rebuilds and macOS remembers its permissions.
# Without it, fall back to an ad-hoc signature (permissions must be re-allowed).
SIGN_NAME="Wemo Manager Local Signing"
SIGN_ID="$(security find-identity -p codesigning 2>/dev/null | awk -v n="\"$SIGN_NAME\"" 'index($0, n) {print $2; exit}')"
if [[ -n "$SIGN_ID" ]]; then
  codesign --force --sign "$SIGN_ID" --timestamp=none "$APP"
  codesign --verify --strict "$APP" && echo "Signature OK ($SIGN_NAME)."
else
  echo "No \"$SIGN_NAME\" certificate; using an ad-hoc signature. Run scripts/make-signing-cert.sh once to fix."
  codesign --force --sign - --timestamp=none "$APP"
  codesign --verify --strict "$APP" && echo "Signature OK (ad-hoc)."
fi

MAKE_DMG=0; INSTALL=0
for arg in "$@"; do
  case "$arg" in
    --dmg) MAKE_DMG=1 ;;
    --install) INSTALL=1 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [[ $MAKE_DMG == 1 ]]; then
  DMG="dist/${APP_NAME} ${VERSION}.dmg"
  WORK="$(mktemp -d)"
  STAGE="$WORK/stage"
  mkdir -p "$STAGE/.background"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"

  # Window background (1x + 2x combined so it's sharp on Retina screens).
  swift scripts/make-dmg-background.swift "$WORK/bg" "$APP_NAME" >/dev/null
  tiffutil -cathidpicheck "$WORK/bg/background.png" "$WORK/bg/background@2x.png" \
    -out "$STAGE/.background/background.tiff" >/dev/null 2>&1

  # Build a writable image, lay out its window in Finder, then compress it.
  hdiutil detach "/Volumes/${APP_NAME}" >/dev/null 2>&1 || true
  hdiutil create -volname "${APP_NAME}" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$WORK/rw.dmg" >/dev/null
  DEV="$(hdiutil attach -readwrite -noverify -noautoopen "$WORK/rw.dmg" | awk '/Apple_HFS/ {print $1; exit}')"
  # Icon centres match scripts/make-dmg-background.swift (app at 170,200; Applications at 470,200).
  if ! osascript <<OSA >/dev/null
on styleWindow()
  tell application "Finder"
    tell disk "${APP_NAME}"
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set the bounds of container window to {200, 140, 840, 590}
      set opts to the icon view options of container window
      set arrangement of opts to not arranged
      set icon size of opts to 128
      set text size of opts to 13
      set background picture of opts to file ".background:background.tiff"
      set position of item "${APP_NAME}.app" of container window to {170, 200}
      set position of item "Applications" of container window to {470, 200}
      update without registering applications
      delay 2
      close
    end tell
  end tell
end styleWindow
-- Twice: Finder doesn't always save everything (size, background) the first time.
styleWindow()
styleWindow()
OSA
  then
    echo "Couldn't style the installer window (Finder automation not allowed?). The DMG still works."
  fi
  sync
  hdiutil detach "$DEV" >/dev/null || { sleep 2; hdiutil detach -force "$DEV" >/dev/null; }
  rm -f "$DMG"
  hdiutil convert "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
  rm -rf "$WORK"
  hdiutil verify "$DMG" >/dev/null && echo "Disk image OK: $PWD/$DMG"
fi

if [[ $INSTALL == 1 ]]; then
  osascript -e "quit app \"${APP_NAME}\"" 2>/dev/null || true
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "$APP" /Applications/
  echo "Installed to /Applications/${APP_NAME}.app"
fi
echo "Built: $PWD/$APP"

#!/usr/bin/env bash
# Build Swiftty (the app, in Swift) and its backend (in Go), and wrap them in a .app
# bundle at build/Swiftty.app. Needs Go for the backend (brew install go).
# Usage: scripts/bundle.sh [debug|release]
set -euo pipefail
CONFIG="${1:-debug}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
swift build -c "$CONFIG" --product Swiftty
BIN="$(swift build -c "$CONFIG" --show-bin-path)"
APP="$ROOT/build/Swiftty.app"
VERSION="$(cat "$ROOT/VERSION")"
# Sparkle compares build numbers: one per commit, always increasing.
BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Swiftty" "$APP/Contents/MacOS/Swiftty"
[ -d "$BIN/Swiftty_Swiftty.bundle" ] && cp -R "$BIN/Swiftty_Swiftty.bundle" "$APP/Contents/Resources/"
# The backend. The Mac builds are programs the app runs (and can install on other Macs),
# so they sit with the app's code and get signed with it; the Linux builds are only ever
# copied to servers, so they are plain resources.
"$ROOT/scripts/build-backend.sh" >/dev/null
mkdir -p "$APP/Contents/Helpers" "$APP/Contents/Resources/backend"
cp "$ROOT"/build/backend/swiftty-backend-darwin-* "$APP/Contents/Helpers/"
cp "$ROOT"/build/backend/swiftty-backend-linux-* "$APP/Contents/Resources/backend/"
# What changed in each version, for the app's What's New.
cp "$ROOT/RELEASE_NOTES.md" "$APP/Contents/Resources/"
# The plugins a new install starts with. Their sources live in the swiftty-plugins
# repository, like every plugin's; the app carries a copy and puts it into the user's
# Plugins folder on first launch. SWIFTTY_PLUGINS_REPO names a checkout (default: the
# folder next to this one; without one, the repository is fetched).
DEFAULT_PLUGINS="core git conda"
PLUGINS_REPO="${SWIFTTY_PLUGINS_REPO:-$ROOT/../swiftty-plugins}"
if [ ! -d "$PLUGINS_REPO/plugins" ]; then
  PLUGINS_REPO="$ROOT/build/swiftty-plugins"
  rm -rf "$PLUGINS_REPO"
  git clone --quiet --depth 1 https://github.com/HonzaKubita/swiftty-plugins "$PLUGINS_REPO"
fi
mkdir -p "$APP/Contents/Resources/plugins"
for plugin in $DEFAULT_PLUGINS; do
  cp "$PLUGINS_REPO/plugins/$plugin.js" "$APP/Contents/Resources/plugins/"
done
# Sparkle, for in-app updates.
mkdir -p "$APP/Contents/Frameworks"
ditto "$BIN/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"

# App icon: Resources/AppIcon.png (from scripts/make-icon.swift) -> AppIcon.icns.
ICONSET="$ROOT/build/AppIcon.iconset"
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ROOT/Resources/AppIcon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$ROOT/Resources/AppIcon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Swiftty</string>
  <key>CFBundleDisplayName</key><string>Swiftty</string>
  <key>CFBundleIdentifier</key><string>io.github.honzakubita.Swiftty</string>
  <key>CFBundleExecutable</key><string>Swiftty</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>SUFeedURL</key><string>https://github.com/HonzaKubita/Swiftty/releases/latest/download/appcast.xml</string>
  <key>SUPublicEDKey</key><string>aC5iLXvL1aIvQsT6korJy9Y/IPqhU506CcQ4HMbRrzk=</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSSupportsAutomaticTermination</key><false/>
</dict>
</plist>
PLIST
for helper in "$APP"/Contents/Helpers/*; do codesign --force --sign - "$helper" >/dev/null 2>&1 || true; done
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
echo "$APP"

#!/bin/bash
# Builds Swiftty.app (with its Go backend), signs it with Developer ID, has Apple notarize it, staples
# the ticket, packs the installer disk image, signs the zip update for Sparkle,
# writes appcast.xml, and publishes a GitHub release with all three. The version's section
# of RELEASE_NOTES.md goes into the update window, the app's What's New and the release.
#
# Signing and notarization use the Apple ID signed into Xcode (Settings › Accounts),
# so no passwords are needed here. The Sparkle update key lives in your login
# keychain (created once with .build/artifacts/sparkle/Sparkle/bin/generate_keys).
#
# Usage: scripts/release.sh            # version from ./VERSION
#        PUBLISH=0 scripts/release.sh  # build and notarize, don't publish
#        TEAM_ID=XXXXXXXXXX scripts/release.sh
set -euo pipefail

TEAM_ID="${TEAM_ID:-HKN7A63ZT3}" # Ceska IT Akademie, z.s.
DEV_IDENTITY="${DEV_IDENTITY:-Apple Development: Honza Kubita (V28CV44XKG)}"
REPO="HonzaKubita/Swiftty"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(cat "$ROOT/VERSION")"
OUT="$ROOT/build/release"
ARCHIVE="$OUT/Swiftty.xcarchive"
APP="$OUT/notarized/Swiftty.app"
DIST="$ROOT/dist"
ZIP="$DIST/Swiftty-$VERSION.zip"   # what Sparkle updates from
DMG="$DIST/Swiftty-$VERSION.dmg"   # what people download
SPARKLE_BIN="$ROOT/.build/artifacts/sparkle/Sparkle/bin"

# What changed, for the people who get this version: RELEASE_NOTES.md must have a section
# for it. Checked first, so a release without notes stops before anything is built.
NOTES_MARKDOWN="$("$ROOT/scripts/release-notes.py" "$VERSION")"
NOTES_HTML="$("$ROOT/scripts/release-notes.py" "$VERSION" --html)"

# A published release is of one commit, the one its tag will name: what gets built must be
# exactly that commit, and GitHub must have it. Checked before anything is built.
COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
if [ "${PUBLISH:-1}" = "1" ]; then
    CHANGES="$(git -C "$ROOT" status --porcelain)"
    if [ -n "$CHANGES" ]; then
        echo "The working tree has changes that aren't committed; a release is built from a commit:" >&2
        echo "$CHANGES" >&2
        exit 1
    fi
    # The remote that counts is the one the release is published to.
    ORIGIN="$(git -C "$ROOT" remote get-url origin)"
    case "$ORIGIN" in
        *github.com[:/]"$REPO"|*github.com[:/]"$REPO".git) ;;
        *) echo "The remote \"origin\" ($ORIGIN) isn't github.com/$REPO, where the release goes." >&2; exit 1 ;;
    esac
    git -C "$ROOT" fetch --quiet origin
    ON_ORIGIN="$(git -C "$ROOT" branch --remotes --list 'origin/*' --contains "$COMMIT")"
    if [ -z "$ON_ORIGIN" ]; then
        echo "The commit to release ($COMMIT) isn't on github.com/$REPO yet: push it first." >&2
        exit 1
    fi
fi

rm -rf "$OUT"
mkdir -p "$OUT" "$DIST"

echo "› Building Swiftty $VERSION"
"$ROOT/scripts/bundle.sh" release >/dev/null
BUILD_NUMBER=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$ROOT/build/Swiftty.app/Contents/Info.plist")

echo "› Archiving"
mkdir -p "$ARCHIVE/Products/Applications"
ditto "$ROOT/build/Swiftty.app" "$ARCHIVE/Products/Applications/Swiftty.app"
# Xcode re-signs everything with Developer ID on export; it needs a team-signed,
# hardened-runtime app to start from. Every piece of code in it is signed on its own,
# from the inside out (see sign.sh): Apple's notary refuses an app with an unsigned
# program inside, and one signature's options are not right for every piece.
. "$ROOT/scripts/sign.sh"
sign_app "$ARCHIVE/Products/Applications/Swiftty.app" "$DEV_IDENTITY" --options runtime --timestamp=none
cat > "$ARCHIVE/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>ApplicationProperties</key>
    <dict>
        <key>ApplicationPath</key><string>Applications/Swiftty.app</string>
        <key>Architectures</key><array><string>arm64</string></array>
        <key>CFBundleIdentifier</key><string>io.github.honzakubita.Swiftty</string>
        <key>CFBundleShortVersionString</key><string>$VERSION</string>
        <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
        <key>SigningIdentity</key><string>$DEV_IDENTITY</string>
        <key>Team</key><string>$TEAM_ID</string>
    </dict>
    <key>ArchiveVersion</key><integer>2</integer>
    <key>CreationDate</key><date>$(date -u +%Y-%m-%dT%H:%M:%SZ)</date>
    <key>Name</key><string>Swiftty</string>
    <key>SchemeName</key><string>Swiftty</string>
</dict>
</plist>
EOF

cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>destination</key><string>upload</string>
    <key>signingStyle</key><string>automatic</string>
    <key>teamID</key><string>$TEAM_ID</string>
</dict>
</plist>
EOF

echo "› Signing with Developer ID and sending to Apple for notarization"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/upload" \
    -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates

echo "› Waiting for notarization (usually a few minutes)"
for attempt in $(seq 1 40); do
    if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$OUT/notarized" \
        > "$OUT/notarization.log" 2>&1; then
        break
    fi
    if [ "$attempt" -eq 40 ]; then
        echo "Notarization didn't finish in 20 minutes:" >&2
        cat "$OUT/notarization.log" >&2
        exit 1
    fi
    sleep 30
done

echo "› Verifying"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"
codesign --verify --strict --deep "$APP"

echo "› Packaging"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
"$ROOT/scripts/make-dmg.sh" "$APP" "$DMG"

echo "› Signing the update for Sparkle"
SIGNATURE_ATTRS=$("$SPARKLE_BIN/sign_update" "$ZIP")   # sparkle:edSignature="…" length="…"
URL="https://github.com/$REPO/releases/download/v$VERSION/Swiftty-$VERSION.zip"
cat > "$DIST/appcast.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Swiftty</title>
    <link>https://github.com/$REPO</link>
    <item>
      <title>Swiftty $VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD_NUMBER</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>27.0</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>https://github.com/$REPO/releases</sparkle:fullReleaseNotesLink>
      <description><![CDATA[
$NOTES_HTML
      ]]></description>
      <enclosure url="$URL" type="application/octet-stream" $SIGNATURE_ATTRS/>
    </item>
  </channel>
</rss>
EOF

echo "› Built $DMG, $ZIP and $DIST/appcast.xml"
if [ "${PUBLISH:-1}" = "1" ]; then
    gh release create "v$VERSION" "$DMG" "$ZIP" "$DIST/appcast.xml" --repo "$REPO" --target "$COMMIT" --title "Swiftty $VERSION" --notes "${NOTES:-$NOTES_MARKDOWN}"
    echo "› Published https://github.com/$REPO/releases/tag/v$VERSION"
fi

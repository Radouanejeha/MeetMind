#!/bin/zsh
# Builds MeetMind AI (Release) and packages it as dist/MeetMind AI.dmg.
# Notarization (needs a Developer ID Application certificate + notarytool profile):
#   xcrun notarytool submit "dist/MeetMind AI.dmg" --keychain-profile <profile> --wait
#   xcrun stapler staple "dist/MeetMind AI.dmg"
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate >/dev/null
xcodebuild -project MeetMindAI.xcodeproj -scheme MeetMindAI -configuration Release -derivedDataPath build build | grep -E "error:|BUILD"
APP="build/Build/Products/Release/MeetMind AI.app"
codesign --verify --deep --strict "$APP"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp docs/INSTALL.md "$STAGE/Read Me – Installation.md"
mkdir -p dist
rm -f "dist/MeetMind AI.dmg"
hdiutil create -volname "MeetMind AI" -srcfolder "$STAGE" -ov -format UDZO "dist/MeetMind AI.dmg" >/dev/null
rm -rf "$STAGE"
hdiutil verify "dist/MeetMind AI.dmg" >/dev/null && echo "DMG OK: dist/MeetMind AI.dmg ($(du -h "dist/MeetMind AI.dmg" | cut -f1))"

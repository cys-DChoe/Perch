#!/bin/bash
# Perch.app 빌드 → dist/Perch.app, dist/Perch.dmg
# 서명: 키체인에 "Mission Slider Signing" 인증서가 있으면 그걸로 (같은 인증서면 다시 빌드해도 손쉬운 사용 권한이 유지됨), 없으면 임시 서명
set -euo pipefail
cd "$(dirname "$0")"
VER=$(cat VERSION)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
rm -rf dist && mkdir -p dist
ID="Mission Slider Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$ID\""; then SIGN_ID="$ID"; else SIGN_ID="-"; echo "서명: 임시(ad-hoc)"; fi
APP="$WORK/Perch.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun clang -arch arm64 -arch x86_64 -fobjc-arc -O2 -mmacosx-version-min=15.0 \
  -framework Cocoa -framework ApplicationServices -framework ServiceManagement -framework Security \
  -o "$APP/Contents/MacOS/Perch" src/main.m src/update.m src/overlay.m
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.perch.app</string>
  <key>CFBundleName</key><string>Perch</string>
  <key>CFBundleExecutable</key><string>Perch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VER</string>
  <key>CFBundleVersion</key><string>$VER</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PL
xattr -cr "$APP"
codesign --force --sign "$SIGN_ID" --identifier com.perch.app "$APP"
codesign --verify "$APP"
ditto "$APP" dist/Perch.app
mkdir -p "$WORK/dmg" && ditto "$APP" "$WORK/dmg/Perch.app" && ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname Perch -srcfolder "$WORK/dmg" -ov -format UDZO dist/Perch.dmg
echo "만듦: dist/Perch.dmg (버전 $VER)"

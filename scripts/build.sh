#!/bin/bash
# Builds an unsigned Kinema.ipa. Needs macOS + Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."
[ -d Frameworks/TorrServerKit.xcframework ] || bash scripts/kit.sh
command -v xcodegen >/dev/null || brew install xcodegen
xcodegen generate
rm -rf build && mkdir -p build
SDK=${1:-iphoneos}
if [ "$SDK" = iphonesimulator ]; then DEST='generic/platform=iOS Simulator'; EXTRA="ARCHS=arm64"; else DEST='generic/platform=iOS'; EXTRA=""; fi
xcodebuild -project Kinema.xcodeproj -scheme Kinema -configuration Release -sdk "$SDK" -destination "$DEST" $EXTRA \
  -derivedDataPath build/dd -clonedSourcePackagesDirPath build-spm -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build 2>&1 | tee build/log.txt | grep -E 'error:|BUILD|ld:|Undefined' || true
APP=build/dd/Build/Products/Release-$SDK/Kinema.app
[ -x "$APP/Kinema" ] || { echo "Build failed"; grep -nE 'error|Undefined|ld:' build/log.txt | head -60; exit 1; }
[ "$SDK" = iphoneos ] || { echo "Simulator app ready"; exit 0; }
mkdir -p build/Payload && cp -R "$APP" build/Payload/
# mpv is linked into the app itself. Xcode still leaves empty placeholder frameworks that claim
# to need iOS 100, which can stop the app from installing.
if otool -L "$APP/Kinema" | grep -q '@rpath'; then echo "App needs its frameworks, keeping them"; else rm -rf build/Payload/Kinema.app/Frameworks; fi
(cd build && zip -qry Kinema.ipa Payload)
ls -lh build/Kinema.ipa

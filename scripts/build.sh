#!/bin/bash
# Builds an unsigned Kinema.ipa. Needs macOS + Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."
VER=MatriX.153
SUM=fa97cde4ef3351fd60dd8d38899b0a9ed19b48adcdfdca4ef8af6f6c7aea97a8
if [ ! -d Frameworks/TorrServerKit.xcframework ]; then
  mkdir -p Frameworks
  curl -fL --retry 3 -o Frameworks/kit.zip "https://github.com/YouROK/TorrServer/releases/download/$VER/TorrServer-ios-TorrServerKit.xcframework.zip"
  echo "$SUM  Frameworks/kit.zip" | shasum -a 256 -c -
  unzip -q Frameworks/kit.zip -d Frameworks && rm Frameworks/kit.zip
fi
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
(cd build && zip -qry Kinema.ipa Payload)
ls -lh build/Kinema.ipa

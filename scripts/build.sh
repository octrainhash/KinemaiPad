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
command -v pod >/dev/null || brew install cocoapods
xcodegen generate
pod install --repo-update
rm -rf build && mkdir -p build
xcodebuild -workspace Kinema.xcworkspace -scheme Kinema -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build/dd \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build 2>&1 | tee build/log.txt | grep -E 'error:|warning: unre|BUILD|ld:' || true
APP=build/dd/Build/Products/Release-iphoneos/Kinema.app
[ -x "$APP/Kinema" ] || { echo "Build failed"; grep -n 'error' build/log.txt | head -40; exit 1; }
# Smooth motion needs this VLC function to be visible at run time.
FOUND=no
for b in "$APP/Kinema" "$APP"/Frameworks/*.framework/*; do
  [ -f "$b" ] || continue
  if [ "$(nm -gU "$b" 2>/dev/null | grep -c '_libvlc_video_set_format_callbacks$')" -gt 0 ]; then FOUND=yes; fi
done
echo "Smooth motion hook present: $FOUND"
[ "$FOUND" = yes ] || echo "::warning::VLC frame hook not found, smooth motion would be unavailable"
mkdir -p build/Payload && cp -R "$APP" build/Payload/
(cd build && zip -qry Kinema.ipa Payload)
ls -lh build/Kinema.ipa

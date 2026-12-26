#!/bin/bash
# Builds TorrServer's iOS library from its official source with one fix: it can be restarted
# in the same app (iOS closes its connections whenever the app sleeps).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); W=$(mktemp -d)
TAG=MatriX.153; COMMIT=1cb8cf2f99a52ced6a88ad7de01e7328634fb23c; MOBILE=v0.0.0-20260821190718-4776eadac327
git clone -q --depth 1 -b "$TAG" https://github.com/YouROK/TorrServer "$W/ts" 2>/dev/null
[ "$(git -C "$W/ts" rev-parse HEAD)" = "$COMMIT" ] || { echo "Unexpected TorrServer version"; exit 1; }
git -C "$W/ts" apply "$ROOT/scripts/torrserver-restart.patch"
export PATH="$(go env GOPATH)/bin:$PATH"
go install "golang.org/x/mobile/cmd/gomobile@$MOBILE"; go install "golang.org/x/mobile/cmd/gobind@$MOBILE"
gomobile init
cd "$W/ts/server/mobile/torrserverkit"
mkdir -p "$ROOT/Frameworks"; rm -rf "$ROOT/Frameworks/TorrServerKit.xcframework"
go mod tidy
gomobile bind -target=ios,iossimulator -iosversion=18.0 -tags=nosqlite \
  -ldflags="-s -w -checklinkname=0 -X server/version.Version=$TAG" -trimpath -o "$ROOT/Frameworks/TorrServerKit.xcframework" .
ls "$ROOT/Frameworks/TorrServerKit.xcframework"

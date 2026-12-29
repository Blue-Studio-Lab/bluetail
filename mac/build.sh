#!/bin/bash
# Builds and signs "BLUETAIL.app" into ../build
set -euo pipefail
cd "$(dirname "$0")/.."
A="build/BLUETAIL.app"
ID="${SIGN_ID:--}" # "-" signs only for this Mac; with a certificate of yours, macOS keeps the permissions between builds
mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
(cd agent && CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o "../$A/Contents/MacOS/bluetaild" .)
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -o "$A/Contents/MacOS/BLUETAIL" mac/Sources/*.swift
cp mac/Info.plist "$A/Contents/Info.plist"
[ -f brand/AppIcon.icns ] && cp brand/AppIcon.icns "$A/Contents/Resources/"
codesign --force --options runtime --timestamp=none -i io.github.bluestudiolab.bluetail.service -s "$ID" "$A/Contents/MacOS/bluetaild"
codesign --force --options runtime --timestamp=none -s "$ID" "$A"
codesign --verify --strict --deep "$A" && echo "built $A"

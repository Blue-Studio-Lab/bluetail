#!/bin/bash
# Draws the app icons again from brand/icon.swift.
set -euo pipefail
cd "$(dirname "$0")/.."; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
swiftc -parse-as-library -o "$T/icon" brand/icon.swift mac/Sources/Tail.swift
"$T/icon" ios/BLUETAIL/Assets.xcassets/AppIcon.appiconset/icon.png
"$T/icon" "$T/m.png" mac; mkdir "$T/i.iconset"
for s in 16 32 128 256 512; do sips -z $s $s "$T/m.png" --out "$T/i.iconset/icon_${s}x$s.png" >/dev/null; sips -z $((s*2)) $((s*2)) "$T/m.png" --out "$T/i.iconset/icon_${s}x$s@2x.png" >/dev/null; done
iconutil -c icns "$T/i.iconset" -o brand/AppIcon.icns

#!/bin/bash
# Try the app in the iPhone simulator with an invented Mac and an invented server. No account, no Tailscale,
# no permissions; it does not show or control your computer. The Mac password in the demo is: demo
#   tools/demo.sh ["iPhone 18 Pro"]
set -euo pipefail
cd "$(dirname "$0")/.."; R=$PWD; T="$R/build/demo"; N="${1:-}"; ID=io.github.bluestudiolab.bluetail
mkdir -p "$T"; rm -f "$T/pair.json"
D=$(xcrun simctl list devices available | grep -F "    ${N:-iPhone} " | grep -oE '[0-9A-F]{8}-[0-9A-F-]{27}' | head -1 || true)
[ -n "$D" ] || { echo "no such simulator; see: xcrun simctl list devices available"; exit 1; }
xcrun simctl boot "$D" 2>/dev/null || true
mac/build.sh >/dev/null & (cd agent && go test -c -o "$T/demo.test" .) &
xcodebuild -project ios/BLUETAIL.xcodeproj -scheme BLUETAIL -configuration Debug -destination "id=$D" -derivedDataPath build/sim PRODUCT_BUNDLE_IDENTIFIER=$ID build -quiet; wait
rm -rf "$T/Demo.app"; ditto build/BLUETAIL.app "$T/Demo.app"; X="$T/Demo.app/Contents/MacOS"
plutil -replace CFBundleIdentifier -string $ID.demo "$T/Demo.app/Contents/Info.plist"
mv "$T/demo.test" "$X/demo.test"; printf '#!/bin/sh\nexec "$(dirname "$0")/demo.test" -test.run TestDemo -test.timeout 0\n' > "$X/bluetaild"; chmod +x "$X/bluetaild"
codesign --force -s - "$X/demo.test"; codesign --force -s - "$X/bluetaild"; codesign --force -s - "$T/Demo.app"
xcrun simctl install "$D" build/sim/Build/Products/Debug-iphonesimulator/BLUETAIL.app
BLUETAIL_DEMO="$T/pair.json" "$X/BLUETAIL" --demo >"$T/log" 2>&1 & P=$!; trap 'kill $P 2>/dev/null' EXIT; echo $P > "$T/pid"
for _ in $(seq 40); do [ -s "$T/pair.json" ] && break; sleep 0.25; done
cp "$T/pair.json" "$(xcrun simctl get_app_container "$D" $ID data)/Documents/"
xcrun simctl spawn "$D" notifyutil -s com.apple.BiometricKit.enrollmentChanged 1 -p com.apple.BiometricKit.enrollmentChanged # Face ID: Enrolled
xcrun simctl launch "$D" $ID; [ -n "${QUIET:-}" ] || open -a Simulator
echo "When the app asks for Face ID: Simulator menu, Features > Face ID > Matching Face. Control-C here ends the demo."; wait $P

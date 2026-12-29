#!/bin/bash
# Installs or updates the Mac app and starts it at sign-in. Run mac/build.sh first.
# Undo: launchctl bootout gui/$(id -u)/io.github.bluestudiolab.bluetail; then delete the app and the LaunchAgent.
set -euo pipefail
cd "$(dirname "$0")/.."
A="$HOME/Applications/BLUETAIL.app"; L="$HOME/Library/LaunchAgents/io.github.bluestudiolab.bluetail.plist"; G="gui/$(id -u)"
launchctl bootout "$G/io.github.bluestudiolab.bluetail" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"; ditto "build/BLUETAIL.app" "$A"
cat > "$L" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>io.github.bluestudiolab.bluetail</string>
<key>ProgramArguments</key><array><string>$A/Contents/MacOS/BLUETAIL</string></array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>10</integer>
<key>LimitLoadToSessionType</key><string>Aqua</string><key>ProcessType</key><string>Interactive</string></dict></plist>
P
sleep 1; launchctl bootstrap "$G" "$L"; sleep 4
lsof -nP -iTCP:7480 -sTCP:LISTEN

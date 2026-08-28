#!/bin/bash
# Make QuickAssist start automatically at login (LaunchAgent).
set -euo pipefail
APP="$(cd "$(dirname "$0")" && pwd)/QuickAssist.app"
PLIST="$HOME/Library/LaunchAgents/com.tharsanan.quickassist.plist"

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.tharsanan.quickassist</string>
	<key>ProgramArguments</key>
	<array>
		<string>/usr/bin/open</string>
		<string>-g</string>
		<string>${APP}</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
</dict>
</plist>
EOF

launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
echo "QuickAssist will now start at login. To undo: launchctl unload '$PLIST' && rm '$PLIST'"

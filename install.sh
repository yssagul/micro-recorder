#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="com.local.micro-recorder"
APP_DIR="$HOME/Applications/micro-recorder.app"
BIN_PATH="$APP_DIR/Contents/MacOS/micro-recorder"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"

echo "Building..."
rm -f "$REPO_DIR/micro-recorder"
swiftc -O "$REPO_DIR/Recorder.swift" -o "$REPO_DIR/micro-recorder"

# Stop any running instance before replacing the binary. Overwriting an
# in-use binary in place (rather than deleting and recreating it) can leave
# a stale kernel code-signature cache on that inode, which makes launchd's
# next spawn get SIGKILLed with "CODE SIGNING: ... tainted" errors.
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true

echo "Assembling app bundle..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mv "$REPO_DIR/micro-recorder" "$BIN_PATH"
cp "$REPO_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"

# Ad-hoc code sign so macOS treats rebuilds as the same app for TCC
# (microphone permission) purposes instead of re-prompting every rebuild.
codesign --force --deep --sign - "$APP_DIR"

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN_PATH</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>/tmp/micro-recorder.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/micro-recorder.log</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"

echo "Installed and running — look for the mic icon in your menu bar."
echo "The first recording will prompt for microphone access."
echo "Restart:   launchctl kickstart -k gui/\$(id -u)/$LABEL"
echo "Uninstall: ./uninstall.sh"

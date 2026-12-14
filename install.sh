#!/bin/zsh
# Build auto-sidecar and run it at login as a LaunchAgent.
set -euo pipefail
cd "${0:A:h}"

BIN="$HOME/.local/bin/auto-sidecar"
LABEL="com.kevintraver.auto-sidecar"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

mkdir -p "${BIN:h}" "${PLIST:h}"
clang -fobjc-arc -O2 -framework Foundation -framework AppKit -framework IOKit -framework CoreGraphics auto-sidecar.m -o "$BIN"

# Keep user settings such as EnvironmentVariables.AUTO_SIDECAR_DEVICE on reinstall.
tmp=$(mktemp "$PLIST.XXXXXX")
trap 'rm -f "$tmp"' EXIT
if [[ -f "$PLIST" ]]; then
    plutil -convert xml1 -o "$tmp" "$PLIST"
else
    plutil -create xml1 "$tmp"
fi
plutil -replace Label -string "$LABEL" "$tmp"
plutil -replace ProgramArguments -array "$tmp"
plutil -insert ProgramArguments.0 -string "$BIN" "$tmp"
plutil -insert ProgramArguments.1 -string watch "$tmp"
plutil -replace RunAtLoad -bool true "$tmp"
plutil -replace KeepAlive -bool true "$tmp"
plutil -replace StandardErrorPath -string "$HOME/Library/Logs/auto-sidecar.log" "$tmp"
mv "$tmp" "$PLIST"

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
# bootout returns before the old agent is gone; bootstrap fails with an I/O error until it is
while launchctl print "gui/$UID/$LABEL" >/dev/null 2>&1; do sleep 0.1; done
launchctl bootstrap "gui/$UID" "$PLIST"
echo "Installed. Logs: ~/Library/Logs/auto-sidecar.log"

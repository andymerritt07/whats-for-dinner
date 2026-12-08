#!/bin/bash
# Installs or updates What's for Dinner from its latest GitHub release. Paste into Terminal:
#   curl -fsSL https://raw.githubusercontent.com/andymerritt07/whats-for-dinner/main/install.sh | bash
# After this, What's for Dinner keeps itself up to date (it asks before updating).
set -euo pipefail

REPO="andymerritt07/whats-for-dinner"
APP_NAME="What's for Dinner"           # the .app's name
EXEC_NAME="WhatsForDinner"         # its process name
BUNDLE_ID="com.whatsfordinner.app"

DEST="/Applications/$APP_NAME.app"
echo "Installing the latest $APP_NAME…"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

URL="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" \
    | grep -o '"browser_download_url": *"[^"]*\.zip"' | head -1 | sed -E 's/.*"(https[^"]+)"$/\1/')"
if [ -z "$URL" ]; then echo "Couldn't find the latest release of $APP_NAME. Check your internet connection."; exit 1; fi

curl -fL --progress-bar "$URL" -o "$TMP/app.zip"
ditto -x -k "$TMP/app.zip" "$TMP/unzipped"
NEW="$TMP/unzipped/$APP_NAME.app"
if [ ! -d "$NEW" ]; then echo "The download didn't contain $APP_NAME.app."; exit 1; fi
codesign --verify --deep "$NEW"                       # the app is intact
xattr -dr com.apple.quarantine "$NEW" 2>/dev/null || true   # so macOS doesn't block it

# Quit the copy that's running, if any, so it can be replaced.
if pgrep -xq "$EXEC_NAME"; then
    echo "Quitting $APP_NAME…"
    osascript -e "quit app id \"$BUNDLE_ID\"" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do pgrep -xq "$EXEC_NAME" || break; sleep 0.5; done
    pkill -x "$EXEC_NAME" 2>/dev/null || true
fi

SUDO=""
if [ ! -w /Applications ] || { [ -e "$DEST" ] && [ ! -w "$DEST" ]; }; then
    echo "Your Mac password is needed to write to the Applications folder."
    SUDO="sudo"
fi
$SUDO rm -rf "$DEST"
$SUDO ditto "$NEW" "$DEST"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$DEST/Contents/Info.plist" 2>/dev/null || echo "")"
open "$DEST"
echo "Done: $APP_NAME $VERSION is in your Applications folder and open."
echo "From now on it checks for updates by itself."

#!/bin/zsh
# Builds "What's for Dinner.app" into ./build. Needs only Apple's Command Line Tools.
#   ./build.sh            build the app
#   ./build.sh --install  build, then copy it into /Applications
#   ./build.sh --zip      also make "build/WhatsforDinner.zip" (Apple silicon + Intel)
#   ./build.sh --publish  release it on GitHub; everyone's installed copy offers the update
set -euo pipefail
cd "${0:A:h}"

APP="build/What's for Dinner.app"
# GitHub repo whose releases installed copies check for updates ("" = this Mac only).
RELEASE_REPO="andymerritt07/whats-for-dinner"
SHORT_VERSION="2.$(git rev-list --count HEAD 2>/dev/null || echo 1)"
UNIVERSAL=0
for arg in "$@"; do [[ "$arg" == --zip || "$arg" == --publish ]] && UNIVERSAL=1; done
# Builds are ordered by build time, so installed copies can tell when a newer one exists.
BUILD_NUM="$(date +%Y%m%d%H%M%S)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling…"
if [[ $UNIVERSAL == 1 ]]; then
  # Shared copies must run on Intel Macs too.
  swiftc -O -swift-version 5 -target arm64-apple-macos14.0 mac/main.swift mac/Updater.swift -o build/WhatsForDinner-arm64
  swiftc -O -swift-version 5 -target x86_64-apple-macos14.0 mac/main.swift mac/Updater.swift -o build/WhatsForDinner-x86_64
  lipo -create build/WhatsForDinner-arm64 build/WhatsForDinner-x86_64 -output "$APP/Contents/MacOS/WhatsForDinner"
  rm -f build/WhatsForDinner-arm64 build/WhatsForDinner-x86_64
else
  swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" mac/main.swift mac/Updater.swift -o "$APP/Contents/MacOS/WhatsForDinner"
fi

echo "Drawing icon…"
rm -rf build/AppIcon.iconset
swift mac/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

cp -R web "$APP/Contents/Resources/web"
swift mac/make-icon.swift "$APP/Contents/Resources/web" --touch

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>What's for Dinner</string>
  <key>CFBundleDisplayName</key><string>What's for Dinner</string>
  <key>CFBundleIdentifier</key><string>com.whatsfordinner.app</string>
  <key>CFBundleExecutable</key><string>WhatsForDinner</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$SHORT_VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUM</string>
  <key>UpdateSourcePath</key><string>$PWD/$APP</string>
  <key>UpdateGitHubRepo</key><string>$RELEASE_REPO</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.lifestyle</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Lets phones on your Wi-Fi open What's for Dinner.</string>
  <key>NSHumanReadableCopyright</key><string>Family dinner planner</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP" >/dev/null
echo "Built: $PWD/$APP"

for arg in "$@"; do
  case "$arg" in
    --install)
      rm -rf "/Applications/What's for Dinner.app"
      cp -R "$APP" /Applications/
      echo "Installed to /Applications" ;;
    --zip)
      rm -f build/WhatsforDinner.zip
      ditto -c -k --keepParent "$APP" build/WhatsforDinner.zip
      echo "Zipped to $PWD/build/WhatsforDinner.zip" ;;
    --publish)
      [[ -n "$RELEASE_REPO" ]] || { echo "Set RELEASE_REPO in build.sh first."; exit 1; }
      scripts/publish-release.sh "$APP" "$SHORT_VERSION" "$BUILD_NUM" "$RELEASE_REPO" ;;
  esac
done

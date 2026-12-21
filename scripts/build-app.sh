#!/bin/bash
# Builds Orchard.app (Release, ad-hoc signed) into ./build. Pass --install to copy it to ~/Applications and open it.
# The version comes from MARKETING_VERSION in Orchard.xcconfig; set BUILD_NUMBER to stamp CFBundleVersion
# (the release workflow uses its run number).
set -euo pipefail

cd "$(dirname "$0")/.."
APP="build/Orchard.app"
BUILD_NUMBER="${BUILD_NUMBER:-1}"

xcodebuild -project Orchard.xcodeproj -scheme Orchard -configuration Release \
    -derivedDataPath build/DerivedData CURRENT_PROJECT_VERSION="$BUILD_NUMBER" -quiet build

rm -rf "$APP"
cp -R build/DerivedData/Build/Products/Release/Orchard.app "$APP"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
echo "Built $APP ($VERSION, build $BUILD_NUMBER)"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p ~/Applications
    pkill -x Orchard 2>/dev/null || true
    rm -rf ~/Applications/Orchard.app
    cp -R "$APP" ~/Applications/
    open ~/Applications/Orchard.app
    echo "Installed to ~/Applications/Orchard.app"
fi

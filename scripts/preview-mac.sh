#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
products=build/DerivedData/Build/Products/Debug
source="$products/Caffeinate.app/Contents"
target="$PWD/build/Previews/Mac"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/caffeinate-ui.XXXXXXXX")
domain="com.caffeinate.preview.$(uuidgen)"
cleanup() {
    defaults delete "$domain" >/dev/null 2>&1 || true
    rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
app="$scratch/Preview.app/Contents"
mkdir -p "$app/MacOS" "$target"
cp -R "$source/Resources" "$app/"
cp "$source/Info.plist" "$app/"
plutil -replace CFBundleIdentifier -string "$domain" "$app/Info.plist"
xcrun swiftc -j 8 -swift-version 6 -parse-as-library -I "$products" "$products/CaffeinateCore.o" \
    -import-objc-header Apps/CaffeinateMac/Bridge/CaffeinateMac-Bridging-Header.h \
    SharedMac/*/*.swift Apps/CaffeinateMac/System/*.swift Apps/CaffeinateMac/App/AppState.swift Apps/CaffeinateMac/App/MainWindowController.swift \
    Apps/CaffeinateMac/App/StatusBarController.swift SharedUI/DesignTokens.swift \
    Apps/CaffeinateMac/Views/*.swift Tests/MacInterfaceProbe/Probe.swift \
    -o "$app/MacOS/Caffeinate"
cd "$scratch"
for lang in zh-CN en-US zh-HK; do
    "$app/MacOS/Caffeinate" "$target" -AppleLanguages "($lang)"
done

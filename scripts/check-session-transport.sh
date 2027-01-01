#!/bin/sh
# Private, disposable XPC processes. No LaunchAgent registration or AppState.
set -eu
cd "$(dirname "$0")/.."
nonce=$(uuidgen)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/caffeinate-xpc.XXXXXX")
cleanup() {
    # Only remove this invocation's random test domain. macOS can leave an
    # empty plist on disk even after removePersistentDomain succeeds.
    domain="com.caffeinate.test.transport.$nonce"
    defaults delete "$domain" >/dev/null 2>&1 || true
    rm -f "$HOME/Library/Preferences/$domain.plist"
    rm -rf "$scratch"
}
trap cleanup EXIT
app="$scratch/TransportProbe.app"
service="$app/Contents/XPCServices/TransportProbeService.xpc"
ui="$app/Contents/XPCServices/TransportProbeUI.xpc"

xcrun swiftc -swift-version 6 -parse-as-library \
    Apps/CaffeinateMac/System/SessionTransport.swift \
    Tests/SessionTransportProbe/Probe.swift -o "$scratch/Probe"
bundle() {
    mkdir -p "$1/Contents/MacOS"
    cp "$scratch/Probe" "$1/Contents/MacOS/Probe"
    info="$1/Contents/Info.plist"
    plutil -create xml1 "$info"
    plutil -insert CFBundleExecutable -string Probe "$info"
    plutil -insert CFBundleIdentifier -string "$2" "$info"
    plutil -insert CFBundlePackageType -string "$3" "$info"
    plutil -insert CFBundleVersion -string 1 "$info"
}
bundle "$app" com.caffeinate.test.transport APPL
bundle "$service" com.caffeinate.test.transport.service 'XPC!'
bundle "$ui" com.caffeinate.test.transport.ui 'XPC!'
for child in "$service" "$ui"; do
    plutil -insert XPCService -dictionary "$child/Contents/Info.plist"
    codesign --force --sign - "$child"
done
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/Probe" "$nonce"

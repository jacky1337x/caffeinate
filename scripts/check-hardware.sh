#!/bin/sh
# Read-only, outside the app lifecycle. Does not open the user's config,
# Keychain, or command socket, and does not require the app to be running.
set -eu
cd "$(dirname "$0")/.."
products=build/DerivedData/Build/Products/Debug
if [ ! -f "$products/CaffeinateCore.o" ]; then
    echo 'Run make build-mac before checking hardware.' >&2
    exit 1
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/caffeinate-hardware.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM
xcrun swiftc -swift-version 6 -parse-as-library -I "$products" "$products/CaffeinateCore.o" \
    Apps/CaffeinateMac/System/SystemSleepGuard.swift \
    Apps/CaffeinateMac/System/SystemSleepController.swift \
    Apps/CaffeinateMac/System/SystemMonitor.swift Tests/HardwareProbe/Probe.swift \
    -o "$scratch/probe"
"$scratch/probe" "$@"

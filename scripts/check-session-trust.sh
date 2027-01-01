#!/bin/sh
# Run the same signed test helper twice against a disposable file keychain.
# Production code and the test never need a new entitlement or a login item.
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/caffeinate-trust-build.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
if [ "$#" -eq 1 ]; then
    products="$1"
else
    swift build --package-path Packages/CaffeinateCore
    products=$(swift build --package-path Packages/CaffeinateCore --show-bin-path)
fi
if [ -f "$products/CaffeinateCore.o" ]; then
    set -- -I "$products" "$products/CaffeinateCore.o"
else
    set -- -I "$products/Modules" "$products"/CaffeinateCore.build/*.o
fi
xcrun swiftc -swift-version 6 -parse-as-library "$@" Tests/SessionTrustProbe/Probe.swift -o "$scratch/probe"
"$scratch/probe"

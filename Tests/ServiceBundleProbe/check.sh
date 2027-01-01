#!/bin/sh
# Exercise the same preflight binary with valid signatures on temporary copies.
# No executable from the bundle is launched, and no signing identity is needed.
set -eu
probe=$1
scratch=$(mktemp -d "${TMPDIR:-/tmp}/caffeinate-signatures.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
app="$scratch/Caffeinate.app"
agent="$app/Contents/Helpers/CaffeinateService.app"
cli="$app/Contents/MacOS/caff"
ditto "$2" "$app"

reject() {
    if "$probe" "$app" release >"$scratch/result" 2>&1 || ! grep -Fq "$1" "$scratch/result"; then
        cat "$scratch/result" >&2
        echo "Expected release probe to reject $1" >&2
        exit 1
    fi
}
adhoc() {
    if ! codesign --force --sign - "$@" 2>"$scratch/sign.log"; then
        cat "$scratch/sign.log" >&2
        exit 1
    fi
}
sign() { adhoc --options runtime "$@"; }

# Match the documented local signing steps for a downloaded unsigned ZIP.
for item in "$cli" "$agent" "$app"; do codesign --remove-signature "$item"; done
sign --identifier com.caffeinate.cli "$cli"
sign "$agent"
sign "$app"
"$probe" "$app" release

extra=com.apple.security.network.client
printf '<plist version="1.0"><dict><key>%s</key><true/></dict></plist>\n' "$extra" >"$scratch/extra.plist"
sign --entitlements "$scratch/extra.plist" "$app"
reject "Unexpected entitlement $extra in com.caffeinate.mac"
sign --entitlements "$scratch/extra.plist" "$agent"
sign "$app"
reject "Unexpected entitlement $extra in com.caffeinate.mac.service"
sign "$agent"
sign --identifier com.caffeinate.cli --entitlements "$scratch/extra.plist" "$cli"
sign "$app"
reject "Unexpected entitlement $extra in com.caffeinate.cli"

sign --identifier com.caffeinate.other "$cli"
sign "$app"
reject "Unexpected signing identity in caff"
adhoc --identifier com.caffeinate.cli "$cli"
sign "$app"
reject "Missing Hardened Runtime in caff"

# The plists still say 14.0. Only the CLI's load command changes.
codesign --remove-signature "$cli"
xcrun vtool -set-build-version macos 15.0 15.0 -replace -output "$scratch/new-cli" "$cli"
mv "$scratch/new-cli" "$cli"
chmod 755 "$cli"
sign --identifier com.caffeinate.cli "$cli"
sign "$app"
reject "Expected macOS 14.0 in caff"
echo "Release preflight fixtures passed."

#!/bin/sh
# Static checks only. Never execute a file from the supplied application.
set -eu
usage() {
    echo "Usage: $0 [--release|--distribution] [path/to/Caffeinate.app]"
    echo "The optional distribution check verifies local Developer ID prerequisites, without submitting software or checking a notary ticket."
}
root=$(cd "$(dirname "$0")/.." && pwd -P)
mode=local
case "${1:-}" in
    --release) mode=release; shift ;;
    --distribution) mode=distribution; shift ;;
    --help|-h) usage; exit 0 ;;
    -*) usage >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ]; then usage >&2; exit 2; fi
app=${1-"$root/build/ReleaseCheck/Build/Products/Release/Caffeinate.app"}
[ -d "$app" ] || { echo "Missing application bundle: $app" >&2; exit 1; }
app=$(cd "$app" && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/caffeinate-preflight.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library \
    "$root/Apps/CaffeinateMac/System/SessionTransport.swift" \
    "$root/Tests/ServiceBundleProbe/Probe.swift" -o "$scratch/probe"
"$scratch/probe" "$app" "$mode"

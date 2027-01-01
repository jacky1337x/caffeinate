#!/bin/sh
# Static checks only. Never execute a file from the supplied application.
set -eu
usage() {
    echo "Usage: $0 [--release|--distribution|--test-release] [path/to/Caffeinate.app]"
    echo "Use --test-release to exercise the release checks on temporary ad hoc copies."
    echo "The optional distribution check verifies local Developer ID prerequisites, without submitting software or checking a notary ticket."
}
root=$(cd "$(dirname "$0")/.." && pwd -P)
mode=local
fixtures=no
case "${1:-}" in
    --release) mode=release; shift ;;
    --test-release) mode=release; fixtures=yes; shift ;;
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
if [ "$fixtures" = yes ]; then
    /bin/sh "$root/Tests/ServiceBundleProbe/check.sh" "$scratch/probe" "$app"
fi

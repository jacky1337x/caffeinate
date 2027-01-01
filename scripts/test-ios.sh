#!/bin/sh
# Use a fresh iPhone for pairing tests. Never erase or reuse a developer's simulator.
set -eu
cd "$(dirname "$0")/.."
model=${IOS_DEVICE:-'iPhone 15 Pro'}
appearance=${IOS_APPEARANCE:-light}
prefix=Caffeinate
filter='Caffeinate-*'
case "${1-}" in
    '') ;;
    --icons)
        prefix=Caffeinate-Appearance
        model='iPhone 15 Pro'
        filter='Home-*'
        set -- -only-testing:CaffeinateiOSUITests/HomePreview \
            'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) CAFFEINATE_ICON_PREVIEW'
        ;;
    *) echo "Usage: $0 [--icons]" >&2; exit 2 ;;
esac
case "$appearance" in
    light|dark) ;;
    *) echo "IOS_APPEARANCE must be light or dark." >&2; exit 2 ;;
esac
if ! xcrun simctl list runtimes available | grep -q '^iOS '; then
    echo "Install an iOS Simulator runtime in Xcode Settings > Components, or run xcodebuild -downloadPlatform iOS." >&2
    exit 1
fi

device=$(xcrun simctl create "$prefix-$(uuidgen)" "$model")
run="$PWD/build/SimulatorTests/$device"
cleanup() {
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    xcrun simctl delete "$device"
    rm -rf "$run/DerivedData"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir -p "$run"
echo "$model ($appearance) · $run"
xcrun simctl bootstatus "$device" -b
xcrun simctl ui "$device" appearance "$appearance"
xcodebuild -project Caffeinate.xcodeproj -scheme CaffeinateiOS -configuration Debug \
    -derivedDataPath "$run/DerivedData" -destination "platform=iOS Simulator,id=$device" \
    -parallel-testing-enabled NO -resultBundlePath "$run/Tests.xcresult" "$@" test
xcrun xcresulttool export attachments --path "$run/Tests.xcresult" \
    --output-path "$run/Screenshots" --filter "$filter"

simdata=$(xcrun simctl getenv "$device" SIMULATOR_SHARED_RESOURCES_DIRECTORY)
/usr/bin/python3 -I - "$run/Screenshots" "$prefix" "$simdata" <<'PY'
import json, pathlib, shutil, sys
root = pathlib.Path(sys.argv[1])
captures = {}
for case in json.loads((root / "manifest.json").read_text()):
    for item in case["attachments"]:
        key = item["suggestedHumanReadableName"].split("_", 1)[0]
        captures[key] = root / item["exportedFileName"]

if sys.argv[2] == "Caffeinate":
    # Compare the actual local Files export with the in-app preview before
    # deleting this run's device. Never inspect the host's Files or iCloud.
    groups = pathlib.Path(sys.argv[3]) / "Containers/Shared/AppGroup"
    files = list(groups.glob("*/File Provider Storage/Caffeinate-Diagnostics-*.json"))
    if len(files) != 1 or "Caffeinate-ExpectedExport" not in captures:
        sys.exit("Expected one local diagnostic export and its JSON preview")
    data = files[0].read_bytes()
    if data != captures["Caffeinate-ExpectedExport"].read_bytes():
        sys.exit("The saved file differs from the reviewed diagnostic log")
    print("Files export matches preview:", len(data), "bytes")
    sys.exit(0)

# xcresulttool exports UUID filenames. Publish only the eight named screenshots.
styles = ("Default", "Dark", "Clear", "Tinted")
expected = {f"Home-{kind}-{style}" for kind in ("Icon", "Screen") for style in styles}
if expected - captures.keys():
    sys.exit("Missing icon preview attachments: " + ", ".join(sorted(expected - captures.keys())))
output = pathlib.Path("build/Previews/iOS/Icons")
output.mkdir(parents=True, exist_ok=True)
for name in expected:
    shutil.copyfile(captures[name], output / (name + ".png"))
print("Home Screen previews:", output.resolve())
PY

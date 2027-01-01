#!/bin/sh
# Exercise the user bootstrap namespace only. Never enable a login item,
# install a plist, use the application's identifiers or start its executable.
set -eu
cd "$(dirname "$0")/.."
products=build/DerivedData/Build/Products/Debug
app="$products/Caffeinate.app"
uid=$(id -u)
domain="gui/$uid"
[ "$uid" -ne 0 ] && [ "$(launchctl managername)" = Aqua ] && launchctl print "$domain" >/dev/null || {
    echo "Run as an ordinary user in an active macOS desktop session." >&2
    exit 1
}
id="com.caffeinate.launchtest.$(uuidgen)"
label="$id.session"
target="$domain/$label"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/caffeinate-agent.XXXXXX")
loaded=false
cleanup() {
    if "$loaded"; then
        # A failed test can leave its own process blocked in a run loop.
        # Scope any forced cleanup to this randomly named disposable job.
        if launchctl print "$target" 2>/dev/null | grep -Fq "$label.plist"; then
            launchctl kill SIGKILL "$target" 2>/dev/null || true
            launchctl bootout "$target" 2>/dev/null || true
        fi
        attempts=0
        while launchctl print "$target" >/dev/null 2>&1 && [ "$attempts" -lt 60 ]; do
            sleep 0.05
            attempts=$((attempts+1))
        done
        if launchctl print "$target" >/dev/null 2>&1; then
            echo "Could not unload temporary job $target at $scratch" >&2
            exit 1
        fi
    fi
    for suite in "$id" "$id.service"; do
        defaults delete "$suite" >/dev/null 2>&1 || true
        rm -f "$HOME/Library/Preferences/$suite.plist"
    done
    rm -rf "$scratch"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
host="$scratch/Probe.app"
agent="$host/Contents/Helpers/CaffeinateService.app"
ui="$host/Contents/MacOS/Caffeinate"
plist="$scratch/$label.plist"
cli="$app/Contents/MacOS/caff"
config="$scratch/profile/config.jsonc"
xcrun swiftc -j 8 -swift-version 6 -parse-as-library -I "$products" "$products/CaffeinateCore.o" \
    -import-objc-header Apps/CaffeinateMac/Bridge/CaffeinateMac-Bridging-Header.h \
    SharedMac/*/*.swift SharedUI/DesignTokens.swift Apps/CaffeinateMac/System/*.swift \
    Apps/CaffeinateMac/App/AppState.swift Apps/CaffeinateService/ServiceHost.swift \
    Tests/LaunchAgentProbe/Probe.swift -o "$scratch/Probe"
make_probe_bundle() {
    mkdir -p "$1/Contents/MacOS" "$1/Contents/Resources"
    cp "$scratch/Probe" "$1/Contents/MacOS/$3"
    cp -R "$app/Contents/Resources/CaffeinateCore_CaffeinateCore.bundle" "$1/Contents/Resources/"
    info="$1/Contents/Info.plist"
    plutil -create xml1 "$info"
    plutil -insert CFBundleExecutable -string "$3" "$info"
    plutil -insert CFBundleIdentifier -string "$2" "$info"
    plutil -insert CFBundlePackageType -string APPL "$info"
    plutil -insert CFBundleVersion -string 1 "$info"
    plutil -insert LSUIElement -bool true "$info"
    codesign --force --sign - --options runtime "$1"
}
make_probe_bundle "$agent" "$id.service" CaffeinateService
make_probe_bundle "$host" "$id" Caffeinate
codesign --verify --deep --strict "$host"
# SMAppService resolves BundleProgram relative to the parent app. For a
# standalone bootstrap supply the equivalent absolute path to the test binary.
cp "$app/Contents/Library/LaunchAgents/com.caffeinate.mac.session.plist" "$plist"
program=$(plutil -extract BundleProgram raw -o - "$plist")
[ "$program" = Contents/Helpers/CaffeinateService.app/Contents/MacOS/CaffeinateService ]
plutil -remove BundleProgram "$plist"
plutil -insert Program -string "$host/$program" "$plist"
plutil -replace Label -string "$label" "$plist"
plutil -replace MachServices -json "{\"$label\":true}" "$plist"
plutil -insert ThrottleInterval -integer 1 "$plist"
plutil -insert StandardErrorPath -string "$scratch/stderr.log" "$plist"
agent_process_id() { launchctl print "$target" | awk '$1=="pid" && $2=="=" {print $3; exit}'; }
await_agent_exit() {
    count=0
    while [ -n "$(agent_process_id)" ] && [ "$count" -lt "${1:-100}" ]; do
        sleep 0.05
        count=$((count+1))
    done
    [ -z "$(agent_process_id)" ] || { echo "Temporary agent failed to exit." >&2; exit 1; }
    if "$cli" --config "$config" --json status > /dev/null; then
        echo "CLI found an owner after exit." >&2
        exit 1
    fi
}
read_timer_deadline() {
    "$cli" --config "$config" --json status > "$scratch/status.json"
    [ "$(plutil -extract status.owner raw -o - "$scratch/status.json")" = service ] || exit 1
    plutil -extract status.expiresAt raw -o - "$scratch/status.json"
}
echo "Checking on-demand launch as $target"
loaded=true
launchctl bootstrap "$domain" "$plist"
[ -z "$(agent_process_id)" ]
"$ui" start
original=$(agent_process_id)
[ -n "$original" ]
expiry=$(read_timer_deadline)
"$ui" resume
[ "$(agent_process_id)" = "$original" ] && [ "$(read_timer_deadline)" = "$expiry" ] || exit 1
launchctl kill SIGTERM "$target"
await_agent_exit
"$ui" restart
expiry=$(read_timer_deadline)
launchctl kill SIGKILL "$target"
await_agent_exit
"$ui" inactive
[ "$(od -An -tu1 "$scratch/owner/session.lock" | tr -d ' ')" = 1 ]
"$ui" recover
[ "$(read_timer_deadline)" = "$expiry" ]
"$ui" quit
await_agent_exit
[ "$(od -An -tu1 "$scratch/owner/session.lock" | tr -d ' ')" = 0 ]
"$ui" inactive
[ "$(od -An -tu1 "$scratch/owner/session.lock" | tr -d ' ')" = 0 ]
# Even the fresh, read-only Mach lookup should go away on its own.
await_agent_exit 400
echo "On-demand launch, UI reattachment, CLI, SIGTERM, crash recovery, quit and idle exit passed."

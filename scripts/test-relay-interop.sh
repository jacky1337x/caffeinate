#!/bin/sh
# Keep the test process independent of developer credentials and public relays.
set -eu
cd "$(dirname "$0")"/..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
case "${1-}" in
    go)
        go build -C Services/relay -trimpath -o "$tmp/relay" .
        filter='LANIntegrationTests.testSelfHostedRelay'
        watch=0
        ;;
    worker)
        printf '#!/bin/sh\nexport CAFFEINATE_TEST_ISSUE=1\nexec "%s" "%s" "$@"\n' "$(command -v node)" \
            "$PWD/Services/relay-cloudflare/scripts/loopback.mjs" > "$tmp/relay"
        chmod +x "$tmp/relay"
        filter='LANIntegrationTests.test(SelfHostedRelay|ContactWatch|AutomaticHosted)'
        watch=1
        ;;
    *) echo "Usage: $0 go|worker" >&2; exit 2 ;;
esac

# XCTest otherwise buffers all case names until the suite exits in CI.
env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
    ${DEVELOPER_DIR:+DEVELOPER_DIR="$DEVELOPER_DIR"} \
    NSUnbufferedIO=YES CAFFEINATE_TEST_RELAY="$tmp/relay" CAFFEINATE_TEST_WATCH="$watch" \
    swift test --package-path Packages/CaffeinateCore --filter "$filter"

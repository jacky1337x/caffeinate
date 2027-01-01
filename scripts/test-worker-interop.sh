#!/bin/sh
set -eu
cd "$(dirname "$0")"/..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$(command -v node)" "$PWD/Services/relay-cloudflare/scripts/loopback.mjs" > "$tmp/relay"
chmod +x "$tmp/relay"
CAFFEINATE_TEST_RELAY="$tmp/relay" CAFFEINATE_TEST_WATCH=1 \
  swift test --package-path Packages/CaffeinateCore --filter 'LANIntegrationTests.test(SelfHostedRelay|ContactWatch)'

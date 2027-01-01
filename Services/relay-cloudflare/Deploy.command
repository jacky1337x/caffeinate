#!/bin/sh
set -eu
CDPATH= cd "$(/usr/bin/dirname "$0")"

if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    printf '%s\n' \
        'Install Node.js with npm from https://nodejs.org/ and reopen Deploy.command.' \
        '请先从 https://nodejs.org/ 安装含 npm 的 Node.js，再重新打开 Deploy.command。' >&2
    exit 1
fi

exec node scripts/deploy.mjs "$@"

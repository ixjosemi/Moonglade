#!/bin/sh

payload=${1:-}
if [ -z "$payload" ]; then
    exit 0
fi
# Invoked by absolute path from Codex's notify argv, so $0 names its directory.
script_directory=${0%/*}
/usr/bin/printf '%s' "$payload" | \
    "$script_directory/moonglade" hook codex-notify --pid "$PPID" >/dev/null 2>&1 || true
exit 0

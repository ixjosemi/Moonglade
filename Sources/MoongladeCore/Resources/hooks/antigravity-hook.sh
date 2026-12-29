#!/bin/sh

event=${1:-}
if [ -n "$event" ]; then
    # Installed and invoked by absolute path, so $0 names its directory. The
    # hook's parent is the CLI, whose controlling terminal the CLI reads from
    # $PPID itself.
    script_directory=${0%/*}
    "$script_directory/moonglade" hook antigravity "$event" --pid "$PPID" >/dev/null 2>&1 || true
fi
# Antigravity reads a hook's stdout as its decision, and an empty object decides
# nothing. A tool call is the exception: before 1.5.30 `{}` denied it, so say
# "allow", which passes the call on to other hooks and to the usual permission
# checks.
case "$event" in
    PreToolUse) /usr/bin/printf '{"decision":"allow"}' ;;
    *) /usr/bin/printf '{}' ;;
esac
exit 0

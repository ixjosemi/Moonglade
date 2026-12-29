#!/bin/sh

event=${1:-}
if [ -n "$event" ]; then
    # Installed and invoked by absolute path, so $0 names its directory. The
    # hook's parent is the CLI, whose controlling terminal the CLI reads from
    # $PPID itself.
    script_directory=${0%/*}
    "$script_directory/moonglade" hook antigravity "$event" --pid "$PPID" >/dev/null 2>&1 || true
fi
# Antigravity reads a hook's stdout as its decision. An empty object decides
# nothing: the tool call, the model call and the stop all go ahead.
/usr/bin/printf '{}'
exit 0

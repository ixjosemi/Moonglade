#!/bin/sh

event=${1:-}
if [ -z "$event" ]; then
    exit 0
fi

# The hook is installed and invoked by absolute path, so $0 names its
# directory without spawning dirname. The CLI reads the agent's controlling
# terminal from $PPID itself.
script_directory=${0%/*}
"$script_directory/moonglade" hook claude "$event" --pid "$PPID" >/dev/null 2>&1 || true
exit 0

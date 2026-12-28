#!/bin/sh

event=${1:-}
if [ -z "$event" ]; then
    exit 0
fi

# The hook is installed and invoked by absolute path, so $0 names its
# directory without spawning dirname. The CLI reads the agent's controlling
# terminal from $PPID itself.
script_directory=${0%/*}

# Claude waits on this one and reads the answer from stdout. No socket means
# the panel is not answering prompts, so throw the request away unread; leaving
# it in the pipe would break the pipe under Claude when it is a large one. exec
# makes the CLI the process Claude signals once its own prompt is refused; a
# failed exec ends sh with an error status, so check the binary first.
if [ "$event" = PermissionRequest ]; then
    if [ -S "$script_directory/../permission.sock" ] && [ -x "$script_directory/moonglade" ]; then
        exec "$script_directory/moonglade" hook claude-permission --pid "$PPID" 2>/dev/null
    fi
    /bin/cat >/dev/null
    exit 0
fi

"$script_directory/moonglade" hook claude "$event" --pid "$PPID" >/dev/null 2>&1 || true
exit 0

#!/bin/sh

# Antigravity draws whatever a status line command prints, so this one prints
# nothing: it only reports the state it is handed. Installed and invoked by
# absolute path, so $0 names its directory.
script_directory=${0%/*}
"$script_directory/moonglade" hook antigravity-statusline --pid "$PPID" >/dev/null 2>&1 || true
exit 0

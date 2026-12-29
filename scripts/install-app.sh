#!/bin/sh
# Install an already-built Moonglade.app.
#
#   install-app.sh <path-to-Moonglade.app>
#
# Stages the bundle, stops this user's instance, replaces the installed copy,
# launches the app, wires the agent hooks, and verifies the result with
# `moonglade doctor`. Safe to re-run at any time.
#
# This script ships inside the bundle at Contents/Resources/install-app.sh.
# The remote installer is fetched standalone through curl and cannot read this
# repository, so it runs this copy out of the archive it just verified — the
# source install and the download install then share one implementation
# instead of two that drift.
set -eu

if [ "$#" -ne 1 ]; then
    /usr/bin/printf 'usage: install-app.sh <path-to-Moonglade.app>\n' >&2
    exit 2
fi

bundle="$1"
executable="$bundle/Contents/MacOS/Moonglade"
command_line_tool="$bundle/Contents/Resources/bin/moonglade"

if [ ! -x "$executable" ] || [ ! -x "$command_line_tool" ]; then
    /usr/bin/printf 'error: %s is not a complete Moonglade bundle.\n' "$bundle" >&2
    exit 1
fi

step() { /usr/bin/printf '\n==> %s\n' "$1"; }

# Hooks and the doctor run after the app is replaced and launched, so their
# failures must not stop the script: say what failed and how to retry it, and
# let the final exit status carry the failure.
report_failure() {
    /usr/bin/printf 'error: %s (see the output above). The app is installed and running.\n' "$1" >&2
    /usr/bin/printf 'Fix what it reports, then run:\n  "%s" %s\n' "$command_line_tool_installed" "$2" >&2
}

app_destination="/Applications/Moonglade.app"
if [ ! -w "/Applications" ]; then
    app_destination="$HOME/Applications/Moonglade.app"
    /bin/mkdir -p "$HOME/Applications"
fi

user_id="$(/usr/bin/id -u)"
staging_directory=""
# Set once this script has stopped the app. An update started from the app's
# own Settings runs unattended, so a failure after that point must not leave
# the user without Moonglade: on the way out, reopen whatever bundle is
# installed (the previous one, when the replace failed).
reopen_on_failure=""
finish() {
    exit_status=$?
    if [ "$exit_status" -ne 0 ] && [ -n "$reopen_on_failure" ] && [ -d "$reopen_on_failure" ] \
        && ! /usr/bin/pgrep -U "$user_id" -x Moonglade >/dev/null 2>&1; then
        /usr/bin/printf 'Reopening %s.\n' "$reopen_on_failure" >&2
        /usr/bin/open "$reopen_on_failure" || true
    fi
    if [ -n "$staging_directory" ]; then /bin/rm -rf "$staging_directory"; fi
}
trap finish EXIT
if [ ! "$bundle" -ef "$app_destination" ]; then
    step "Staging app for $app_destination"
    staging_directory="$(/usr/bin/mktemp -d "$(/usr/bin/dirname "$app_destination")/.moonglade-install.XXXXXX")"
    /usr/bin/ditto "$bundle" "$staging_directory/Moonglade.app"
fi

# Installing over a running app leaves the old process attached to a bundle
# that no longer exists, so it has to exit before the copy.
step "Stopping the running instance (if any)"
if /usr/bin/pgrep -U "$user_id" -x Moonglade >/dev/null 2>&1; then
    reopen_on_failure="$app_destination"
    /usr/bin/pkill -U "$user_id" -x Moonglade
    attempts=0
    while /usr/bin/pgrep -U "$user_id" -x Moonglade >/dev/null 2>&1; do
        attempts=$((attempts + 1))
        if [ "$attempts" -ge 20 ]; then
            /usr/bin/printf 'error: Moonglade did not exit; close it and re-run.\n' >&2
            exit 1
        fi
        /bin/sleep 0.25
    done
    /usr/bin/printf 'stopped.\n'
else
    /usr/bin/printf 'not running.\n'
fi

step "Installing app to $app_destination"
if [ -n "$staging_directory" ]; then
    if [ -e "$app_destination" ]; then
        /bin/mv "$app_destination" "$staging_directory/previous.app"
    fi
    if ! /bin/mv "$staging_directory/Moonglade.app" "$app_destination"; then
        if [ -e "$staging_directory/previous.app" ]; then
            if ! /bin/mv "$staging_directory/previous.app" "$app_destination"; then
                /usr/bin/printf 'error: could not restore the previous app; recover it from %s/previous.app.\n' "$staging_directory" >&2
                if [ -n "$reopen_on_failure" ]; then
                    reopen_on_failure="$staging_directory/previous.app"
                fi
                staging_directory=""
                exit 1
            fi
        fi
        /usr/bin/printf 'error: could not replace the installed app.\n' >&2
        exit 1
    fi
fi

step "Launching Moonglade"
/usr/bin/open "$app_destination"
attempts=0
until /usr/bin/pgrep -U "$user_id" -x Moonglade >/dev/null 2>&1; do
    attempts=$((attempts + 1))
    if [ "$attempts" -ge 20 ]; then
        /usr/bin/printf 'error: Moonglade did not appear after launch.\n' >&2
        exit 1
    fi
    /bin/sleep 0.25
done
/usr/bin/printf '✓ app running (pid %s)\n' "$(/usr/bin/pgrep -U "$user_id" -x Moonglade)"

command_line_tool_installed="$app_destination/Contents/Resources/bin/moonglade"

step "Wiring agent hooks (Claude Code / OpenCode / Codex / Pi / Antigravity)"
install_status=0
if ! "$command_line_tool_installed" install; then
    report_failure "hook wiring failed" install
    install_status=1
fi

step "Verifying installation (moonglade doctor)"
doctor_status=0
doctor_output="$("$command_line_tool_installed" doctor)" || doctor_status=$?
/usr/bin/printf '%s\n' "$doctor_output"
if [ "$doctor_status" -ne 0 ]; then
    failures="$(/usr/bin/printf '%s\n' "$doctor_output" | /usr/bin/sed -n '/^✗ /p')"
    # A foreign notify is deliberately preserved, and so is an Antigravity
    # file that Moonglade cannot change or whose status line is taken. Keep
    # the doctor's instruction visible, but do not fail an otherwise complete
    # installation for it.
    if [ -n "$failures" ] && ! /usr/bin/printf '%s\n' "$failures" \
        | /usr/bin/grep -v \
            -e '^✗ Codex notify: .*which does not forward to ours' \
            -e '^✗ Antigravity ' >/dev/null; then
        /usr/bin/printf '\n'
        case "$failures" in
            *'✗ Codex notify: '*)
                /usr/bin/printf 'Codex notify needs the manual forwarding step shown above.\n' ;;
        esac
        case "$failures" in
            *'✗ Antigravity '*)
                /usr/bin/printf 'Antigravity needs the step shown above.\n' ;;
        esac
    else
        report_failure "the installation check failed" doctor
        install_status=1
    fi
fi

summary=""
if [ "$install_status" -eq 0 ] && [ "$doctor_status" -eq 0 ]; then
    summary="All good. "
fi
/usr/bin/printf '\n%sAgents already running must be restarted to pick up the hooks.\n' "$summary"
/usr/bin/printf 'OpenCode loads plugins in its background service: also run\n'
/usr/bin/printf '  opencode service restart\n'
exit "$install_status"

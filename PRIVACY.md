# Privacy

Moonglade does not contain telemetry, analytics, advertising, or crash reporting. Its only network request is the update check. While it answers permission prompts it listens on a Unix socket, a local file that no other machine can reach.

Settings carries a Buy Me a Coffee link. Clicking it hands `buymeacoffee.com` to the default browser; Moonglade itself sends nothing.

## Update checks

Off by default. With **Check for updates automatically** on in Settings → General, Moonglade asks `api.github.com` for the latest Moonglade release at launch and then once a day, retrying hourly when a check could not reach GitHub; **Check Now** asks once. The request is an anonymous `GET` carrying only the installed version in its `User-Agent`, and a fixed `Accept-Language: en` rather than your Mac's languages. GitHub sees the request and your IP address, as with any download from it. Source builds never check.

Installing an update runs the installer copy bundled inside the running app, which downloads the release from GitHub and verifies it before replacing the app. Its output is written to `~/.moonglade/update.log` (mode `0600`), replaced on each attempt.

## Data read

- running Claude Code, OpenCode, Codex, Pi, and Convoy process metadata;
- process identifiers, working directories, terminal names, TTYs, and terminal session identifiers;
- the optional `ORCA_TERMINAL_HANDLE` exported by an Orca-hosted session;
- Herdr pane and local socket identifiers exported by the hosting terminal;
- tmux pane IDs and local server socket paths exported through `TMUX_PANE` and `TMUX`, pane TTYs for safe closure, and attached clients' TTYs and process IDs for host focus;
- for sessions in Goatty, the app's bundle identifier and herdr-core's terminal address and local socket (`HC_TERMINAL_ID`, `HC_TERMINAL_SOCKET`), and, through `herdr-core get`, that terminal's title and foreground process ID — the rest of herdr-core's answer is discarded;
- when focused-window display selection is enabled, the frontmost application's PID and normal on-screen window bounds, but never window names, images, or content;
- Moonglade lifecycle hooks from Claude Code, plugin events from OpenCode, and extension events from Pi;
- when answering Claude Code permission prompts from the notch is turned on, which it is not by default: each pending request, including the command, the path, or the file content it is about;
- terminal identifiers, titles, and working directories enumerated from Ghostty through background Apple Events, using macOS Automation permission;
- Codex JSONL rollout files under `~/.codex/sessions`, which may contain conversation content;
- Convoy run metadata under `~/.convoy/runs`, from which Moonglade retains run lifecycle and exact phase session identifiers;
- the configuration files modified when the user explicitly runs `moonglade install` or presses **Set Up** in the setup window, and, while that window is open, the same files to show whether each integration is in place;
- while the setup window is open, which of the ten terminals it knows are installed and whether macOS lets Moonglade control the ones it can jump to, or for Goatty, which needs no such permission, whether it is open; when the user presses **Test Jump**, the identifier of that terminal's front tab. None of this is stored.

Moonglade scans Codex rollout lines locally but extracts and retains only session and lifecycle metadata. Prompt and response fields are discarded. It does not inspect project source files, environment secrets, or API credentials.

A permission request is held in memory only while it is pending, by the waiting hook and by the app that shows it. It is dropped when you answer it, when it is refused in the terminal, when the command you allowed in the terminal finishes, when its session ends, and when you quit the app or turn the setting off. Neither the request nor your decision is written to a state document, a log, or `moonglade debug`. The `PermissionRequest` hook is installed with the others, but with the setting off it discards the request without looking at it.

Focused-window geometry is sampled locally, reused for up to half a second, and never stored. Moonglade does not request Accessibility or Screen Recording access; if macOS withholds the geometry, display selection falls back to the pointer, then the last selected display, then the first connected display.

Published Apple Silicon builds use a stable self-signed certificate so Automation permissions survive updates. They are not Developer ID-signed or notarized. The installer downloads over HTTPS and verifies both the archive checksum and the pinned app identifier/certificate before executing the bundled installer; this trusts the signing key and the canonical Pages delivery path, rather than Apple's notarization service. See [SECURITY.md](SECURITY.md#published-builds) for the trust model. Terminal focusing follows a user action; the Ghostty metadata enumeration above also uses Automation in the background. The setup window checks that permission without making macOS ask for it, which it does only when **Allow…** is pressed.

## Data stored

Transient session metadata is stored as JSON in `~/.moonglade/state`. The directory is mode `0700` and files are mode `0600`. Permission requests and the answers to them are never stored. State may include project paths, process IDs, status, timestamps, terminal identifiers, an Orca terminal handle, Herdr pane/socket identity, herdr-core terminal/socket identity, tmux pane/socket identity, Ghostty match provenance, and a window-title hint. Moonglade also stores a private, bounded ownership index containing only OpenCode session IDs already named by Convoy metadata; it uses those IDs to keep internal pipeline phases out of the global session list.

No Moonglade data leaves the Mac; the update check sends only the installed version. Uninstall integrations with `moonglade uninstall` after quitting the app and your agents, which would otherwise recreate the state directory; this removes Moonglade-owned hooks, plugin files, binaries, and state. It keeps `~/.claude/settings.json.moonglade-backup`, the one-time copy of your Claude settings from before the first install, for you to delete.

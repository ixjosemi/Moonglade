# Privacy

Moonglade is local-only. It does not contain networking code, telemetry, analytics, advertising, or crash reporting.

Settings carries a Buy Me a Coffee link. Clicking it hands `buymeacoffee.com` to the default browser; Moonglade itself sends nothing.

## Data read

- running Claude Code, OpenCode, and Codex process metadata;
- process identifiers, working directories, terminal names, TTYs, and terminal session identifiers;
- the optional `ORCA_TERMINAL_HANDLE` exported by an Orca-hosted session;
- Herdr pane and local socket identifiers exported by the hosting terminal;
- for sessions in Goatty, the app's bundle identifier and herdr-core's terminal address and local socket (`HC_TERMINAL_ID`, `HC_TERMINAL_SOCKET`), and, through `herdr-core get`, that terminal's title and foreground process ID — the rest of herdr-core's answer is discarded;
- when focused-window display selection is enabled, the frontmost application's PID and normal on-screen window bounds, but never window names, images, or content;
- Moonglade hook events from Claude Code and OpenCode;
- Codex JSONL rollout files under `~/.codex/sessions`, which may contain conversation content;
- Convoy run metadata under `~/.convoy/runs`, from which Moonglade retains run lifecycle and exact phase session identifiers;
- the configuration files modified when the user explicitly runs `moonglade install`.

Moonglade scans Codex rollout lines locally but extracts and retains only session and lifecycle metadata. Prompt and response fields are discarded. It does not inspect project source files, environment secrets, or API credentials.

Focused-window geometry is sampled locally, reused for up to half a second, and never stored. Moonglade does not request Accessibility or Screen Recording access; if macOS withholds the geometry, display selection falls back to the pointer, then the last selected display, then the first connected display.

## Data stored

Transient session metadata is stored as JSON in `~/.moonglade/state`. The directory is mode `0700` and files are mode `0600`. State may include project paths, process IDs, status, timestamps, terminal identifiers, an Orca terminal handle, Herdr pane/socket identity, herdr-core terminal/socket identity, and a window-title hint. Moonglade also stores a private, bounded ownership index containing only OpenCode session IDs already named by Convoy metadata; it uses those IDs to keep internal pipeline phases out of the global session list.

No Moonglade data leaves the Mac. Uninstall integrations with `moonglade uninstall` after quitting the app and your agents, which would otherwise recreate the state directory; this removes Moonglade-owned hooks, plugin files, binaries, and state. It keeps `~/.claude/settings.json.moonglade-backup`, the one-time copy of your Claude settings from before the first install, for you to delete.

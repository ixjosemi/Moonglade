# Privacy

Moonglade does not contain telemetry, analytics, advertising, or crash reporting. Its only network request is the update check. While it answers permission prompts it listens on a Unix socket, a local file that no other machine can reach.

Settings carries a Buy Me a Coffee link. Clicking it hands `buymeacoffee.com` to the default browser; Moonglade itself sends nothing.

## Update checks

Off by default. With **Check for updates automatically** on in Settings → General, Moonglade asks `api.github.com` for the latest Moonglade release at launch and then once a day, retrying hourly when a check could not reach GitHub; **Check Now** asks once. The request is an anonymous `GET` carrying only the installed version in its `User-Agent`, and a fixed `Accept-Language: en` rather than your Mac's languages. GitHub sees the request and your IP address, as with any download from it. Source builds never check.

Installing an update runs the installer copy bundled inside the running app, which downloads the release from GitHub and verifies it before replacing the app. Its output is written to `~/.moonglade/update.log` (mode `0600`), replaced on each attempt.

## Data read

- running Claude Code, OpenCode, Codex, Antigravity, Pi, and Convoy process metadata;
- process identifiers, working directories, terminal names, TTYs, and terminal session identifiers;
- the bundle identifier of the app each agent was started from (`__CFBundleIdentifier`), and, when you click a session, the names, bundle identifiers, locations and process IDs of the apps running at that moment, to find the one to bring forward, then the frontmost application's PID, to see that it came; neither the list nor that PID is stored;
- the optional `ORCA_TERMINAL_HANDLE` exported by an Orca-hosted session;
- Herdr pane and local socket identifiers exported by the hosting terminal;
- tmux pane IDs and local server socket paths exported through `TMUX_PANE` and `TMUX`, pane TTYs for safe closure, and attached clients' TTYs and process IDs for host focus;
- for sessions in Mirador, herdr-core's terminal address and local socket (`HC_TERMINAL_ID`, `HC_TERMINAL_SOCKET`), and, through `herdr-core get`, that terminal's title and foreground process ID — the rest of herdr-core's answer is discarded;
- when focused-window display selection is enabled, the frontmost application's PID and normal on-screen window bounds, but never window names, images, or content;
- Moonglade lifecycle hooks from Claude Code, plugin events from OpenCode, and extension events from Pi;
- hook and status line payloads from the Antigravity CLI, which also carry the signed-in account's email address, plan and quota, the latest prompt, and tool arguments. Moonglade reads the conversation ID and title, the parent conversation's ID, the agent state, the status of its subagents, the pending-confirmation flag, the working directory and workspace paths, the transcript path and the name of the tool being called, and discards the rest;
- when answering Claude Code permission prompts from the notch is turned on, which it is not by default: each pending request, including the command, the path, or the file content it is about;
- when finding the exact tab or pane in any app is turned on, which it is not by default, and after you click a session: the titles, labels and layout of that session's app, read through Accessibility to find the session's name. This includes text the app shows as labels, such as a conversation, but never what a text field, a terminal's text area, or a web page holds. It is compared in memory and nothing of it is stored;
- when the plan limits are turned on, which they are not by default: the limit figures in Codex's rollout files, and the ones in the JSON Claude Code gives its status line command, if you connect it in Settings → Usage or pass it to `moonglade claude-limits` from your own script. That pane also reads the status line command in `~/.claude/settings.json`, to tell whether it is connected;
- terminal identifiers, titles, and working directories enumerated from Ghostty through background Apple Events, once macOS Automation permission has been granted;
- Codex JSONL rollout files under `~/.codex/sessions`, which may contain conversation content;
- Convoy run metadata under `~/.convoy/runs`, from which Moonglade retains run lifecycle and exact phase session identifiers;
- the configuration files of the agents the user connects, in the setup window or with `moonglade install`; and the same files of all five to tell which agents are connected, while that window is open, when an update installs, and when `moonglade doctor` runs;
- while the setup window is open, whether each of those agents is installed: whether its command exists in a few usual directories, and the names, never the contents, of the files in its own directories. None of this is stored.

Moonglade scans Codex rollout lines locally but extracts and retains only session and lifecycle metadata, plus the plan limit figures while they are shown. Prompt and response fields are discarded. It does not inspect project source files, environment secrets, or API credentials.

A permission request is held in memory only while it is pending, by the waiting hook and by the app that shows it. It is dropped when you answer it, when it is refused in the terminal, when the command you allowed in the terminal finishes, when its session ends, and when you quit the app or turn the setting off. Neither the request nor your decision is written to a state document, a log, or `moonglade debug`. The `PermissionRequest` hook is installed with the others, but with the setting off it discards the request without looking at it.

Showing the plan limits makes no network request and reads no account, token or credential: it knows only what the agents already wrote or handed over on this Mac. Codex's figures stay in memory. Of the status line's JSON, which also names the session, its directory, its model and its cost, `moonglade claude-limits` keeps only what is listed under [Data stored](#data-stored). It never opens the session's transcript.

Focused-window geometry is sampled locally, reused for up to half a second, and never stored. This needs no Accessibility access, and Moonglade never requests Screen Recording; if macOS withholds the geometry, display selection falls back to the pointer, then the last selected display, then the first connected display.

Accessibility access is requested only when you turn on finding the exact tab or pane in any app. macOS grants it to Moonglade as a whole, for every app, so turn it off in System Settings too if you stop using it.

Published Apple Silicon builds use a stable self-signed certificate so Automation and Accessibility permissions survive updates. They are not Developer ID-signed or notarized. The installer downloads over HTTPS and verifies both the archive checksum and the pinned app identifier/certificate before executing the bundled installer; this trusts the signing key and the canonical Pages delivery path, rather than Apple's notarization service. See [SECURITY.md](SECURITY.md#published-builds) for the trust model. Opening a session follows a user action, and uses Automation only to select a tab, through a script that also activates the app; bringing an app forward needs no Automation by itself. The Ghostty metadata enumeration above also uses Automation in the background once it has been granted, and never asks for it.

## Data stored

Transient session metadata is stored as JSON in `~/.moonglade/state`. The directory is mode `0700` and files are mode `0600`. Permission requests and the answers to them are never stored. State may include project paths, process IDs, status, timestamps, terminal identifiers, the bundle identifier of the app the agent was started from, an Orca terminal handle, Herdr pane/socket identity, herdr-core terminal/socket identity, tmux pane/socket identity, Ghostty match provenance, a window-title hint, the title an agent gave the session, which usually summarizes what it was asked to do, and the IDs of the subagents a session has running. Moonglade also stores a private, bounded ownership index containing only OpenCode session IDs already named by Convoy metadata; it uses those IDs to keep internal pipeline phases out of the global session list.

While the plan limits are on, `~/.moonglade/usage/claude.json` holds the last figures Claude Code reported: the percentage used and the reset time of the 5-hour and weekly windows, and when they were reported. To tell a new figure from a repeated one, it also holds the last figures of up to 32 sessions, each under the first 16 hexadecimal digits of the SHA-256 of its session ID, and no other detail of the session. The directory is mode `0700` and the file `0600`. Turning the setting off deletes both and takes Moonglade out of the status line command that Connect changed, and `moonglade claude-limits` then discards its input without looking at it.

No Moonglade data leaves the Mac; the update check sends only the installed version. Uninstall integrations with `moonglade uninstall` after quitting the app and your agents, which would otherwise recreate the state directory; this removes Moonglade-owned hooks, its part of the status line command, plugin files, binaries, state, and plan limit figures. It keeps `~/.claude/settings.json.moonglade-backup`, the one-time copy of your Claude settings taken the first time Moonglade changed an existing file, and the same backup of each Antigravity file it rewrote, for you to delete.

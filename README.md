<p align="center">
  <img src="assets/header.svg" alt="The Moonglade panel, captured from the running app, hanging from the MacBook notch and listing four live agent sessions with their provider tile, status, title, project, branch or pipeline step, and elapsed time. Below it the moon throws its glade across the water, and on that water the collapsed bar carries a count per state" width="880"/>
</p>

**Know when your coding agents need you—without leaving the notch.**

Moonglade is a quiet, native macOS indicator for Claude Code, OpenCode, Codex CLI, Antigravity CLI, [Pi](https://github.com/badlogic/pi-mono), and [Convoy](https://github.com/Inakitajes/convoy) pipeline sessions. It lives around the MacBook notch (or as a pill on displays without one) and takes you back to the app a session runs in with one click: to the exact tab or pane where that app offers a way to select it.

<p align="center">
  <a href="https://buymeacoffee.com/ixjosemi"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" height="41"/></a>
</p>

## Why Moonglade?

- See global counts for running, waiting, and blocked sessions without having to infer them from provider icons.
- Click the status summary and its wide session menu grows out of the notch itself: provider, status light, session title taken from the live terminal tab, project directory, git branch (worktrees included) or Convoy pipeline step, how many subagents it has running, and elapsed time.
- Click a session to bring its app forward, whichever it is: a terminal, an editor, a desktop app, or one Moonglade has never heard of. There is no list of supported apps to wait for.
- Land on the exact tab or pane in Ghostty, cmux, iTerm2, Terminal, Orca, Herdr, and tmux. When one of them should have found the session and did not, its app still comes forward and the menu says so.
- Register the Orca CLI in **Orca → Settings → General → Orca CLI** first to reach the exact Orca terminal.
- Expand any row (chevron or right click) for inline actions: rename the session, copy the project path, reveal it in Finder, or kill the process — SIGTERM with SIGKILL escalation — and close its verified tmux pane or identified Ghostty tab. A guessed Ghostty match never authorizes closing a tab.
- Reach the exact tab or pane in other apps too, if you turn it on in **Settings → Sessions** (off by default). It needs Accessibility access and [does not work in every app](#in-any-other-app).
- Answer Claude Code permission prompts from the notch, if you turn it on in **Settings → Sessions** (off by default). What the agent wants to run appears whole under its session's row, one request at a time, with **Deny**, **Allow once** and those of Claude's own suggestions, such as always allowing a command, that Moonglade can describe exactly. When it is too long to fit, a button takes you to the terminal to approve it there. Click the request to answer from the keyboard. The prompt in the terminal stays available the whole time, and nothing is ever approved for you.
- See how much of your Claude and Codex plans is used, if you turn it on in **Settings → Usage** (off by default): one percentage per agent beside the Settings button of the open menu, and a click on it for the 5-hour and weekly limits and when they reset. Claude needs [one click to connect](#plan-limits).
- Watch Convoy pipeline runs as first-class sessions: the current step in the row, red light on human gates, and no duplicate rows for the OpenCode or Claude Code sessions that run a pipeline's phases.
- Closed terminals disappear immediately through kernel exit notifications, with a five-second scanner/reaper backstop for missed hooks and stale state.
- Follow the screen with the pointer by default, or choose the screen with the focused window — or a panel on every connected display — in Settings.
- Read a panel that belongs on the hardware: it hangs from the notch as a liquid-glass drop, stays pure black across the camera band, and answers the click with a Metal ripple. Frost and tint are tunable per display kind, and optional sounds can announce a session that needs you or one that just finished its turn.
- Pick the agents Moonglade should watch on the first launch, and practise one jump: three short steps, once, that you can open again from **Settings → General**.
- Keep all observation and state on your Mac.
- Update itself from Settings → General, checking GitHub for a new release only when you ask it to or turn on automatic checks.
- Run without telemetry, accounts, servers, or third-party Swift dependencies, at ~1% CPU and ~16 MB of memory.

## Session states

| State | In the bar | Meaning |
| --- | --- | --- |
| Running | Braille dot-matrix spinner | The agent is processing. |
| Waiting | Green dot | The session waits at the prompt for your next input. |
| Blocked | Red dot (an exclamation mark with *Differentiate without color* on) | A question, permission ask, or failed pipeline step needs you. |

Running and waiting sit on the left of the camera and blocked on its right, and each pair puts its round glyph on the outer screen edge so both wings meet the notch shoulders symmetrically. The bar shows a count for each state that actually exists right now — zero-count states leave no slot behind — and collapses to a single dimmed moon when no agent is running at all.

The menu always shows the real status and provider per session, using the same three glyphs. A session whose process has exited drops out of it, and the reaper deletes its state file.

A Claude Code or OpenCode session that delegates work stays one row, which adds how many subagents it has running, such as "2 subagents". The count is separate from the state, so a waiting or blocked session can show one too. A subagent that starts or ends does not change the state. In Claude Code, a tool call that a subagent completes does: it shows the session as running.

VoiceOver reads the collapsed bar as its counts ("2 running, 1 blocked") and each session row as its agent, name, state and elapsed time, followed by the subagents it has running and any permission request pending on it; the row's actions keep their own names, and the buttons of a request say what they do, for which tool and in which session.

## Requirements

- macOS 14 Sonoma or newer — macOS 26 for the real Liquid Glass backdrop, which degrades to a system blur below it;
- a MacBook with a notch for the intended UI placement;
- Swift 6.0 or newer to build from source;
- Node.js 20+ to run the OpenCode and Pi behavioral tests;
- OpenCode 2 for the OpenCode integration — its plugin uses the V2 plugin API, which OpenCode 1 cannot load;
- Antigravity CLI (`agy`) 1.5.28 or newer for the Antigravity integration — an older one does not report a permission prompt raised by a subagent;
- Pi 0.80.4 or newer for the Pi integration — its extension ends a turn on `agent_settled`, which older Pi does not emit, so an older Pi stays "working" after its first prompt;
- any terminal, editor, or desktop app to run the agents in. Landing on the exact tab needs Ghostty 1.3+ with AppleScript enabled, cmux with AppleScript enabled, iTerm2, Terminal, or Orca with its CLI registered in **Orca → Settings → General → Orca CLI**.

Apple Silicon is the tested development platform. Intel builds have not yet been validated.

## Install

One command downloads the latest release, verifies it against the published checksums, installs it into `/Applications`, launches it, refreshes the hooks of the agents already connected, and verifies everything:

```bash
curl -fsSL https://moonglade.josemi.me/install | sh
```

Read [the script](scripts/install-remote.sh) before running it if you would rather see what it does first. It needs Apple Silicon and macOS 14+, and it never prompts. Because `curl` does not set the quarantine attribute a browser download would, the app is not sent through Gatekeeper's unidentified-developer wall and you are never asked to disable a security control — the build is signed, but with a self-signed certificate rather than an Apple Developer identity, so it is not notarized.

The first time the app runs it opens [a setup window](#the-setup-window), where you pick the agents to connect; until then no agent's configuration is touched. Updating keeps the ones you have and opens nothing.

To build it yourself instead — the path for Intel Macs, which the published build does not cover — clone and run the source installer, which needs Swift 6.0 or newer:

```bash
git clone https://github.com/ixjosemi/Moonglade.git
cd Moonglade
./scripts/install.sh
```

Either command reinstalls: it stops the running instance, replaces the app, relaunches, and re-verifies. A local source build is ad-hoc signed — do not redistribute it as an official release.

Verify an existing installation at any time:

```bash
/Applications/Moonglade.app/Contents/Resources/bin/moonglade doctor
```

```
✓ hook binaries: all executables present in ~/.moonglade/bin
✓ state directory: ~/.moonglade/state exists
✓ Claude Code hooks: all lifecycle hooks registered in ~/.claude/settings.json
✓ Codex notify: notify hook registered in ~/.codex/config.toml
✓ OpenCode plugin: ~/.config/opencode/plugins/moonglade.js matches the bundled file
✓ Antigravity hooks: hooks registered in ~/.gemini/config/hooks.json
✓ Antigravity status line: status line command registered in ~/.gemini/antigravity-cli/settings.json
– Pi extension: not connected, nothing of Moonglade's in ~/.pi/agent/extensions/moonglade.ts — to connect it, run: …/moonglade install pi
```

`doctor` is read-only and exits non-zero when something is broken, so it is also usable from scripts. An agent you have not connected is listed with a dash and is not a fault.

### The setup window

It opens by itself once, on the first launch, and any time from **Settings → General → Set Up Moonglade…**. It has three steps, and any of them can be skipped:

- **Moonglade lives in your notch** names the three marks the bar counts with.
- **Which agents do you use?** shows the five agents Moonglade can be connected to. The ones on this Mac start picked; **Connect** writes to the configuration of those and of no other, with the same installer, checks and refusals as `moonglade install <agent>`. When a file needs your hand first, such as a `notify` line another tool owns, the window says which one and why, and lets you go on without that agent. Antigravity is connected through its hooks even when a status line of your own stays in place, and the window then says what that leaves out. An agent counts as installed when its command is in a usual place or it has left files of its own in your home, so one kept somewhere unusual appears once you have run it. Nothing here disconnects an agent.
- **Try it** puts one practice session in the notch, held in memory and labelled as such. Clicking it finishes the setup; it has no terminal, so nothing on your Mac moves.

macOS asks for Automation access later, the first time you open a session in Ghostty, cmux, iTerm2, or Terminal, and never from the background.

An earlier launch is recognised by the lock the app keeps in `~/.moonglade`, which `moonglade uninstall` removes, so installing again after that is a first launch.

### Manual build

For development without touching `/Applications`:

```bash
swift build
swift run moonglade-tests
./scripts/build-app.sh
open .build/Moonglade.app
```

SwiftPM cannot compile Metal sources, so the expansion ripple ships as a prebuilt `Sources/MoongladeApp/Resources/default.metallib`. After editing `Ripple.metal`, regenerate it with `./scripts/compile-shaders.sh` and commit the result.

### What the hook installer does

Without integrations the app still detects running agents (via a fast libproc process scan), but every session it finds that way shows as idle — the hooks are what feed real status changes. The setup window connects the agents you pick. From a terminal, `moonglade install` connects all five, and `moonglade install claude codex` only the ones named (`claude`, `codex`, `opencode`, `antigravity`, `pi`). Both installers run `moonglade install --connected`, which refreshes the agents already connected, each on its own, and adds none. Whichever way, it:

- installs the CLI and hook scripts under `~/.moonglade/bin`;
- merges Moonglade-owned Claude Code hooks into `~/.claude/settings.json` — `SessionStart`, `UserPromptSubmit`, `Notification`, `PostToolUse`, `PostToolUseFailure`, `PermissionRequest`, `SubagentStart`, `SubagentStop`, `Stop`, `StopFailure` and `SessionEnd` — preserving every existing setting and hook. It rewrites the file only when a hook is missing, and refuses a file that repeats a key inside one object: Claude Code reads the last copy, and a rewrite would keep the first;
- installs `~/.config/opencode/plugins/moonglade.js` only when it can do so safely;
- adds a Codex `notify` entry only when the root table has none, and says so when it leaves another tool's `notify` in place;
- installs the Pi extension `~/.pi/agent/extensions/moonglade.ts` only when it can do so safely;
- adds a hook named `moonglade` to Antigravity's `~/.gemini/config/hooks.json`, leaving every other hook as it is. What you change in that entry afterwards — a timeout, `"enabled": false`, a handler of your own beside Moonglade's — is left as you wrote it. If either Antigravity file cannot be read or changed, it is left alone, the install names it, and the other agents are wired all the same. Macs that share these files keep a hook each, and one whose script is not on a Mac is skipped there;
- sets `statusLine` in `~/.gemini/antigravity-cli/settings.json` only when nothing else holds it, stacked under the built-in status line so nothing you see changes. Antigravity runs a single status line command and reports permission prompts and plans awaiting your review nowhere else (nor, in the versions tried, 1.5.32 and 1.6.0, a turn you interrupt), so when Moonglade leaves another command in place it says so: sessions are still tracked through hooks, and the rest arrives once you run both from the same command, as below. That also covers Macs that share the file but not the home directory: one written with `~` works on all of them.

```json
"statusLine": {
  "command": "input=$(cat); printf %s \"$input\" | ~/.moonglade/bin/antigravity-statusline.sh; printf %s \"$input\" | ~/.gemini/antigravity-cli/statusline.sh"
}
```

The `PermissionRequest` hook is registered whether or not you answer prompts from the notch. While the setting is off there is no socket to talk to, so the hook exits at once without an answer and Claude Code asks in the terminal as usual.

Installation fails instead of replacing an unknown Moonglade-named plugin. Integration directories may be symlinks — common in dotfile setups — as long as they resolve to a directory you own inside your home; `~/.moonglade` itself must be symlink-free because hooks execute binaries from it. Agents started before installing need a restart to pick up the hooks. OpenCode 2 loads plugins in its shared background service, which survives TUI restarts — if `opencode plugin list` does not show `moonglade.opencode` after installing, run `opencode service restart` once. Because that service hosts every session, OpenCode documents record the service PID and the environment the service was started with; the service itself is never shown as a session, and the reaper rebinds each document to the visible `opencode` process it belongs to — by terminal identity when the document carries one, otherwise the only such process in its directory — one window per process.

To remove integrations and local state, first quit Moonglade and every running agent — the app and already-loaded OpenCode or Pi plugins write to `~/.moonglade/state` and would recreate it — then run:

```bash
/Applications/Moonglade.app/Contents/Resources/bin/moonglade uninstall
```

Then delete the app bundle. Uninstall removes only Moonglade's own entries: a hook you added to the same Claude Code group survives, the `notify` line Moonglade added to Codex's `config.toml` is removed, an OpenCode plugin or Pi extension without Moonglade's marker is left alone, and Antigravity's files lose only the handlers Moonglade wrote in the `moonglade` hook and a `statusLine` that is Moonglade's own; if one still runs a Moonglade script afterwards, from a command of yours or another Mac's hooks, it is named. It keeps `~/.claude/settings.json.moonglade-backup`, the copy of your settings from the first time Moonglade changed an existing file, and the same backup beside each Antigravity file it rewrote; delete them once you no longer need them. Review your Claude, Codex or Antigravity configuration if you manually modified Moonglade entries after installation.

## Opening a session

Clicking a session brings forward the app it runs in. Moonglade finds that app when you click, by walking up from the agent's process to a running app, so any app works without being listed here, also when it is set to hide from the Dock. When no app is among the agent's ancestors, because a background server keeps the session, Moonglade uses the app that server belongs to, judging by its identifier, and then the app the agent was started from, which the integrations record.

Some apps also offer a way to select one session. Moonglade uses it when the session runs in one of them:

| Where the session runs | What is selected | Notes |
| --- | --- | --- |
| Ghostty | surface ID, foreground PID, or TTY; unique title fallback within the working directory, or an exact session title in any tab when no tab reports that directory | Requires Ghostty 1.3+. Guessed surfaces can be focused but never closed; project-name hints require at least eight characters |
| cmux | exact surface ID, no fallback | Requires AppleScript enabled — cmux reports an empty `id` when it is off. Codex's daemon and OpenCode 2's background service know only the surface they were started from, so for their sessions cmux comes forward and the menu says the session was not found |
| iTerm2 | exact normalized session ID, then TTY | Selects the split, tab, and window. Sessions of Codex's daemon and OpenCode 2's background service go by the TTY of their own window |
| Terminal | exact TTY | Selects the tab and raises its containing window |
| Orca | exact terminal handle through `orca terminal switch --terminal <handle> --json` | Register the CLI in **Orca → Settings → General → Orca CLI**. Moonglade resolves it only from trusted standard locations or `~/.local/bin`. A missing or stale handle never selects another terminal |
| Herdr | exact pane ID through `herdr agent focus`, then the app around it comes forward | Requires the captured pane ID and socket path; incomplete or stale bindings select nothing. OpenCode 2 sessions run in its shared background service, and Codex ones can run in its daemon; both report the pane that service was started from, not the client's |
| tmux | validated server socket and pane ID, then the app of the most recently active client attached to that session: its Terminal tab, iTerm2 session, or Ghostty 1.4+ terminal, or just the app. In cmux, the surface the tmux server was started from, which may be another tab | `tmux` must be in a trusted standard install location. The pane is the one the agent is in, not one a shared service reported; when that cannot be told, only the app comes forward and the menu says so. It is still selected when no client is attached to its session or the client's app is unknown, and the menu says so; closing also verifies the pane's TTY. Sessions recorded before socket capture need another integration event |
| Any other app | nothing: the app comes forward as you left it, unless you turn on [the search](#in-any-other-app) | Mirador (formerly Goatty), Claude for Desktop, ChatGPT, Rex, and the terminals built into editors are here. Mirador rows are titled with herdr-core's title for the pane |

If a selection fails, the app still comes forward and the menu stays open to tell you that the session was not found in it. Moonglade never opens an app that is not running.

Mirador, Ghostty, Terminal, and an app Moonglade had never seen are the ones that have been brought forward on a real Mac. The rest, and any app hidden from the Dock, rely on the same steps and on automated tests; for Rex and T3 Code, only the processes that lead to them were checked.

macOS asks for Automation access the first time you open a session in Ghostty, cmux, iTerm2, or Terminal, never from the background. Without it their windows still come forward, but not the right tab. If denied, enable it under **System Settings → Privacy & Security → Automation**. Bringing an app forward needs no permission.

### In any other app

**Settings → Sessions → Find the exact tab or pane in any app** is off by default. With it on, when an app offers no way to select a session, or that way fails, Moonglade brings the app forward, looks for the session's name in its windows, and clicks it as you would. It looks first for the title the session is known to have. If that is not there exactly once, it gives the session's terminal a title nothing else has, made with invisible characters, for as long as it takes to find it, and then puts the old one back.

macOS asks for Accessibility access when you turn it on (**System Settings → Privacy & Security → Accessibility**). Where a name answers only to the pointer, the pointer jumps there and back. If you press a key or click while it looks, it stops and leaves you where you are.

It finds a session that its app shows as a window, a tab, or a label with the session's or the terminal's title. It does not find:

- a session in an app drawn as a web page, as VS Code and most desktop chats are, because what a page says is not to be trusted with a click;
- a session whose app writes titles of its own, as Rex does, or a terminal set to a fixed title;
- a session whose agent changes its title many times a second, as Codex does while it works, in a window with hundreds of elements;
- a split that is not the one in use in its tab, because the tab shows only that one's title;
- a session in a window on another space than the one the app comes forward in;
- a session inside Herdr, or one with neither a terminal nor a known title, as in most desktop apps.

The app still comes forward then, and the menu says that the session was not found if there was something to look for. For a session in tmux it says nothing, because its pane is selected all the same. In a terminal that is not found and does not keep past titles, the tab may say Moonglade's best guess until the agent writes its title again.

## Plan limits

**Settings → Usage → Show plan limits** is off by default. With it on, the open session menu shows a percentage per agent to the left of the Settings button. Click it for both limits of each agent, five hours and weekly, with what is used and when each one resets. The same pane chooses the agents, which limit the percentage is about, and whether it counts what is used or what is left.

With 10% or less left a figure turns amber, and a used up limit shows how long until it is back. The bar does not change, and there is no sound or notification. A limit past its reset shows a dash until the agent reports again.

**Codex** needs nothing else: the figures are in the rollout files Moonglade already reads.

**Claude Code** gives its limits only to its [status line command](https://code.claude.com/docs/en/statusline), and only for claude.ai subscriptions. **Connect**, in the same pane, adds Moonglade to that command in `~/.claude/settings.json`. Your own status line keeps running inside it and prints what it always printed; if you have none, nothing is printed. The one exception is a command with a here-document that never closes: the shell lets it pass on its own, but not inside another command. Turning the limits off, or `moonglade uninstall`, puts it back as it was. A status line set in a project's own settings takes the place of yours there, and reports nothing here.

To leave the setting alone, hand Moonglade the same JSON from your own script instead, before the script prints:

```bash
input=$(cat)
printf '%s' "$input" | ~/.moonglade/bin/moonglade claude-limits
```

Moonglade does not read your script, so it knows the limits arrive only while they do: after five hours without one the pane offers **Connect** again. Leave it, and it goes away with the next Claude session.

The command keeps the percentage used and the reset time of the two windows, when they were reported, and a fingerprint of the session, to know when it is only repeating itself. It prints nothing and always exits 0, and with the setting off it keeps nothing. Take a line you added yourself out if you uninstall Moonglade.

## How it works

Claude hooks, an OpenCode plugin, a Pi extension, Antigravity's hooks and status line command, the Codex rollout watcher, the Convoy runs watcher, and a process fallback produce versioned session documents under `~/.moonglade/state`. The integrations preserve the identifier of the app the agent was started from, and optional Orca terminal handles, Herdr pane/socket identity, and herdr-core terminal/socket identity when those hosts provide them; each is validated before it can drive focus. The app observes that directory and renders active sessions. State is written atomically with user-only permissions. Convoy needs no hook at all: its run metadata under `~/.convoy/runs` is read directly, and a run is only shown while its recorded server process is verifiably alive. Phase session IDs named by Convoy, whether the phase runs on OpenCode or Claude Code, are retained in a private ownership index and filtered at repository load time, so internal phases stay hidden even after a hook or plugin rewrite or app restart; once a run has finished, its phase documents are removed.

Everything is event-driven and off the main thread: a libproc-based scanner (no subprocesses, ~2 ms per full sweep) runs every 5 seconds while a visible agent is running (every 30 seconds otherwise), kernel `EVFILT_PROC` exit watchers reap closed sessions instantly, and directory observation with debounce delivers state changes to the UI. A native session that has been quiet for a full scan interval is also checked against the detected agent set; removal requires two consecutive misses, so one transient metadata-read failure cannot hide a live session. Terminal identity disambiguates agents sharing a project directory. Claude, OpenCode, and Antigravity status changes land in well under a second; Codex and Convoy ride the heartbeat. Session titles follow the live Ghostty tab title, or for a Mirador pane the title herdr-core reports for it — cleaned of status decorations, then truncated by the row's width rather than a fixed character count — and a manual rename (persisted in `~/.moonglade/session-names.json`) always wins. Agent matching accepts either the kernel-resolved executable path or `argv[0]`, so versioned symlink installs like `~/.local/bin/claude → …/versions/x.y.z` are detected correctly.

Permission prompts take a path of their own and never touch those documents: Claude Code's `PermissionRequest` hook hands the request to the app over a local Unix socket and waits for the answer on the same connection. If anything goes wrong — the app is closed, the setting is off, the request cannot be read — the hook prints nothing and the terminal prompt carries on.

See [Architecture](docs/ARCHITECTURE.md) for the full data flow and trust boundaries.

## Privacy and security

Moonglade has no telemetry, and its only network request is the update check: off until you turn on automatic checks or press **Check Now** in Settings → General, it asks GitHub's API for the latest release and sends nothing about your Mac or your sessions. It stores local session metadata—including project paths, process IDs, timestamps, terminal and app identifiers, and optional Orca handles—but not prompts or model responses. With the plan limits on, it also stores the last limit figures Claude Code reported. If you answer permission prompts from the notch, the command or file content being asked about is held in memory while the request is pending and is never stored. Read [PRIVACY.md](PRIVACY.md) before installing integrations and [SECURITY.md](SECURITY.md) before reporting a vulnerability.

Treat `moonglade debug` output as private because it includes session and project metadata:

```bash
/Applications/Moonglade.app/Contents/Resources/bin/moonglade debug
```

## Known limitations

- After you answer **Yes** to a Claude Code permission prompt in the terminal, its block stays in the notch until that command finishes, because Claude Code does not tell a waiting hook that it was approved. Answering the block in the meantime has no effect. **No** and Esc take it away at once.
- Claude Code's questions and plan approvals, and sessions without a terminal prompt such as `claude -p`, are not offered in the notch. The options can also differ from the terminal's: a suggestion Moonglade cannot describe exactly is left out, and a request too large to show whole can only be denied from the notch.
- The plan limits repeat what an agent on this Mac last said. What you use on another machine or in another app shows up with the next answer here, OpenCode and Pi report no limits, Antigravity's are not read, and two accounts of the same provider are not told apart. One Claude Code session open in two terminals can alternate between an old figure and a current one, each shown as new.
- The subagent count drops what it cannot confirm, so it can miss a subagent for a while: one already running when Moonglade was updated and, in Claude Code, one started by a background subagent or a working agent-team teammate, until its next tool call. Claude Code's built-in web-fetch subagent is never counted, because it reports its start and end only to hooks from managed settings. An agent-team teammate that has gone idle can still count until the lead's turn ends.
- If you interrupt a Claude Code turn that is waiting for a subagent, rather than running it in the background, that subagent can stay in the count. It leaves when a turn finishes normally, not when one is interrupted again or ends with an API error, or with Claude Code's idle notification, which is not sent while a background subagent runs or while Claude Code waits for a usage limit to reset.
- Codex rollout formats are not a stable public contract; unknown lines are ignored and the notify hook is the reliable turn-complete signal.
- Same-directory Codex sessions can be ambiguous when upstream events provide no PID or terminal identifier.
- Antigravity is tracked through its CLI, `agy`, only: the desktop app and the IDE read the same hooks file, and their conversations are ignored. An editor that runs the CLI itself, through `agy acp`, does get a row, and clicking it brings that editor forward. A session shows as idle until its first prompt, because the CLI has no conversation to report before then, and conversations hosted by its optional shared server (`agy server start`) are untested. One `agy` is one row, which follows the conversation on screen: an approval, a plan or a question waiting in another conversation of the same CLI is not shown, and `agy`'s own "need you" count is where to look for it. A question you leave open that way and come back to can show as running until you answer it.
- The published build is self-signed, not notarized, and has no Homebrew cask. Only the published build updates itself; a source build is updated by pulling and running `./scripts/install.sh` again.
- The behavioral runner is an executable because the minimal Command Line Tools environment used during early development did not ship XCTest or Swift Testing. Run it with `swift run moonglade-tests`; `--filter <substring>` runs only the tests whose names contain it.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md). New runtime behavior requires a failing behavioral test first. All pull requests must pass:

```bash
swift build
swift run moonglade-tests
node Tests/OpenCodePlugin/moonglade_test.mjs
./scripts/build-app.sh
```

Every pull request is then reviewed and scored before it merges, as [CONTRIBUTING.md](CONTRIBUTING.md#review-before-merge) describes.

## Support

Moonglade is free and open source, built in my spare time. If it saves you some tab-hunting, you can [buy me a coffee](https://buymeacoffee.com/ixjosemi) to keep it growing.

## Trademark notice

Moonglade is independent and is not affiliated with Anthropic, OpenAI, Google, SST, Ghostty, Apple, or tmux. Product names and marks identify compatible tools only. See [NOTICE](NOTICE).

## License

[MIT](LICENSE) © 2026 Josemi Hernandez

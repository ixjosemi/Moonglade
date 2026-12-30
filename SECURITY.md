# Security Policy

## Supported versions

Moonglade is currently pre-1.0. Security fixes are applied to the latest release and the default branch.

## Reporting a vulnerability

Please use GitHub's **Report a vulnerability** flow under the repository's Security tab. Do not open a public issue for suspected vulnerabilities or include secrets, private paths, session content, or proof-of-concept payloads in public discussions.

Include the affected version, macOS version, impact, reproduction steps, and any suggested mitigation. You should receive an acknowledgement within seven days. Please allow time for investigation and a coordinated fix before disclosure.

## Security model

- Moonglade runs as the current macOS user and has no privileged helper.
- Its only network client is the opt-in update check described under [Published builds](#published-builds); it has no network server, analytics, account system, or cloud storage.
- Opening a session only occurs after a user action. It brings forward an app that is already running, never launching one, and uses macOS Automation only to select a tab in Ghostty, cmux, iTerm2, or Terminal. Every script addresses its app by bundle identifier, and stops before sending it anything when it is not running.
- The app recorded in a session document is untrusted: it is used only when it has the shape of a bundle identifier, matches exactly one running app, counting those hidden from the Dock only when no other has it, and no ancestor of the agent names another. Terminal, tmux, Herdr, and Orca identifiers are validated or escaped before any command or script carries them.
- Finding the exact tab or pane in any app is off by default, and is the only use of Accessibility, a permission that would let Moonglade read and control every app. It acts only after a click on a session and only on that session's app, reads no text field or web page, and opens at most one element: one that carries a mark Moonglade has just written to the session's own terminal, or a tab, label, or window whose text is the session's title, whole or cut short. Titles come from agents and are untrusted: they never press what macOS describes as a button, a link, a checkbox, or a menu, and carry no control characters into a terminal. An app that draws a control as plain text is not told apart from one that draws a tab that way. A terminal is written to only when the kernel says that it is the terminal of the session's process, or of the tmux client that shows it, and it belongs to the user.
- Once Automation is granted, background reconciliation also sends Apple Events to Ghostty to enumerate terminal identifiers, titles, and working directories. It checks the permission without prompting, so only a user action makes macOS ask for it.
- The setup window only reads until the user presses **Connect**, which writes to the configuration of the picked agents through the same installer, checks and refusals as `moonglade install`. Looking for an agent's command never runs it. The practice session exists only in memory, with no process and no terminal behind it, and a click on it never reaches the code that focuses or kills one.
- Claude Code hooks, OpenCode plugins, Pi extensions, Antigravity hooks and its status line command, Codex rollout/notify integration, and Convoy run metadata supply local session metadata.
- Destructive terminal closure requires an identified Ghostty surface or a tmux pane on its captured server whose TTY still matches the session. Guessed Ghostty surfaces cannot authorize closure. Kill requires the kernel identity of the session's process, and refuses the background services that every Codex, OpenCode, or Antigravity window shares.
- Integration state is local metadata and is protected with user-only filesystem permissions.
- The plan limits are off by default and use no network, account or credential. Connecting Claude Code changes the status line command in `~/.claude/settings.json`, only when the user asks: their own command is kept inside, character for character, and runs with the permissions it already had. `moonglade claude-limits` treats the status line JSON it is given as untrusted: it is bounded to 1 MiB, only the limit figures and a digest of the session ID are kept from it, and they are written only to a private directory that exists while the setting is on.
- Answering Claude Code permission prompts from the notch is off by default. While it is on, the app listens on `~/.moonglade/permission.sock`, a Unix socket with mode `0600`, and both ends check that the other runs as the same user.
- An answer travels only on the connection that asked. No message decides a request by naming it; the only other message a client can send takes requests off the panel, which leaves the agent on its terminal prompt.
- The app sends back allow, deny, or the position of a suggestion. The hook builds the answer from the request Claude Code gave it, so the app cannot author or alter a permission rule.
- Every failure — no app, a malformed or oversized request, a timeout, a lost connection — ends without a decision. Moonglade never approves anything by itself.
- Hooks, plugins, and the permission socket are not a security boundary: another process running as the same user can modify local files, spoof state, or edit Claude Code's own settings to allow what it wants.

## Published builds

Apple Silicon releases are signed with a stable self-signed certificate. They are not Developer ID-signed or notarized, and the signature does not establish Apple's trust in the publisher. Its stable identity lets macOS preserve Automation and Accessibility grants across updates. Source builds use an ad-hoc signature by default.

The canonical installer is `https://moonglade.josemi.me/install`, served from the default branch through GitHub Pages. It downloads release assets over HTTPS, checks the archive's SHA-256 digest for corruption, then verifies the bundle against both `com.moonglade.app` and certificate fingerprint `b5938e7ec9cccdf6e3de22e047cc1b961a0fe1b1` before running the bundled installer. Release CI enforces the same requirement. The bundled CLI is signed explicitly with that identity, as `com.moonglade.cli`, before the app is sealed.

The checksum and archive share an origin; the checksum alone cannot authenticate a replacement. The certificate pin rejects ad-hoc builds and unexpected certificate changes, including assets replaced by an actor who can write releases but cannot change the Pages installer. It cannot protect against compromise of the signing key or the default branch/Pages delivery path. Fetching `install.sh` from the release itself also shares that release's trust boundary; use the canonical Pages URL.

The app updates itself through the same path. **Update and Restart** in Settings runs `Contents/Resources/install-remote.sh` from the installed, already-verified bundle rather than fetching an installer, so the same checksum and certificate pin gate the new bundle before its `install-app.sh` runs. The update check reads only the tag name from `api.github.com`; a forged answer can at most offer an update, never choose what gets installed. Source builds, whose ad-hoc signature does not match the pin, never offer one, and neither does a published copy running from anywhere but the path the installer replaces. Once `install-app.sh` has stopped the app, a failure reopens the installed bundle rather than leaving the user without it.

Releases stay draft until checks, signing, archive verification, and all asset uploads succeed. Published assets are not replaced by workflow reruns. The curl delivery path does not ask users to disable Gatekeeper or any other security control. Install only from a source you trust.

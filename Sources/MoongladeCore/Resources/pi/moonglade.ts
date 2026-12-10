// Moonglade-managed integration; reinstalls replace this file.
// Moonglade session-status extension for Pi (https://github.com/badlogic/pi-mono).
// Installed by `moonglade install` into ~/.pi/agent/extensions/. Every
// lifecycle event is persisted as a versioned state document under
// ~/.moonglade/state for the notch app to observe, through the state writer
// it shares with the OpenCode plugin. Needs Pi 0.80.4 or later, the first
// release that emits agent_settled.
import { chmod, mkdir, rename, unlink, writeFile } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { basename, join } from "node:path";
import { spawn } from "node:child_process";

const stateDirectory = join(
  process.env.MOONGLADE_HOME || join(homedir(), ".moonglade"),
  "state",
);
const sessions = new Map();

function sessionID(ctx) {
  return ctx?.sessionManager?.getSessionId?.() || `pid-${process.pid}`;
}

// BEGIN moonglade-shared: host-term-program
// Goatty draws its panes with Ghostty's engine, so they inherit
// TERM_PROGRAM=ghostty; the bundle id macOS exports to the app's children is
// what tells the two apart. The bundle id is inherited too — a tmux server
// started in Goatty hands it to clients attached from other terminals — so it
// names Goatty only beside Ghostty's TERM_PROGRAM or none.
function hostTermProgram() {
  const termProgram = process.env.TERM_PROGRAM || null;
  const ghosttyEngine = termProgram === null || termProgram.toLowerCase() === "ghostty";
  if (process.env.__CFBundleIdentifier === "xyz.goatty.mac" && ghosttyEngine) return "Goatty";
  return termProgram;
}
// END moonglade-shared: host-term-program

function createState(id, cwd) {
  const now = timestamp();
  const termProgram = hostTermProgram();
  return {
    schema_version: 1,
    tool: "pi",
    session_id: id,
    pid: process.pid,
    status: "working",
    attention_reason: null,
    cwd,
    started_at: now,
    updated_at: now,
    terminal: {
      term_program: termProgram,
      orca_terminal_handle: termProgram?.toLowerCase() === "orca"
        ? process.env.ORCA_TERMINAL_HANDLE || null
        : null,
      cmux_surface_id: process.env.CMUX_SURFACE_ID || null,
      herdr_pane_id: process.env.HERDR_PANE_ID || null,
      herdr_socket_path: process.env.HERDR_SOCKET_PATH || null,
      herdr_core_terminal_id: process.env.HC_TERMINAL_ID || null,
      herdr_core_socket_path: process.env.HC_TERMINAL_SOCKET || null,
      iterm_session_id: process.env.ITERM_SESSION_ID || null,
      tmux_pane: process.env.TMUX_PANE || null,
      tmux_socket_path: process.env.TMUX?.split(",")[0] || null,
      tty: null,
      window_title_hint: `${basename(cwd)} — pi`,
    },
  };
}

// BEGIN moonglade-shared: state-writer
// This block is byte-identical in opencode/moonglade.js and pi/moonglade.ts,
// and a test compares the two: change both together.
function timestamp() {
  return new Date().toISOString().replace(/\.\d{3}Z$/, "Z");
}

async function writeState(state) {
  const encodedSessionID = Buffer.from(state.session_id, "utf8");
  if (encodedSessionID.length > 128) throw new Error("Moonglade session ID exceeds 128 bytes");
  const safeID = encodedSessionID.toString("base64url");
  const destination = join(stateDirectory, `${state.tool}-${safeID}.json`);
  // Writes for one session can overlap: OpenCode does not serialize event
  // delivery, and a Pi steer's input can land mid-run. A temp name fixed per
  // session+pid let one call's rename consume another's temp file first,
  // failing the loser's rename with ENOENT and silently dropping that
  // status transition. A unique name per call removes the collision.
  const temporary = join(stateDirectory, `.${safeID}-${process.pid}-${randomUUID()}.tmp`);
  await mkdir(stateDirectory, { recursive: true, mode: 0o700 });
  await chmod(stateDirectory, 0o700);
  let writeError;
  try {
    await writeFile(temporary, `${JSON.stringify(state, null, 2)}\n`, { mode: 0o600 });
    await rename(temporary, destination);
  } catch (error) {
    writeError = error;
    throw error;
  } finally {
    if (writeError) {
      try {
        await unlink(temporary);
      } catch (cleanupError) {
        if (cleanupError.code !== "ENOENT") writeError.cleanupError = cleanupError;
      }
    }
  }
  // Spawn failures surface as asynchronous "error" events; without a
  // listener they would crash the host process. A missed notification is
  // harmless — the app also observes the state directory directly.
  const notifier = spawn("/usr/bin/notifyutil", ["-p", "com.moonglade.stateChanged"], {
    stdio: "ignore",
  });
  notifier.on("error", () => {});
  notifier.unref();
}
// END moonglade-shared: state-writer

async function transition(ctx, status, attentionReason) {
  const id = sessionID(ctx);
  const state = sessions.get(id) || createState(id, ctx?.cwd || process.cwd());
  state.status = status;
  state.attention_reason = attentionReason ?? null;
  state.updated_at = timestamp();
  sessions.set(id, state);
  await writeState(state);
}

let warnedOnce = false;

function guarded(handler) {
  return async (event, ctx) => {
    try {
      await handler(event, ctx);
    } catch (error) {
      if (!warnedOnce) {
        warnedOnce = true;
        console.error(`moonglade: state update failed: ${String(error)}`);
      }
    }
  };
}

export default function moonglade(pi) {
  // Pi emits session_start for startup, /new, /resume, /fork and /reload,
  // and every one of them leaves Pi waiting at the prompt.
  pi.on("session_start", guarded(async (_event, ctx) => transition(ctx, "idle")));
  pi.on("input", guarded(async (_event, ctx) => transition(ctx, "working")));
  pi.on("agent_start", guarded(async (_event, ctx) => transition(ctx, "working")));
  // agent_end can still be followed by an auto-retry, a compaction retry or
  // queued follow-ups; agent_settled fires once Pi will not continue alone.
  pi.on(
    "agent_settled",
    guarded(async (_event, ctx) => transition(ctx, "idle", "turn_complete")),
  );
  // session_before_switch can still be cancelled, so the session ends only
  // on the session_shutdown Pi emits once a switch or exit goes through.
  pi.on("session_shutdown", guarded(async (_event, ctx) => transition(ctx, "ended")));
}

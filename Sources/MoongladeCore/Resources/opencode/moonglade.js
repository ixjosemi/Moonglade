// Moonglade-managed integration; reinstalls replace this file.
import { access, chmod, mkdir, rename, unlink, writeFile } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { basename, join } from "node:path";
import { spawn } from "node:child_process";

// OpenCode 2 hosts this plugin in its shared background service, one
// instance per project location. Every instance sees every location's
// events, so each one tracks only the sessions of its own location.

const stateDirectory = join(
  process.env.MOONGLADE_HOME || join(homedir(), ".moonglade"),
  "state",
);
// Every per-session map is bounded: a long-lived service sees sessions
// abandoned far more often than deleted.
const trackedSessionLimit = 1_024;
const sessionLookupDeadlineMilliseconds = 1_000;
// Events that pause a turn on the user (red alert) and the events that
// resolve that pause. Permissions and forms (OpenCode 2's questions) share
// the same blocked-until-answered lifecycle.
const attentionAsks = new Set(["permission.asked", "form.created"]);
const attentionResolutions = new Set([
  "permission.replied",
  "form.replied",
  "form.cancelled",
]);
const pendingAskLimit = 64;
// Not an OpenCode event: queued for a root whose running subagents changed.
const subagentsChanged = "moonglade.subagents.changed";
const transitions = {
  "session.execution.started": ["working", null],
  "session.execution.succeeded": ["idle", null],
  "session.execution.failed": ["idle", null],
  "session.execution.interrupted": ["idle", null],
  "permission.asked": ["needs_attention", "permission"],
  "permission.replied": ["working", null],
  // A form blocks the turn exactly like a permission prompt, and Claude Code
  // already reports its questions as one — reuse the "permission" reason so
  // the state schema keeps a single "agent waits on an answer" value.
  "form.created": ["needs_attention", "permission"],
  "form.replied": ["working", null],
  "form.cancelled": ["working", null],
  "session.deleted": ["ended", null],
};

function isAttentionEvent(event) {
  return attentionAsks.has(event.type) || attentionResolutions.has(event.type);
}

function eventSessionID(event) {
  const sessionID = event.data?.sessionID ?? event.data?.form?.sessionID;
  return typeof sessionID === "string" && sessionID !== "" ? sessionID : undefined;
}

function askRequestKey(event) {
  const requestID = event.type === "form.created"
    ? event.data.form?.id
    : event.type === "permission.replied"
      ? event.data.requestID
      : event.data.id;
  return typeof requestID === "string" && requestID !== "" ? requestID : "unkeyed";
}

/// The name OpenCode gives a session once its first turn is summarized. It is
/// the only value that tells the app which terminal pane hosts this session,
/// so it is normalized here rather than anywhere downstream.
function sessionTitle(title) {
  return typeof title === "string" && title.trim() !== "" ? title.trim() : null;
}

/// Where a session runs: its location plus the subdirectory it was opened in.
function sessionDirectory(location, subpath) {
  const directory = location?.directory;
  if (typeof directory !== "string" || directory === "") return undefined;
  return typeof subpath === "string" && subpath !== "" ? join(directory, subpath) : directory;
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

function createState({ id, title, cwd }) {
  const now = timestamp();
  const termProgram = hostTermProgram();
  return {
    schema_version: 1,
    tool: "opencode",
    session_id: id,
    session_title: sessionTitle(title),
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
      window_title_hint: `${basename(cwd)} — opencode`,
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

/// Whether a session still has the document `writeState` gave it.
async function hasDocument(state) {
  const safeID = Buffer.from(state.session_id, "utf8").toString("base64url");
  return access(join(stateDirectory, `${state.tool}-${safeID}.json`)).then(() => true, () => false);
}

async function findSession(lookupSession, sessionID) {
  let timeout;
  try {
    const deadline = new Promise((resolve) => {
      timeout = setTimeout(() => resolve(undefined), sessionLookupDeadlineMilliseconds);
    });
    return await Promise.race([
      Promise.resolve().then(() => lookupSession(sessionID)),
      deadline,
    ]);
  } catch {
    // Every location's instance sees this session, so an unanswered lookup
    // cannot tell whose it is. Treat it as unknown; the next event retries.
    return undefined;
  } finally {
    clearTimeout(timeout);
  }
}

function changesState(event) {
  // session.renamed carries the session title; it moves no status but is
  // state all the same.
  return event.type === "session.created"
    || event.type === "session.renamed"
    || Object.hasOwn(transitions, event.type);
}

/// The retitle a pending work item carries, wherever coalescing put it.
function pendingRename(work) {
  return work.event.type === "session.renamed" ? work.event : work.renamedEvent;
}

function coalesceWork(work, event) {
  if (!work) {
    return { event, createdEvent: undefined, renamedEvent: undefined, resetSession: false };
  }
  // Every write takes the subagents as they are by then, so whatever is
  // already waiting delivers them.
  if (event.type === subagentsChanged) return work;
  if (work.event.type === "session.deleted" && event.type !== "session.created") {
    return work;
  }
  if (event.type === "session.deleted") {
    return {
      event,
      createdEvent: undefined,
      renamedEvent: undefined,
      resetSession: work.resetSession,
    };
  }
  if (event.type === "session.created") {
    return {
      event,
      createdEvent: undefined,
      renamedEvent: undefined,
      resetSession: work.resetSession || work.event.type === "session.deleted",
    };
  }
  // A retitle rides beside the status event instead of replacing it, so
  // neither the title nor the transition is lost to the other. Behind a
  // pending creation it takes the generic path instead, which keeps the
  // creation as createdEvent and applies the retitle after it.
  if (event.type === "session.renamed" && work.event.type !== "session.created") {
    return work.event.type === "session.renamed"
      ? { ...work, event }
      : { ...work, renamedEvent: event };
  }
  // An unanswered ask must survive coalescing so its needs_attention write
  // lands; the pending-ask ledger (mutated at intake, never here) already
  // reflects every ask and resolution the burst carried.
  if (attentionAsks.has(work.event.type) && !attentionResolutions.has(event.type)) {
    return work;
  }
  return {
    event,
    createdEvent: work.createdEvent
      || (work.event.type === "session.created" ? work.event : undefined),
    renamedEvent: pendingRename(work),
    resetSession: work.resetSession,
  };
}

/// Writes a session's entry at the back of a bounded map, evicting the entry
/// written longest ago once the map outgrows the limit.
function setBounded(map, sessionID, value) {
  map.delete(sessionID);
  map.set(sessionID, value);
  if (map.size > trackedSessionLimit) map.delete(map.keys().next().value);
}

/// Tracks the sessions of one OpenCode location and mirrors them into
/// Moonglade state documents. `lookupSession` resolves a session ID to the
/// server's session record; `reportError` receives failed state writes.
export function createSessionTracker({ directory, lookupSession, reportError }) {
  const sessions = new Map();
  // Child sessions (subagents, title generation) mapped to the root session
  // whose terminal they run in. Their prompts alert the root; every other
  // child event is dropped so phantom sessions never get state documents.
  const childRootSessionIDs = new Map();
  // Child sessions between their execution events, mapped to the same root.
  // Kept apart from the documents, which name them only while they run.
  const runningSubagentRoots = new Map();
  let countsSubagents = true;
  const updateQueues = new Map();
  // Sessions whose events are ignored until they are created again: deleted
  // ones ("ending", "ended") and ones another location owns ("foreign").
  const terminalSessions = new Map();
  // Outstanding prompts per root session, keyed by the asking session so a
  // dying subagent releases exactly its own prompts. Several subagents can
  // prompt concurrently; answering one must not silence the others, so the
  // root stays needs_attention until this ledger drains.
  const pendingAsksByRoot = new Map();

  function rootSessionID(sessionID) {
    return childRootSessionIDs.get(sessionID) ?? sessionID;
  }

  function recordPendingAsk(root, asker, key) {
    let asksBySession = pendingAsksByRoot.get(root);
    if (!asksBySession) {
      asksBySession = new Map();
      pendingAsksByRoot.set(root, asksBySession);
    }
    let keys = asksBySession.get(asker);
    if (!keys) {
      if (asksBySession.size >= pendingAskLimit) {
        asksBySession.delete(asksBySession.keys().next().value);
      }
      keys = new Set();
      asksBySession.set(asker, keys);
    }
    keys.add(key);
    if (keys.size > pendingAskLimit) keys.delete(keys.values().next().value);
  }

  function resolvePendingAsk(root, asker, key) {
    const asksBySession = pendingAsksByRoot.get(root);
    const keys = asksBySession?.get(asker);
    if (!keys) return;
    // A reply that no longer matches its recorded ask (schema drift, service
    // restart) still means the user answered something: retire the oldest.
    if (!keys.delete(key)) keys.delete(keys.values().next().value);
    if (keys.size === 0) asksBySession.delete(asker);
    if (asksBySession.size === 0) pendingAsksByRoot.delete(root);
  }

  function hasPendingAsks(root) {
    return pendingAsksByRoot.has(root);
  }

  function releasePendingAsks(asker) {
    const asksBySession = pendingAsksByRoot.get(rootSessionID(asker));
    if (!asksBySession) return;
    asksBySession.delete(asker);
    if (asksBySession.size === 0) pendingAsksByRoot.delete(rootSessionID(asker));
  }

  function migratePendingAsks(fromRoot, toRoot) {
    const stranded = pendingAsksByRoot.get(fromRoot);
    if (!stranded) return;
    pendingAsksByRoot.delete(fromRoot);
    for (const [asker, keys] of stranded) {
      for (const key of keys) recordPendingAsk(toRoot, asker, key);
    }
  }

  /// A session taken for a root turned out to be a child: what was filed under
  /// it belongs to its own root.
  function adoptChildren(fromRoot, toRoot) {
    for (const roots of [childRootSessionIDs, runningSubagentRoots]) {
      for (const [child, root] of roots) {
        if (root === fromRoot) roots.set(child, toRoot);
      }
    }
  }

  /// The IDs a root's document lists; undefined, which JSON leaves out, for none.
  function runningSubagents(root) {
    const running = [...runningSubagentRoots.keys()].filter(
      (child) => runningSubagentRoots.get(child) === root,
    );
    return running.length > 0 ? running : undefined;
  }

  /// Rewrites a root's document on the root's own queue, so the write can
  /// neither overtake a status event nor be overtaken by one.
  function publishSubagents(root) {
    return enqueueEvent(root, { type: subagentsChanged, data: { sessionID: root } });
  }

  async function startSubagent(sessionID, root) {
    // The limit `writeState` puts on a session's own ID.
    if (!countsSubagents || Buffer.byteLength(sessionID, "utf8") > 128) return;
    setBounded(runningSubagentRoots, sessionID, root);
    await publishSubagents(root);
  }

  async function endSubagent(sessionID) {
    const root = runningSubagentRoots.get(sessionID);
    if (!runningSubagentRoots.delete(sessionID)) return;
    await publishSubagents(root);
  }

  /// Takes every count back once no event will correct it again. The status
  /// stays: it is the last thing the session was seen doing.
  async function forgetSubagents() {
    countsSubagents = false;
    const roots = new Set(runningSubagentRoots.values());
    runningSubagentRoots.clear();
    await Promise.all([...roots].map(publishSubagents));
  }

  /// A child is at work from the start of an execution to its end, whatever
  /// the end. OpenCode reports one of each per busy period.
  async function trackSubagent(sessionID, root, event) {
    if (event.type === "session.execution.started") {
      await startSubagent(sessionID, root);
    } else if (event.type === "session.deleted" || transitions[event.type]?.[0] === "idle") {
      await endSubagent(sessionID);
    }
  }

  async function saveState(sessionID, state) {
    state.running_subagents = runningSubagents(sessionID);
    setBounded(sessions, sessionID, state);
    await writeState(state);
  }

  function rememberTerminalSession(sessionID, phase) {
    // Bound tombstones against hostile IDs in a long-lived service. FIFO
    // eviction means noise arriving after more than 1,024 later deletions can
    // be reclassified, while normal trailing bursts stay suppressed.
    setBounded(terminalSessions, sessionID, phase);
  }

  /// A failed lookup writes nothing, so the asks recorded for the session at
  /// intake would never be released. They are dropped once no queued event
  /// is left to retry the lookup.
  function releaseUnresolvedAsks(sessionID) {
    if (!updateQueues.get(sessionID)?.pending) pendingAsksByRoot.delete(sessionID);
  }

  function ignoreForeignSession(sessionID) {
    sessions.delete(sessionID);
    pendingAsksByRoot.delete(sessionID);
    rememberTerminalSession(sessionID, "foreign");
  }

  async function trackCreatedSession(sessionID, data) {
    if (data.location?.directory !== directory) {
      ignoreForeignSession(sessionID);
      return;
    }
    if (data.parentID) {
      setBounded(childRootSessionIDs, sessionID, rootSessionID(data.parentID));
      return;
    }
    const state = createState({
      id: sessionID,
      title: data.title,
      cwd: sessionDirectory(data.location, data.subpath),
    });
    await saveState(sessionID, state);
  }

  /// Rebuilds a session this instance never saw created: the service can load
  /// the plugin after the session began. Returns the state to update, or
  /// undefined when the event was settled elsewhere (child, foreign session).
  async function recoverUnknownSession(sessionID, event) {
    const info = await findSession(lookupSession, sessionID);
    const owner = info?.location?.directory;
    // Only the instance of the session's own location may write its document;
    // a failed lookup proves nothing, so it writes nothing until a retry.
    if (typeof owner !== "string") {
      releaseUnresolvedAsks(sessionID);
      return undefined;
    }
    if (owner !== directory) {
      ignoreForeignSession(sessionID);
      return undefined;
    }
    const parentID = info.parentID;
    const root = parentID && parentID !== sessionID ? rootSessionID(parentID) : sessionID;
    if (root === sessionID) {
      return createState({
        id: sessionID,
        title: info.title,
        cwd: sessionDirectory(info.location, info.subpath),
      });
    }
    if (event.type === "session.deleted") {
      rememberTerminalSession(sessionID, "ended");
      return undefined;
    }
    setBounded(childRootSessionIDs, sessionID, root);
    migratePendingAsks(sessionID, root);
    adoptChildren(sessionID, root);
    await trackSubagent(sessionID, root, event);
    if (isAttentionEvent(event)) {
      // Replay the prompt against the root, serialized on the root's own
      // queue. A root queue never awaits a child queue and self-mapping is
      // excluded above, so this await cannot deadlock.
      await enqueueEvent(root, event);
    }
    return undefined;
  }

  async function updateState(event) {
    const eventSession = eventSessionID(event);
    if (!eventSession) return;
    // A prompt raised inside a subagent blocks the user in the root session's
    // terminal, so its lifecycle is applied to the root's document.
    const sessionID = isAttentionEvent(event)
      ? rootSessionID(eventSession)
      : eventSession;
    const terminalPhase = terminalSessions.get(sessionID);
    if (event.type === "session.created") {
      terminalSessions.delete(sessionID);
    } else if (
      terminalPhase === "ended"
      || terminalPhase === "foreign"
      || (terminalPhase === "ending" && event.type !== "session.deleted")
    ) {
      return;
    }
    if (childRootSessionIDs.has(sessionID)) {
      const root = rootSessionID(sessionID);
      if (event.type === "session.deleted") {
        releasePendingAsks(sessionID);
        childRootSessionIDs.delete(sessionID);
        rememberTerminalSession(sessionID, "ended");
      }
      await trackSubagent(sessionID, root, event);
      return;
    }
    if (event.type === "session.created") {
      await trackCreatedSession(sessionID, event.data);
      return;
    }
    if (event.type === "session.deleted") {
      // Mark deletion before its asynchronous write so queued noise cannot
      // recreate the session. Keep "ending" on failure to allow deletion retry.
      rememberTerminalSession(sessionID, "ending");
      for (const [child, root] of runningSubagentRoots) {
        if (root === sessionID) runningSubagentRoots.delete(child);
      }
    }
    let state = sessions.get(sessionID);
    if (!state) {
      // A retitle is metadata about a session, not evidence that anyone is
      // running it: OpenCode emits it for archived sessions too. Fabricating a
      // document from one would put a row in the notch for nothing.
      // A subagent's root is no different: its own next event brings it back.
      if (event.type === "session.renamed" || event.type === subagentsChanged) return;
      state = await recoverUnknownSession(sessionID, event);
      if (!state) return;
    }
    const transition = transitions[event.type];
    const title = event.type === "session.renamed" ? sessionTitle(event.data.title) : null;
    const retitled = title !== null && title !== state.session_title;
    if (retitled) state.session_title = title;
    // While any permission or form is outstanding, only a resolution or
    // session deletion may end the wait. OpenCode can report the paused turn
    // as started or ended, and neither may hide the alert.
    const blockedByPendingAsks = state.status === "needs_attention"
      && hasPendingAsks(sessionID)
      && !attentionResolutions.has(event.type)
      && event.type !== "session.deleted";
    if (!transition || blockedByPendingAsks) {
      // A retitle carries no status of its own, so it still has to be persisted
      // when the event that delivered it moves nothing else. So does a change
      // of subagents, which is no activity of the session's own: it leaves the
      // time alone, and does not bring back a document the app has removed.
      if (retitled) state.updated_at = timestamp();
      const recounted = JSON.stringify(state.running_subagents)
        !== JSON.stringify(runningSubagents(sessionID));
      if (retitled || (recounted && await hasDocument(state))) await saveState(sessionID, state);
      return;
    }
    let [status, attentionReason] = transition;
    if (attentionResolutions.has(event.type) && hasPendingAsks(sessionID)) {
      // The answered prompt was not the last outstanding one; the session is
      // still blocked on the user.
      [status, attentionReason] = ["needs_attention", "permission"];
    }
    state.status = status;
    state.attention_reason = attentionReason;
    state.updated_at = timestamp();
    await saveState(sessionID, state);
    if (event.type === "session.deleted") {
      sessions.delete(sessionID);
      pendingAsksByRoot.delete(sessionID);
      rememberTerminalSession(sessionID, "ended");
    }
  }

  function reportUpdateError(error) {
    try {
      reportError(error);
    } catch {
      // Reporting must not reject an OpenCode event or block later updates.
    }
  }

  async function processWork(work) {
    const sessionID = eventSessionID(work.createdEvent || work.event);
    if (work.resetSession && sessionID) {
      sessions.delete(sessionID);
      childRootSessionIDs.delete(sessionID);
      await endSubagent(sessionID);
    }
    if (work.createdEvent) {
      await updateState(work.createdEvent);
    }
    if (work.renamedEvent) {
      await updateState(work.renamedEvent);
    }
    await updateState(work.event);
  }

  async function drainQueue(queue) {
    while (queue.pending) {
      const work = queue.pending;
      queue.pending = undefined;
      try {
        await processWork(work);
      } catch (error) {
        reportUpdateError(error);
      }
    }
  }

  function enqueueEvent(queueSessionID, event) {
    let queue = updateQueues.get(queueSessionID);
    if (queue) {
      // A burst shares this drain promise and only mutates one pending work
      // item, so neither promises nor event closures form an unbounded chain.
      queue.pending = coalesceWork(queue.pending, event);
    } else {
      queue = {
        pending: coalesceWork(undefined, event),
        promise: undefined,
      };
      updateQueues.set(queueSessionID, queue);
      queue.promise = drainQueue(queue).finally(() => {
        if (updateQueues.get(queueSessionID) === queue) {
          updateQueues.delete(queueSessionID);
        }
      });
    }
    return queue.promise;
  }

  /// Applies one OpenCode event. The returned promise settles once the state
  /// documents reflect it; it never rejects.
  function receive(event) {
    const sessionID = eventSessionID(event);
    // Streaming output and other events that move no state never reach a
    // queue, so they cost neither a session lookup nor a write.
    if (!sessionID || !changesState(event)) return Promise.resolve();

    let queueSessionID = sessionID;
    if (isAttentionEvent(event)) {
      // Record every ask and resolution before coalescing can collapse the
      // burst: three concurrent subagent prompts must keep the root red
      // until the third answer, even when their events share one queue drain.
      const root = rootSessionID(sessionID);
      if (!terminalSessions.has(root)) {
        if (attentionAsks.has(event.type)) {
          recordPendingAsk(root, sessionID, askRequestKey(event));
        } else {
          resolvePendingAsk(root, sessionID, askRequestKey(event));
        }
      }
      queueSessionID = root;
    }
    return enqueueEvent(queueSessionID, event);
  }

  return { receive, forgetSubagents };
}

async function consumeEvents(events, tracker, signal, reportError) {
  try {
    for await (const event of events) {
      // Not awaited: a stalled session lookup must not hold back the events
      // of every other session. Per-session queues keep each one ordered.
      void tracker.receive(event);
    }
    if (!signal.aborted) reportError(new Error("OpenCode event stream ended"));
  } catch (error) {
    if (!signal.aborted) reportError(error);
  }
  await tracker.forgetSubagents();
}

function reportToConsole(error) {
  console.error(`Moonglade state update failed: ${String(error)}`);
}

export default {
  id: "moonglade.opencode",
  setup(ctx, reportError = reportToConsole) {
    const controller = new AbortController();
    const tracker = createSessionTracker({
      directory: ctx.location.directory,
      lookupSession: (sessionID) => ctx.session.get({ sessionID }),
      reportError,
    });
    void consumeEvents(
      ctx.event.subscribe({ signal: controller.signal }),
      tracker,
      controller.signal,
      reportError,
    );
    // OpenCode waits for this before it puts another version in place.
    return () => {
      controller.abort();
      return tracker.forgetSubagents();
    };
  },
};

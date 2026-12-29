import assert from "node:assert/strict";
import {
  copyFile,
  mkdir,
  mkdtemp,
  readFile,
  readdir,
  rm,
  unlink,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { pathToFileURL } from "node:url";

const home = await mkdtemp(join(tmpdir(), "moonglade-opencode-"));
process.env.MOONGLADE_HOME = home;
process.env.TERM_PROGRAM = "ghostty";
process.env.ORCA_TERMINAL_HANDLE = "not-an-orca-terminal";

const piExtensionSource = new URL(
  "../../Sources/MoongladeCore/Resources/pi/moonglade.ts",
  import.meta.url,
);

// The Pi extension is a .ts file Pi loads itself. Node imports it only with
// type stripping, which Node 20 lacks, so it is imported as the plain module
// it is — the same way the Swift tests load it.
async function importPiExtension() {
  const moduleURL = join(home, "pi-moonglade.mjs");
  await copyFile(piExtensionSource, moduleURL);
  return import(pathToFileURL(moduleURL).href);
}

try {
  const pluginModule = await import(
    "../../Sources/MoongladeCore/Resources/opencode/moonglade.js"
  );
  const { createSessionTracker } = pluginModule;

  // OpenCode 2 never calls a V1 plugin: it loads only a default export that
  // carries an id and a setup(ctx) entry point.
  assert.equal(
    pluginModule.MoongladePlugin,
    undefined,
    "the V1 named plugin export must be gone",
  );
  assert.equal(pluginModule.default?.id, "moonglade.opencode", "V2 plugin id");
  assert.equal(typeof pluginModule.default?.setup, "function", "V2 plugin setup");

  const project = { directory: "/tmp/project" };
  const sessionInfo = (sessionID, extra = {}) => ({
    id: sessionID,
    projectID: "global",
    location: project,
    ...extra,
  });
  const created = (sessionID, extra = {}) => ({
    type: "session.created",
    data: { sessionID, projectID: "global", location: project, slug: sessionID, ...extra },
  });

  // setup(ctx) subscribes to the server event stream and stops on cleanup.
  const setupHome = "/tmp/setup-project";
  let releaseStream;
  let subscribedSignal;
  const setupCleanup = await pluginModule.default.setup({
    location: { directory: setupHome },
    session: { get: async ({ sessionID }) => sessionInfo(sessionID) },
    event: {
      subscribe: async function* ({ signal }) {
        subscribedSignal = signal;
        yield {
          type: "session.created",
          data: { sessionID: "setup-session", location: { directory: setupHome }, slug: "s" },
        };
        await new Promise((resolve) => { releaseStream = resolve; });
      },
    },
  });
  assert.equal(typeof setupCleanup, "function", "setup must return a cleanup function");
  const setupStatePath = join(
    home,
    "state",
    `opencode-${Buffer.from("setup-session").toString("base64url")}.json`,
  );
  let setupState;
  for (let attempt = 0; attempt < 50 && !setupState; attempt += 1) {
    try {
      setupState = JSON.parse(await readFile(setupStatePath, "utf8"));
    } catch {
      await delay(10);
    }
  }
  assert.equal(setupState?.status, "working", "a streamed session.created must write state");
  assert.equal(setupState.cwd, setupHome);
  setupCleanup();
  assert.equal(subscribedSignal?.aborted, true, "cleanup must abort the event subscription");
  releaseStream();

  // A stream the service closes on its own leaves the plugin deaf; say so.
  const streamFailures = [];
  pluginModule.default.setup({
    location: { directory: setupHome },
    session: { get: async ({ sessionID }) => sessionInfo(sessionID) },
    event: { subscribe: async function* () {} },
  }, (error) => streamFailures.push(String(error)));
  pluginModule.default.setup({
    location: { directory: setupHome },
    session: { get: async ({ sessionID }) => sessionInfo(sessionID) },
    event: { subscribe: async function* () { throw new Error("stream broke"); } },
  }, (error) => streamFailures.push(String(error)));
  await delay(20);
  assert.deepEqual(
    streamFailures.sort(),
    ["Error: OpenCode event stream ended", "Error: stream broke"],
    "an ended or failed event stream must be reported",
  );

  const childSessionIDs = new Set();
  const tracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => sessionInfo(
      sessionID,
      childSessionIDs.has(sessionID) ? { parentID: "root" } : {},
    ),
    reportError: (error) => { throw error; },
  });
  const event = (type, data) => tracker.receive({ type, data });
  const create = (sessionID, extra) => tracker.receive(created(sessionID, extra));
  const readState = async (sessionID) => JSON.parse(await readFile(
    join(home, "state", `opencode-${Buffer.from(sessionID).toString("base64url")}.json`),
    "utf8",
  ));
  const hasState = async (sessionID) => (await readdir(join(home, "state"))).includes(
    `opencode-${Buffer.from(sessionID).toString("base64url")}.json`,
  );
  // Documents keep whole seconds, so a write that wrongly moves a time shows
  // only once the clock has moved.
  const aMinuteLater = async (body) => {
    const RealDate = Date;
    globalThis.Date = class extends RealDate {
      constructor(...args) {
        super(...(args.length > 0 ? args : [RealDate.now() + 60_000]));
      }
    };
    try {
      await body();
    } finally {
      globalThis.Date = RealDate;
    }
  };
  // OpenCode can deliver a burst without awaiting previous plugin handlers.
  // The creation event must also be ordered ahead of its execution events;
  // streamed text describes output, not active generation, and must never
  // resurrect a turn after the authoritative end-of-execution signal.
  await Promise.all([
    create("regression"),
    event("session.execution.started", { sessionID: "regression" }),
    event("session.execution.succeeded", { sessionID: "regression" }),
    event("session.text.delta", { sessionID: "regression", delta: "OK" }),
  ]);

  const state = await readState("regression");
  assert.equal(state.status, "idle", "started -> succeeded -> text delta must remain idle");
  assert.equal(state.schema_version, 1);
  assert.equal(state.tool, "opencode");
  assert.equal(state.cwd, "/tmp/project");
  assert.equal(
    state.terminal.orca_terminal_handle,
    null,
    "a non-Orca OpenCode host must not persist an Orca handle",
  );

  for (const endType of ["session.execution.failed", "session.execution.interrupted"]) {
    const sessionID = `ended-by-${endType}`;
    await create(sessionID);
    await event("session.execution.started", { sessionID });
    await event(endType, { sessionID });
    assert.equal((await readState(sessionID)).status, "idle", `${endType} must end the turn`);
  }

  for (const [sessionID, idleType] of [
    ["permission-succeeded", "session.execution.succeeded"],
    ["permission-interrupted", "session.execution.interrupted"],
  ]) {
    await create(sessionID);
    await event("permission.asked", { sessionID, id: `${sessionID}-ask` });
    await event(idleType, { sessionID });

    const pendingState = await readState(sessionID);
    assert.equal(
      pendingState.status,
      "needs_attention",
      `${idleType} must not clear a pending permission`,
    );
    assert.equal(pendingState.attention_reason, "permission");

    await event("permission.replied", { sessionID, requestID: `${sessionID}-ask` });
    const repliedState = await readState(sessionID);
    assert.equal(repliedState.status, "working", "permission.replied must clear the alert");
    assert.equal(repliedState.attention_reason, null);

    await event(idleType, { sessionID });
    const idleState = await readState(sessionID);
    assert.equal(idleState.status, "idle", `${idleType} must apply after the permission reply`);
  }

  // OpenCode 2 asks the user questions through forms: form.created blocks
  // the turn until the user answers (form.replied) or dismisses it
  // (form.cancelled), and end-of-turn noise must not hide the alert.
  for (const [sessionID, resolutionType] of [
    ["form-replied", "form.replied"],
    ["form-cancelled", "form.cancelled"],
  ]) {
    await create(sessionID);
    await event("form.created", { form: { id: `${sessionID}-form`, sessionID, title: "Q" } });
    await event("session.execution.succeeded", { sessionID });

    const pendingState = await readState(sessionID);
    assert.equal(
      pendingState.status,
      "needs_attention",
      "end-of-turn noise must not clear a pending form",
    );
    assert.equal(pendingState.attention_reason, "permission");

    await event(resolutionType, { sessionID, id: `${sessionID}-form` });
    const resolvedState = await readState(sessionID);
    assert.equal(resolvedState.status, "working", `${resolutionType} must clear the alert`);
    assert.equal(resolvedState.attention_reason, null);

    await event("session.execution.succeeded", { sessionID });
    const idleState = await readState(sessionID);
    assert.equal(idleState.status, "idle", `the turn end must apply after ${resolutionType}`);
  }

  // Subagents run as child sessions, but their permission and form prompts
  // surface in the root session's terminal: the root must turn red and stay
  // red until every outstanding prompt is answered.
  await create("orchestrator");
  await create("worker-a", { parentID: "orchestrator" });
  await create("worker-b", { parentID: "orchestrator" });
  await event("permission.asked", { sessionID: "worker-a", id: "ask-a" });
  const childAskState = await readState("orchestrator");
  assert.equal(
    childAskState.status,
    "needs_attention",
    "a child session's permission prompt must alert the root session",
  );
  assert.equal(childAskState.attention_reason, "permission");

  await event("form.created", { form: { id: "ask-b", sessionID: "worker-b", title: "Q" } });
  await event("session.execution.started", { sessionID: "orchestrator" });
  await event("permission.replied", { sessionID: "worker-a", requestID: "ask-a" });
  const outstandingAskState = await readState("orchestrator");
  assert.equal(
    outstandingAskState.status,
    "needs_attention",
    "answering one prompt must not clear another child's pending prompt",
  );

  await event("form.replied", { sessionID: "worker-b", id: "ask-b" });
  const answeredAsksState = await readState("orchestrator");
  assert.equal(
    answeredAsksState.status,
    "working",
    "answering the last outstanding prompt must clear the alert",
  );
  assert.equal(answeredAsksState.attention_reason, null);

  assert.equal(await hasState("worker-a"), false, "child sessions never get documents");
  assert.equal(await hasState("worker-b"), false, "child sessions never get documents");

  await event("permission.asked", { sessionID: "worker-a", id: "ask-c" });
  await event("session.deleted", { sessionID: "worker-a" });
  await event("session.execution.succeeded", { sessionID: "orchestrator" });
  const abortedChildState = await readState("orchestrator");
  assert.equal(
    abortedChildState.status,
    "idle",
    "a deleted child must release its pending prompts",
  );

  // The shared OpenCode service can start this plugin after a session began,
  // so its session.created never arrives. A prompt from a child session the
  // plugin has never seen must be re-targeted at its root after the lookup.
  await create("root");
  childSessionIDs.add("restart-child");
  await event("permission.asked", { sessionID: "restart-child", id: "ask-r" });
  const recoveredAskState = await readState("root");
  assert.equal(
    recoveredAskState.status,
    "needs_attention",
    "a prompt from an unknown child must alert its root after the parent lookup",
  );
  await event("permission.replied", { sessionID: "restart-child", requestID: "ask-r" });
  const recoveredReplyState = await readState("root");
  assert.equal(
    recoveredReplyState.status,
    "working",
    "the recovered child's reply must clear the root alert",
  );

  // The root's document carries which of its subagents run, by session ID. A
  // child is at work between its execution events; the root's status, reason
  // and last activity are not its to change.
  const delegation = async (sessionID) => (await readState(sessionID)).running_subagents;
  await create("manager");
  await event("session.execution.started", { sessionID: "manager" });
  await create("worker", { parentID: "manager" });
  await create("tester", { parentID: "manager" });
  const beforeDelegation = await readState("manager");
  assert.equal("running_subagents" in beforeDelegation, false, "an idle child is not counted");

  await aMinuteLater(async () => {
    await event("session.execution.started", { sessionID: "worker" });
    await event("session.execution.started", { sessionID: "tester" });
    await event("session.execution.started", { sessionID: "tester" });
  });
  assert.deepEqual(await readState("manager"), {
    ...beforeDelegation,
    running_subagents: ["worker", "tester"],
  }, "each running child counts once and changes nothing else");

  for (const endType of [
    "session.execution.succeeded",
    "session.execution.failed",
    "session.execution.interrupted",
    "session.deleted",
  ]) {
    await event("session.execution.started", { sessionID: "worker" });
    assert.equal((await delegation("manager")).length, 2, "a resumed child counts again");
    await event(endType, { sessionID: "worker" });
    assert.deepEqual(await delegation("manager"), ["tester"], `${endType} must end the count`);
    await event(endType, { sessionID: "worker" });
    assert.deepEqual(await delegation("manager"), ["tester"], `a repeated ${endType} counts nothing`);
  }

  // The document has a size limit, so no ID may grow it without one.
  const oversized = "x".repeat(129);
  await create(oversized, { parentID: "manager" });
  await event("session.execution.started", { sessionID: oversized });
  assert.deepEqual(await delegation("manager"), ["tester"], "no session ID is this long");

  // A child in the background outlives the turn that started it.
  await event("session.execution.succeeded", { sessionID: "manager" });
  const waitingManager = await readState("manager");
  assert.equal(waitingManager.status, "idle", "a running child must not keep the root working");
  assert.deepEqual(waitingManager.running_subagents, ["tester"]);
  await event("session.execution.succeeded", { sessionID: "tester" });
  const quietManager = await readState("manager");
  assert.equal(quietManager.status, "idle", "nor may its end move the status");
  assert.equal("running_subagents" in quietManager, false, "no subagent, no field");

  // A blocked root stays blocked while its children come and go.
  await create("asker", { parentID: "manager" });
  await event("session.execution.started", { sessionID: "asker" });
  await event("permission.asked", { sessionID: "asker", id: "ask-count" });
  await create("bystander", { parentID: "manager" });
  await event("session.execution.started", { sessionID: "bystander" });
  const blockedManager = await readState("manager");
  assert.equal(blockedManager.status, "needs_attention", "a start must not answer the prompt");
  assert.deepEqual(blockedManager.running_subagents, ["asker", "bystander"]);
  await event("permission.replied", { sessionID: "asker", requestID: "ask-count" });

  // A subagent of a subagent runs in the same terminal, so it counts there.
  await create("nested", { parentID: "asker" });
  await event("session.execution.started", { sessionID: "nested" });
  assert.deepEqual(await delegation("manager"), ["asker", "bystander", "nested"]);
  assert.equal(await hasState("asker"), false, "counting must not give a child a document");
  await event("session.deleted", { sessionID: "manager" });
  const deletedManager = await readState("manager");
  assert.equal(deletedManager.status, "ended");
  assert.equal("running_subagents" in deletedManager, false, "a deleted root runs nothing");

  // The app removes the document of a session whose window closed. A child
  // that goes on in the service must not put the row back; the root's own next
  // event does.
  await create("closed-manager");
  await create("survivor", { parentID: "closed-manager" });
  await event("session.execution.started", { sessionID: "survivor" });
  await unlink(join(
    home,
    "state",
    `opencode-${Buffer.from("closed-manager").toString("base64url")}.json`,
  ));
  await event("session.execution.succeeded", { sessionID: "survivor" });
  assert.equal(await hasState("closed-manager"), false, "a child's end must not restore its root");
  await event("session.execution.started", { sessionID: "survivor" });
  assert.equal(await hasState("closed-manager"), false, "nor may its start");
  await event("session.execution.started", { sessionID: "closed-manager" });
  assert.deepEqual(await delegation("closed-manager"), ["survivor"], "the root returns with its count");

  // Children report beside the root's own events, in one burst.
  await create("burst-manager");
  const burstWorkers = Array.from({ length: 8 }, (_, index) => `burst-worker-${index}`);
  await Promise.all([
    ...burstWorkers.flatMap((sessionID) => [
      create(sessionID, { parentID: "burst-manager" }),
      event("session.execution.started", { sessionID }),
    ]),
    event("session.execution.started", { sessionID: "burst-manager" }),
    event("session.execution.succeeded", { sessionID: "burst-worker-7" }),
    event("session.execution.succeeded", { sessionID: "burst-manager" }),
  ]);
  const burstManager = await readState("burst-manager");
  assert.equal(burstManager.status, "idle", "a count must not swallow the turn end");
  assert.deepEqual(
    [...burstManager.running_subagents].sort(),
    burstWorkers.slice(0, 7),
    "every start and the one end must reach the document",
  );

  // After a service restart the plugin knows nobody. Whatever the server
  // resumes is looked up, in whatever order it reports itself.
  const parents = {
    "resumed-child": "resumed-root",
    "resumed-grandchild": "resumed-child",
    "lone-child": "silent-root",
  };
  const restartedTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => sessionInfo(sessionID, { parentID: parents[sessionID] }),
    reportError: (error) => { throw error; },
  });
  const resumed = (type, sessionID) => restartedTracker.receive({ type, data: { sessionID } });
  await resumed("session.execution.started", "resumed-grandchild");
  assert.equal(await hasState("resumed-child"), false);
  assert.equal(await hasState("resumed-root"), false, "a child does not make its root a session");
  await resumed("session.execution.started", "lone-child");
  assert.equal(await hasState("silent-root"), false, "not even a direct child of a root nobody reported");
  await resumed("session.execution.started", "resumed-root");
  await resumed("session.execution.started", "resumed-child");
  assert.deepEqual(
    [...await delegation("resumed-root")].sort(),
    ["resumed-child", "resumed-grandchild"],
    "a grandchild seen before its parent must still reach the root",
  );
  await resumed("session.execution.succeeded", "resumed-grandchild");
  assert.deepEqual(await delegation("resumed-root"), ["resumed-child"]);

  // Once the plugin stops listening — the stream broke, or the service swaps
  // the plugin for a new version — nothing will correct the count again.
  for (const stop of ["cleanup", "stream end"]) {
    const directory = `/tmp/stopped by ${stop}`;
    const rootID = `root stopped by ${stop}`;
    let endStream;
    const cleanup = pluginModule.default.setup({
      location: { directory },
      session: { get: async ({ sessionID }) => sessionInfo(sessionID) },
      event: {
        subscribe: async function* () {
          yield { type: "session.created", data: { sessionID: rootID, location: { directory } } };
          yield {
            type: "session.created",
            data: { sessionID: `${stop} child`, parentID: rootID, location: { directory } },
          };
          yield { type: "session.execution.started", data: { sessionID: `${stop} child` } };
          await new Promise((resolve) => { endStream = resolve; });
        },
      },
    }, () => {});
    const countReaches = async (expected) => {
      for (let attempt = 0; attempt < 100; attempt += 1) {
        const count = await delegation(rootID).then((ids) => ids?.length ?? 0, () => -1);
        if (count === expected) return true;
        await delay(10);
      }
      return false;
    };
    assert.equal(await countReaches(1), true, "the child counts while the plugin listens");
    if (stop === "cleanup") await cleanup();
    else endStream();
    assert.equal(await countReaches(0), true, `${stop} must take the count away`);
    assert.equal((await readState(rootID)).status, "working", "and leave the status alone");
    endStream();
  }
  // An event already on its way when the plugin stops must not count again.
  const stoppedTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => sessionInfo(sessionID),
    reportError: (error) => { throw error; },
  });
  await stoppedTracker.receive(created("stopped-root"));
  await stoppedTracker.receive(created("late-child", { parentID: "stopped-root" }));
  await stoppedTracker.forgetSubagents();
  await stoppedTracker.receive({
    type: "session.execution.started",
    data: { sessionID: "late-child" },
  });
  assert.equal(await delegation("stopped-root"), undefined, "a stopped plugin counts nothing");

  // An unknown root session is rebuilt from the server's session record:
  // its title and working directory come from the lookup, not guesses.
  const lateTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => sessionInfo(sessionID, {
      title: "Sesión ya empezada",
      subpath: "packages/app",
    }),
    reportError: (error) => { throw error; },
  });
  await lateTracker.receive({
    type: "session.execution.started",
    data: { sessionID: "late-root" },
  });
  const lateState = await readState("late-root");
  assert.equal(lateState.status, "working", "an unknown root's turn start must write state");
  assert.equal(lateState.session_title, "Sesión ya empezada");
  assert.equal(lateState.cwd, "/tmp/project/packages/app");

  // OpenCode names a session once its first turn is summarized. That title is
  // the only signal that identifies which terminal pane hosts the session, so
  // it has to reach the state document — the app must never have to guess it
  // back from a tab title it shares with unrelated panes.
  await create("titled", { title: "Implementar tarea 769" });
  const createdTitleState = await readState("titled");
  assert.equal(
    createdTitleState.session_title,
    "Implementar tarea 769",
    "session.created must persist the session title",
  );

  await event("session.renamed", { sessionID: "titled", title: "Revisar matriz de pruebas" });
  const retitledState = await readState("titled");
  assert.equal(
    retitledState.session_title,
    "Revisar matriz de pruebas",
    "session.renamed must persist a retitle",
  );
  assert.equal(retitledState.status, "working", "a retitle must not move the session status");

  // A retitle arriving while the turn is blocked must reach the document
  // without answering the prompt on the user's behalf.
  await event("permission.asked", { sessionID: "titled", id: "ask-titled" });
  await event("session.renamed", { sessionID: "titled", title: "Título durante el permiso" });
  const blockedRetitleState = await readState("titled");
  assert.equal(
    blockedRetitleState.session_title,
    "Título durante el permiso",
    "a retitle must land while a permission is outstanding",
  );
  assert.equal(
    blockedRetitleState.status,
    "needs_attention",
    "a retitle must not clear a pending permission",
  );
  await event("permission.replied", { sessionID: "titled", requestID: "ask-titled" });

  // Subagents are titled too. Their titles belong to no terminal pane, so a
  // child retitle must not fabricate a state document.
  await create("titled-child", { parentID: "titled" });
  await event("session.renamed", { sessionID: "titled-child", title: "Subagente" });
  assert.equal(
    await hasState("titled-child"),
    false,
    "a child session retitle must not create a state document",
  );

  // A retitle is metadata, not evidence anyone is running the session.
  await event("session.renamed", { sessionID: "archived-unknown", title: "Archivada" });
  assert.equal(
    await hasState("archived-unknown"),
    false,
    "a retitle of an untracked session must not create a state document",
  );

  // A retitle that lands in one burst with a status event, behind a write
  // still in flight, must keep both: the title names the session's pane and
  // the status is what its row shows.
  await Promise.all([
    create("burst-created"),
    event("session.renamed", { sessionID: "burst-created", title: "Arreglar el parser" }),
    event("session.execution.started", { sessionID: "burst-created" }),
  ]);
  const createdBurstState = await readState("burst-created");
  assert.equal(createdBurstState.status, "working", "a coalesced retitle must not drop the turn start");
  assert.equal(
    createdBurstState.session_title,
    "Arreglar el parser",
    "a turn start must not drop a retitle coalesced before it",
  );

  await create("burst-asked");
  await Promise.all([
    event("session.execution.started", { sessionID: "burst-asked" }),
    event("permission.asked", { sessionID: "burst-asked", id: "burst-ask" }),
    event("session.renamed", { sessionID: "burst-asked", title: "Título tras la pregunta" }),
  ]);
  const askedBurstState = await readState("burst-asked");
  assert.equal(askedBurstState.status, "needs_attention", "a coalesced retitle must not drop an ask");
  assert.equal(
    askedBurstState.session_title,
    "Título tras la pregunta",
    "a pending ask must not drop a retitle coalesced behind it",
  );
  await event("permission.replied", { sessionID: "burst-asked", requestID: "burst-ask" });

  await create("burst-restarted");
  await event("session.execution.succeeded", { sessionID: "burst-restarted" });
  await Promise.all([
    event("session.execution.succeeded", { sessionID: "burst-restarted" }),
    event("session.execution.started", { sessionID: "burst-restarted" }),
    event("session.renamed", { sessionID: "burst-restarted", title: "Nuevo título" }),
  ]);
  const restartedBurstState = await readState("burst-restarted");
  assert.equal(
    restartedBurstState.status,
    "working",
    "a retitle coalesced behind a turn start must not leave the session idle",
  );
  assert.equal(restartedBurstState.session_title, "Nuevo título");

  await event("permission.asked", { sessionID: "burst-restarted", id: "burst-reply" });
  await Promise.all([
    event("session.execution.started", { sessionID: "burst-restarted" }),
    event("permission.replied", { sessionID: "burst-restarted", requestID: "burst-reply" }),
    event("session.renamed", { sessionID: "burst-restarted", title: "Tercero" }),
  ]);
  const repliedBurstState = await readState("burst-restarted");
  assert.equal(
    repliedBurstState.status,
    "working",
    "a retitle coalesced behind an answer must not keep the session blocked",
  );
  assert.equal(repliedBurstState.attention_reason, null);
  assert.equal(repliedBurstState.session_title, "Tercero");

  await Promise.all([
    event("session.execution.started", { sessionID: "burst-restarted" }),
    event("session.renamed", { sessionID: "burst-restarted", title: "Uno" }),
    event("session.execution.succeeded", { sessionID: "burst-restarted" }),
    event("session.renamed", { sessionID: "burst-restarted", title: "Dos" }),
  ]);
  const latestTitleState = await readState("burst-restarted");
  assert.equal(latestTitleState.status, "idle");
  assert.equal(latestTitleState.session_title, "Dos", "the latest coalesced retitle must win");

  // A retitle coalesced behind a pending creation names the created session,
  // so it must land after the creation rather than ahead of it on a session
  // not tracked yet. Both bursts hold the creation behind another write.
  await create("burst-recreated");
  await Promise.all([
    event("session.deleted", { sessionID: "burst-recreated" }),
    create("burst-recreated"),
    event("session.renamed", { sessionID: "burst-recreated", title: "Recreada" }),
  ]);
  const recreatedBurstState = await readState("burst-recreated");
  assert.equal(recreatedBurstState.status, "working");
  assert.equal(
    recreatedBurstState.session_title,
    "Recreada",
    "a retitle coalesced behind a re-creation must survive it",
  );

  await Promise.all([
    event("session.execution.started", { sessionID: "burst-late-created" }),
    create("burst-late-created"),
    event("session.renamed", { sessionID: "burst-late-created", title: "Creada tarde" }),
  ]);
  const lateCreatedBurstState = await readState("burst-late-created");
  assert.equal(lateCreatedBurstState.status, "working");
  assert.equal(
    lateCreatedBurstState.session_title,
    "Creada tarde",
    "a retitle coalesced behind a creation must survive it",
  );

  // Streaming output moves no state, so it must cost neither a session lookup
  // nor a write: an instance loaded mid-turn would otherwise look the session
  // up again for every delta.
  let noiseLookups = 0;
  const noiseTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => {
      noiseLookups += 1;
      return sessionInfo(sessionID);
    },
    reportError: (error) => { throw error; },
  });
  for (let index = 0; index < 20; index += 1) {
    await noiseTracker.receive({
      type: "session.text.delta",
      data: { sessionID: "noisy-mid-turn", delta: "x" },
    });
  }
  assert.equal(noiseLookups, 0, "events that move no state must not look the session up");
  assert.equal(await hasState("noisy-mid-turn"), false, "events that move no state write nothing");
  await noiseTracker.receive({
    type: "session.execution.succeeded",
    data: { sessionID: "noisy-mid-turn" },
  });
  assert.equal(noiseLookups, 1, "the first state event recovers the session once");
  assert.equal((await readState("noisy-mid-turn")).status, "idle");

  // OpenCode 2 runs one plugin instance per project location inside a shared
  // service, and every instance sees every location's events. Only the
  // instance for the session's own location may write its document.
  let foreignLookups = 0;
  const foreignTracker = createSessionTracker({
    directory: "/tmp/other-project",
    lookupSession: async (sessionID) => {
      foreignLookups += 1;
      return sessionInfo(sessionID);
    },
    reportError: (error) => { throw error; },
  });
  await foreignTracker.receive(created("foreign-created"));
  await foreignTracker.receive({
    type: "session.execution.started",
    data: { sessionID: "foreign-created" },
  });
  assert.equal(
    await hasState("foreign-created"),
    false,
    "another location's session must not get a document from this instance",
  );
  for (const type of ["session.execution.started", "permission.asked", "session.execution.succeeded"]) {
    await foreignTracker.receive({ type, data: { sessionID: "foreign-unknown", id: "x" } });
  }
  assert.equal(await hasState("foreign-unknown"), false);
  assert.equal(foreignLookups, 1, "a session found foreign must not be looked up again");

  // A foreign subagent is ignored outright, never mapped to a root here.
  await foreignTracker.receive(created("foreign-child", { parentID: "foreign-parent" }));
  await foreignTracker.receive({
    type: "permission.asked",
    data: { sessionID: "foreign-child", id: "fc" },
  });
  assert.equal(await hasState("foreign-parent"), false);
  assert.equal(foreignLookups, 1, "a foreign child must not trigger a lookup");

  // A prompt from an unknown child whose lookup reports another location.
  const childLookupTracker = createSessionTracker({
    directory: "/tmp/other-project",
    lookupSession: async (sessionID) => sessionInfo(sessionID, { parentID: "foreign-root" }),
    reportError: (error) => { throw error; },
  });
  await childLookupTracker.receive({
    type: "permission.asked",
    data: { sessionID: "foreign-unknown-child", id: "fuc" },
  });
  assert.equal(await hasState("foreign-root"), false);
  assert.equal(await hasState("foreign-unknown-child"), false);

  // When the lookup fails, no instance can prove ownership, so none writes;
  // once it answers, only the owner does.
  let lookupWorks = false;
  const flakyLookup = async (sessionID) => {
    if (!lookupWorks) throw new Error("service busy");
    return sessionInfo(sessionID, { title: "Recuperada" });
  };
  const ownerTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: flakyLookup,
    reportError: (error) => { throw error; },
  });
  const bystanderTracker = createSessionTracker({
    directory: "/tmp/other-project",
    lookupSession: flakyLookup,
    reportError: (error) => { throw error; },
  });
  const unowned = { type: "session.execution.started", data: { sessionID: "flaky-lookup" } };
  await Promise.all([ownerTracker.receive(unowned), bystanderTracker.receive(unowned)]);
  assert.equal(await hasState("flaky-lookup"), false, "a failed lookup must write nothing");
  lookupWorks = true;
  await bystanderTracker.receive(unowned);
  assert.equal(await hasState("flaky-lookup"), false, "the bystander must never write");
  await ownerTracker.receive(unowned);
  const recoveredState = await readState("flaky-lookup");
  assert.equal(recoveredState.status, "working", "the owner must write once the lookup answers");
  assert.equal(recoveredState.cwd, "/tmp/project");

  // A prompt whose session cannot be resolved writes nothing, so its ledger
  // entry must not outlive the failed lookup: the session's next prompt and
  // answer behave as if the unseen one never happened.
  let askLookupWorks = false;
  const unresolvedAskTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => {
      if (!askLookupWorks) throw new Error("service busy");
      return sessionInfo(sessionID);
    },
    reportError: (error) => { throw error; },
  });
  const unresolvedAsk = (type, data) => unresolvedAskTracker.receive({
    type,
    data: { sessionID: "unresolved-ask", ...data },
  });
  await unresolvedAsk("permission.asked", { id: "unseen" });
  assert.equal(await hasState("unresolved-ask"), false, "an unresolved prompt writes nothing");
  askLookupWorks = true;
  await unresolvedAsk("permission.asked", { id: "seen" });
  assert.equal((await readState("unresolved-ask")).status, "needs_attention");
  await unresolvedAsk("permission.replied", { requestID: "seen" });
  assert.equal(
    (await readState("unresolved-ask")).status,
    "working",
    "a prompt whose lookup failed must not keep the session blocked",
  );

  // The running children are bounded too: a document has to hold their list.
  const crowdedTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => sessionInfo(sessionID, { parentID: "crowded-root" }),
    reportError: (error) => { throw error; },
  });
  await crowdedTracker.receive(created("crowded-root"));
  await Promise.all(Array.from({ length: 1_030 }, (_, index) => crowdedTracker.receive({
    type: "session.execution.started",
    data: { sessionID: `crowd-${index}` },
  })));
  assert.equal((await delegation("crowded-root")).length, 1_024, "the running children are bounded");

  // A long-lived service sees sessions abandoned rather than deleted, so the
  // per-session maps are bounded like the tombstones. An evicted session is
  // rebuilt from a lookup on its next event.
  let boundedLookups = 0;
  const boundedTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => {
      boundedLookups += 1;
      return sessionInfo(
        sessionID,
        sessionID.startsWith("bounded-child-") ? { parentID: "bounded-root" } : {},
      );
    },
    reportError: (error) => { throw error; },
  });
  await boundedTracker.receive(created("bounded-root"));
  for (let index = 0; index <= 1_024; index += 1) {
    await boundedTracker.receive(created(`bounded-child-${index}`, { parentID: "bounded-root" }));
  }
  assert.equal(boundedLookups, 0);
  await boundedTracker.receive({
    type: "permission.asked",
    data: { sessionID: "bounded-child-0", id: "bounded-ask" },
  });
  assert.equal(boundedLookups, 1, "the oldest child mapping must be evicted past the cap");
  assert.equal(
    (await readState("bounded-root")).status,
    "needs_attention",
    "an evicted child's prompt must still alert its root",
  );

  for (let index = 0; index <= 1_024; index += 1) {
    await boundedTracker.receive(created(`bounded-root-${index}`));
  }
  await boundedTracker.receive({
    type: "session.execution.succeeded",
    data: { sessionID: "bounded-root-0" },
  });
  assert.equal(boundedLookups, 2, "the oldest session state must be evicted past the cap");
  assert.equal(
    (await readState("bounded-root-0")).status,
    "idle",
    "an evicted session must be rebuilt for its next event",
  );

  await create("permission-deleted");
  await event("permission.asked", { sessionID: "permission-deleted" });
  await event("session.deleted", { sessionID: "permission-deleted" });
  const deletedState = await readState("permission-deleted");
  assert.equal(deletedState.status, "ended", "session deletion must end a pending permission");
  assert.equal(deletedState.attention_reason, null);

  const tombstonedSessionID = "deleted-with-trailing-status";
  await create(tombstonedSessionID);
  await Promise.all([
    event("session.deleted", { sessionID: tombstonedSessionID }),
    event("session.execution.started", { sessionID: tombstonedSessionID }),
  ]);
  const tombstonedState = await readState(tombstonedSessionID);
  assert.equal(
    tombstonedState.status,
    "ended",
    "an execution event queued behind deletion must not resurrect the session",
  );

  await event("permission.asked", { sessionID: tombstonedSessionID });
  await event("session.execution.succeeded", { sessionID: tombstonedSessionID });
  const ignoredNoiseState = await readState(tombstonedSessionID);
  assert.equal(
    ignoredNoiseState.status,
    "ended",
    "later non-created events must remain ignored after deletion",
  );

  await create(tombstonedSessionID, { subpath: "reused" });
  const reusedState = await readState(tombstonedSessionID);
  assert.equal(reusedState.status, "working", "explicit creation must permit session ID reuse");
  assert.equal(reusedState.cwd, "/tmp/project/reused");

  const failedEndSessionID = "failed-end-retry";
  const failedEndDestination = join(
    home,
    "state",
    `opencode-${Buffer.from(failedEndSessionID).toString("base64url")}.json`,
  );
  const failedEndWrites = [];
  const failedEndTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => sessionInfo(sessionID),
    reportError: (error) => { failedEndWrites.push(String(error)); },
  });
  const failedEndEvent = (type, data) => failedEndTracker.receive({ type, data });
  await failedEndTracker.receive(created(failedEndSessionID));
  await rm(failedEndDestination);
  await mkdir(failedEndDestination);
  await Promise.all([
    failedEndEvent("session.deleted", { sessionID: failedEndSessionID }),
    failedEndEvent("session.execution.started", { sessionID: failedEndSessionID }),
  ]);
  assert.equal(
    failedEndWrites.length,
    1,
    "noise after a failed end write must be suppressed rather than attempted",
  );
  await rm(failedEndDestination, { recursive: true });
  await failedEndEvent("session.deleted", { sessionID: failedEndSessionID });
  const retriedEndState = await readState(failedEndSessionID);
  assert.equal(retriedEndState.status, "ended", "session deletion must retry a failed end write");

  await create("reclassified-root");
  await event("session.deleted", { sessionID: "reclassified-root" });
  childSessionIDs.add("reclassified-root");
  await event("permission.asked", { sessionID: "reclassified-root" });
  const reclassifiedRootState = await readState("reclassified-root");
  assert.equal(
    reclassifiedRootState.status,
    "ended",
    "a deleted root ID reused by a child must not retain root registry state",
  );

  await create("reclassified-child", { parentID: "root" });
  await event("session.deleted", { sessionID: "reclassified-child" });
  await create("reclassified-child");
  const reclassifiedChildState = await readState("reclassified-child");
  assert.equal(
    reclassifiedChildState.status,
    "working",
    "a deleted child ID must be reusable by a root session",
  );

  const runStalledBurst = async (sessionID, events) => {
    let releaseLookup;
    const stalledLookup = new Promise((resolve) => { releaseLookup = resolve; });
    let lookupCount = 0;
    const stalledTracker = createSessionTracker({
      directory: "/tmp/project",
      lookupSession: async (id) => {
        lookupCount += 1;
        if (lookupCount === 1) return stalledLookup;
        return sessionInfo(id);
      },
      reportError: () => {},
    });
    // Expire only the stalled lookup's deadline at once; later lookups get
    // their real deadline so a prompt answer can still prove ownership.
    const originalSetTimeout = globalThis.setTimeout;
    let expiredDeadlines = 0;
    globalThis.setTimeout = (callback, milliseconds, ...arguments_) => {
      if (expiredDeadlines > 0) return originalSetTimeout(callback, milliseconds, ...arguments_);
      expiredDeadlines += 1;
      queueMicrotask(() => callback(...arguments_));
      return undefined;
    };
    const stalledHandlers = events.map(({ type, data }) => (
      stalledTracker.receive({ type, data: { sessionID, ...data } })
    ));
    let handlersCompleted;
    try {
      handlersCompleted = await Promise.race([
        Promise.all(stalledHandlers).then(() => true),
        delay(250).then(() => false),
      ]);
    } finally {
      globalThis.setTimeout = originalSetTimeout;
      releaseLookup(sessionInfo(sessionID));
      await Promise.all(stalledHandlers);
    }
    return { handlersCompleted, lookupCount };
  };

  // Only state events reach a session's queue, so the burst is built from them.
  const turnStart = { type: "session.execution.started", data: {} };
  const turnEnd = { type: "session.execution.succeeded", data: {} };
  const stalledBurst = await runStalledBurst("stalled-burst", [
    turnStart,
    ...Array.from({ length: 32 }, () => turnStart),
    turnEnd,
  ]);
  assert.equal(
    stalledBurst.handlersCompleted,
    true,
    "a stalled lookup must not leave same-session event handlers stuck",
  );
  assert.equal(
    stalledBurst.lookupCount,
    2,
    "a burst must retain only one active update plus the latest pending update",
  );
  const stalledState = await readState("stalled-burst");
  assert.equal(stalledState.status, "idle", "the latest coalesced update must be applied");

  for (const [sessionID, ask, resolution, label] of [
    [
      "stalled-permission",
      { type: "permission.asked", data: { id: "p" } },
      { type: "permission.replied", data: { requestID: "p" } },
      "permission",
    ],
    [
      "stalled-form",
      { type: "form.created", data: { form: { id: "f", sessionID: "stalled-form" } } },
      { type: "form.replied", data: { id: "f" } },
      "form",
    ],
  ]) {
    const unanswered = await runStalledBurst(`${sessionID}-asked`, [
      turnStart,
      ask.type === "form.created"
        ? { type: ask.type, data: { form: { ...ask.data.form, sessionID: `${sessionID}-asked` } } }
        : ask,
      turnEnd,
    ]);
    assert.equal(unanswered.handlersCompleted, true);
    assert.equal(unanswered.lookupCount, 2);
    assert.equal(
      (await readState(`${sessionID}-asked`)).status,
      "needs_attention",
      `coalescing must not replace an unanswered ${label} with turn-end noise`,
    );

    const replied = await runStalledBurst(`${sessionID}-replied`, [
      ask.type === "form.created"
        ? { type: ask.type, data: { form: { ...ask.data.form, sessionID: `${sessionID}-replied` } } }
        : ask,
      resolution,
      turnEnd,
    ]);
    assert.equal(replied.handlersCompleted, true);
    assert.equal(
      replied.lookupCount,
      2,
      "a stalled lookup writes nothing, so the coalesced follow-up must retry it",
    );
    assert.equal(
      (await readState(`${sessionID}-replied`)).status,
      "idle",
      `a coalesced ${label} reply must allow the later turn end`,
    );
  }

  const failedWriteSessionID = "failed-write-cleanup";
  const failedWriteSafeID = Buffer.from(failedWriteSessionID).toString("base64url");
  const failedWriteDestination = join(home, "state", `opencode-${failedWriteSafeID}.json`);
  await mkdir(failedWriteDestination);
  const writeFailures = [];
  const failedWriteTracker = createSessionTracker({
    directory: "/tmp/project",
    lookupSession: async (sessionID) => sessionInfo(sessionID),
    reportError: (error) => { writeFailures.push(String(error)); },
  });
  await failedWriteTracker.receive(created(failedWriteSessionID));
  assert.equal(writeFailures.length, 1, "the destination directory must make rename fail");
  assert.match(writeFailures[0], /rename/, "the original rename failure must be reported");
  const leakedTemporaryFiles = (await readdir(join(home, "state"))).filter((name) => (
    name.startsWith(`.${failedWriteSafeID}-${process.pid}-`) && name.endsWith(".tmp")
  ));
  assert.deepEqual(
    leakedTemporaryFiles,
    [],
    "a failed rename must not leave its unique temporary state file behind",
  );

  // Pi registers exactly the lifecycle events it maps. agent_end is not one:
  // Pi may still retry, compact or run queued follow-ups after it, so the turn
  // ends on agent_settled. A session switch can be cancelled, so only the
  // session_shutdown that follows a completed switch ends the session.
  const { default: moonglade } = await importPiExtension();
  const piHandlers = new Map();
  moonglade({ on: (name, handler) => piHandlers.set(name, handler) });
  assert.deepEqual(
    [...piHandlers.keys()].sort(),
    ["agent_settled", "agent_start", "input", "session_shutdown", "session_start"],
    "Pi lifecycle handlers",
  );
  const piSessionID = "pi-lifecycle";
  const piContext = {
    cwd: "/tmp/project",
    sessionManager: { getSessionId: () => piSessionID },
  };
  const piStateDirectory = join(home, "state");
  const readPiState = async () => JSON.parse(await readFile(
    join(piStateDirectory, `pi-${Buffer.from(piSessionID).toString("base64url")}.json`),
    "utf8",
  ));
  const piErrors = [];
  const originalConsoleError = console.error;
  console.error = (...messages) => piErrors.push(messages.join(" "));
  try {
    await piHandlers.get("session_start")({ reason: "startup" }, piContext);
    const startedPiState = await readPiState();
    assert.equal(startedPiState.status, "idle", "a started Pi session waits at the prompt");
    assert.equal(startedPiState.attention_reason, null);
    assert.equal(
      startedPiState.terminal.orca_terminal_handle,
      null,
      "a non-Orca Pi host must not persist an Orca handle",
    );

    await piHandlers.get("agent_start")({}, piContext);
    assert.equal((await readPiState()).status, "working");
    await piHandlers.get("agent_settled")({}, piContext);
    const settledPiState = await readPiState();
    assert.equal(settledPiState.status, "idle", "agent_settled ends the turn");
    assert.equal(settledPiState.attention_reason, "turn_complete");

    // Pi can deliver a steer or follow-up while the agent loop still writes:
    // overlapping writes must neither collide nor leave temporary files.
    await Promise.all(Array.from({ length: 100 }, () => [
      piHandlers.get("input")({ text: "next" }, piContext),
      piHandlers.get("agent_settled")({}, piContext),
    ]).flat());
    assert.deepEqual(piErrors, [], "overlapping Pi writes must all succeed");
    assert.deepEqual(
      (await readdir(piStateDirectory)).filter((name) => name.endsWith(".tmp")),
      [],
      "overlapping Pi writes must leave no temporary files",
    );

    await piHandlers.get("session_shutdown")({ reason: "quit" }, piContext);
    const shutdownPiState = await readPiState();
    assert.equal(shutdownPiState.status, "ended", "session_shutdown ends the session");
    assert.equal(shutdownPiState.attention_reason, null);
  } finally {
    console.error = originalConsoleError;
  }
  assert.deepEqual(piErrors, [], "Pi lifecycle writes must not fail");

  console.log("OpenCode plugin regression tests passed");
} finally {
  await rm(home, { recursive: true, force: true });
}

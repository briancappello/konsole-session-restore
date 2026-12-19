#!/usr/bin/env bash
# Behavioral check for the pi extensions. Needs bun. Run: pi/check.sh
# Fakes qdbus and ExtensionAPI, and asserts the tab-title glyph and session file.
set -euo pipefail
repo=${1:-$(cd "$(dirname "$0")/.." && pwd)}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir "$work/bin" "$work/state" "$work/sessions"
cat > "$work/bin/qdbus6" <<'EOF'
#!/bin/sh
echo "$*" >> "$QDBUS_LOG"
[ "$3" = tabTitleFormat ] && echo "🟡 %d : %n"
exit 0
EOF
chmod +x "$work/bin/qdbus6"

cat > "$work/run.mjs" <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs"

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
const log = () => (existsSync(process.env.QDBUS_LOG) ? readFileSync(process.env.QDBUS_LOG, "utf8") : "")
const setLines = (ctx = "0") =>
  log().trim().split("\n").filter((l) => l.includes(`setTabTitleFormat ${ctx} `))
const lastTitle = (ctx = "0") => setLines(ctx).at(-1)?.split(` ${ctx} `)[1]
const fail = (msg) => { console.error("FAIL:", msg, "\n" + log()); process.exit(1) }

function makeHarness() {
  const handlers = new Map()
  const eventHandlers = new Map()
  const pi = {
    on: (name, fn) => {
      if (!handlers.has(name)) handlers.set(name, [])
      handlers.get(name).push(fn)
    },
    events: {
      on: (name, fn) => {
        if (!eventHandlers.has(name)) eventHandlers.set(name, [])
        eventHandlers.get(name).push(fn)
        return () => {
          eventHandlers.set(name, (eventHandlers.get(name) ?? []).filter((f) => f !== fn))
        }
      },
      emit: (name, data) => {
        for (const fn of eventHandlers.get(name) ?? []) fn(data)
      },
    },
  }
  const emit = (name, event = {}, ctx = undefined) => {
    for (const fn of handlers.get(name) ?? []) fn(event, ctx)
  }
  return { pi, emit }
}

const trackerMod = (await import(process.env.EXT_DIR + "/konsole-session-tracker.ts")).default
const statusMod = (await import(process.env.EXT_DIR + "/konsole-agent-status.ts")).default
if (typeof trackerMod !== "function" || typeof statusMod !== "function") fail("extensions must export default function")

const trackerFile = `${process.env.XDG_STATE_HOME}/pi-tui-sessions/${process.pid}.json`
const sessionFile = `${process.env.SESSIONS_DIR}/2026-12-19_test.jsonl`
let sessionId = "sid-1"
let persisted = true
let idle = true
const makeCtx = (mode) => ({
  mode,
  hasUI: mode === "tui" || mode === "rpc",
  isIdle: () => idle,
  sessionManager: {
    getCwd: () => "/tmp/project",
    isPersisted: () => persisted,
    getSessionFile: () => sessionFile,
    getSessionId: () => sessionId,
  },
})

// 1. Headless modes (rpc/print) must do nothing.
for (const mode of ["rpc", "print"]) {
  const h = makeHarness()
  trackerMod(h.pi)
  statusMod(h.pi)
  h.emit("session_start", { reason: "startup" }, makeCtx(mode))
  h.emit("agent_start", {}, makeCtx(mode))
  await sleep(30)
  if (existsSync(trackerFile)) fail(`${mode} mode must not write tracker file`)
  if (setLines().length !== 0) fail(`${mode} mode must not touch Konsole tab title`)
}

// 2. TUI lifecycle.
const { pi, emit } = makeHarness()
trackerMod(pi)
statusMod(pi)
// Nothing should run in factory before session_start.
if (existsSync(trackerFile)) fail("factory must not write tracker file")
if (setLines().length !== 0) fail("factory must not touch Konsole tab title")

emit("session_start", { reason: "startup" }, makeCtx("tui"))
await sleep(50)
if (lastTitle() !== "%d : %n") fail("first write should clear stale glyph")
if (lastTitle("1") !== "%d : %n") fail("context 1 should also clear stale glyph")

let rec = JSON.parse(readFileSync(trackerFile, "utf8"))
if (rec.sessionID !== null || rec.sessionFile !== null || rec.cwd !== "/tmp/project") {
  fail(`unpersisted session should write null refs, got ${JSON.stringify(rec)}`)
}

// Create the session file lazily and start working.
writeFileSync(sessionFile, JSON.stringify({ type: "session", version: 3, id: sessionId, cwd: "/tmp/project" }) + "\n")
idle = false
emit("agent_start", {}, makeCtx("tui"))
await sleep(50)
rec = JSON.parse(readFileSync(trackerFile, "utf8"))
if (rec.sessionID !== "sid-1" || rec.sessionFile !== sessionFile) {
  fail(`persisted session should be recorded, got ${JSON.stringify(rec)}`)
}
if (lastTitle() !== "🟡 %d : %n") fail("agent_start should show working")

// UI prompt -> blocked -> working.
emit("ui_prompt_start", { reason: "ui_prompt", kind: "confirm" }, makeCtx("tui"))
await sleep(50)
if (lastTitle() !== "🔴 %d : %n") fail("ui_prompt_start should show blocked")
emit("ui_prompt_end", { reason: "ui_prompt", kind: "confirm" }, makeCtx("tui"))
await sleep(50)
if (lastTitle() !== "🟡 %d : %n") fail("ui_prompt_end should return to working")

// herdr:blocked -> blocked -> working.
pi.events.emit("herdr:blocked", { active: true, label: "waiting" })
await sleep(50)
if (lastTitle() !== "🔴 %d : %n") fail("herdr:blocked active should show blocked")
pi.events.emit("herdr:blocked", { active: false })
await sleep(50)
if (lastTitle() !== "🟡 %d : %n") fail("herdr:blocked inactive should return to working")

// Tool still open after agent_settled -> background -> done.
emit("tool_execution_start", { toolCallId: "t1", toolName: "bash" }, makeCtx("tui"))
idle = true
emit("agent_settled", { aborted: false }, makeCtx("tui"))
await sleep(50)
if (lastTitle() !== "🔵 %d : %n") fail("running tool after agent_settled should show background")
emit("tool_execution_end", { toolCallId: "t1", toolName: "bash" }, makeCtx("tui"))
await sleep(50)
if (lastTitle() !== "🟢 %d : %n") fail("tool_execution_end should return to done")

// Shutdown for reload keeps tracker file, restores tab format.
emit("session_shutdown", { reason: "reload" }, makeCtx("tui"))
if (lastTitle() !== "%d : %n") fail("reload shutdown should restore tab format")
if (!existsSync(trackerFile)) fail("reload shutdown must keep tracker file")

// Re-start mid-run (reload case) seeds working, then quit deletes tracker file.
idle = false
emit("session_start", { reason: "reload" }, makeCtx("tui"))
await sleep(50)
if (lastTitle() !== "🟡 %d : %n") fail("reload mid-run should seed working")

emit("session_shutdown", { reason: "quit" }, makeCtx("tui"))
if (lastTitle() !== "%d : %n") fail("quit shutdown should restore tab format")
if (existsSync(trackerFile)) fail("quit shutdown must remove tracker file")

console.log("ok")
process.exit(0)
EOF

EXT_DIR=$repo/pi QDBUS_LOG=$work/qdbus.log XDG_STATE_HOME=$work/state SESSIONS_DIR=$work/sessions \
  PATH="$work/bin:$PATH" KONSOLE_DBUS_SERVICE=org.kde.konsole-test KONSOLE_DBUS_SESSION=/Sessions/1 \
  bun "$work/run.mjs"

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

# Test konsole-state pi detection, argv parsing, resolution, tab_key & verify.
REPO="$repo" WORK="$work" python3 - <<'PY'
import importlib.machinery
import importlib.util
import io
import json
import os
from contextlib import redirect_stdout
from pathlib import Path

repo = Path(os.environ["REPO"])
work = Path(os.environ["WORK"])
loader = importlib.machinery.SourceFileLoader("konsole_state", str(repo / "bin/konsole-state"))
spec = importlib.util.spec_from_loader("konsole_state", loader)
ks = importlib.util.module_from_spec(spec)
loader.exec_module(ks)

for yes in (["pi"], ["/home/u/.local/bin/pi", "--session", "abc"], ["pi", "--model", "sonnet"], ["pi", "--mode", "text"]):
    assert ks.is_pi(yes), f"expected is_pi({yes!r}) == True"
for no in (
    ["pi", "-p", "hi"], ["pi", "--print", "hi"], ["pi", "--mode", "rpc"], ["pi", "--mode=json"],
    ["pi", "install", "pkg"], ["pi", "list"], ["pi", "--export", "a.jsonl"],
    ["pi", "--list-models"], ["pi", "--help"], ["pi", "--version"], ["pi-rpc"],
):
    assert not ks.is_pi(no), f"expected is_pi({no!r}) == False"

assert ks.argv_pi_session(["pi", "--session", "s1"]) == (True, "s1")
assert ks.argv_pi_session(["pi", "--session=s2"]) == (True, "s2")
assert ks.argv_pi_session(["pi", "--session-id", "s3"]) == (True, "s3")
assert ks.argv_pi_session(["pi", "--no-session"]) == (True, None)
assert ks.argv_pi_session(["pi"]) == (False, None)

pi_tracker = work / "pi-tracker"
pi_tracker.mkdir()
pi_agent = work / "pi-agent"
cwd = str((work / "proj").resolve())
Path(cwd).mkdir()
sdir = ks.pi_session_dir_for_cwd(cwd, agent_dir=pi_agent)
sdir.mkdir(parents=True)

f1 = sdir / "1.jsonl"
f2 = sdir / "2.jsonl"
f3 = sdir / "3.jsonl"
f1.write_text(json.dumps({"type": "session", "id": "pi-s1", "cwd": cwd}) + "\n")
f2.write_text(json.dumps({"type": "session", "id": "pi-s2", "cwd": cwd}) + "\n")
f3.write_text(json.dumps({"type": "session", "id": "pi-s3", "cwd": cwd}) + "\n")
os.utime(f1, (1000, 1000))
os.utime(f2, (2000, 2000))
os.utime(f3, (3000, 3000))

(pi_tracker / "111111.json").write_text(json.dumps({"sessionID": "pi-s1", "sessionFile": str(f1)}))
(pi_tracker / "222222.json").write_text(json.dumps({"sessionID": None, "sessionFile": None}))

t_exact = {"cwd": cwd, "profile": "Default"}
t_blank = {"cwd": cwd, "profile": "Default"}
t_g1 = {"cwd": cwd, "profile": "Default"}
t_g2 = {"cwd": cwd, "profile": "Default"}
t_ephem = {"cwd": cwd, "profile": "Default"}

ks.resolve_pi_tabs(
    [
        (t_exact, 111111, ["pi"]),
        (t_blank, 222222, ["pi"]),
        (t_g1, 333333, ["pi"]),
        (t_g2, 444444, ["pi"]),
        (t_ephem, 555555, ["pi", "--no-session"]),
    ],
    quiet=True,
    tracker_dir=pi_tracker,
    agent_dir=pi_agent,
)
assert t_exact["pi"] == {"session": "pi-s1", "file": str(f1), "source": "plugin"}, t_exact
assert t_exact["command"] == f"pi --session {f1}" and t_exact["autorun"] is True
assert t_blank["pi"] == {"session": None, "file": None, "source": "plugin"}, t_blank
assert t_blank["command"] == "pi" and t_blank["autorun"] is True
assert t_ephem["pi"] == {"session": None, "file": None, "source": "argv"}, t_ephem
assert t_ephem["command"] == "pi" and t_ephem["autorun"] is True
assert {t_g1["pi"]["session"], t_g2["pi"]["session"]} == {"pi-s3", "pi-s2"}, (t_g1, t_g2)
assert t_g1["pi"]["source"] == "guess" and t_g2["pi"]["source"] == "guess"

assert ks.tab_key(t_exact) == (cwd, "Default", ("pi", "pi-s1"))
exp_file = work / "exp.json"
act_ok = work / "act_ok.json"
act_bad = work / "act_bad.json"
exp_file.write_text(json.dumps({"windows": [{"tabs": [t_exact]}]}))
act_ok.write_text(json.dumps({"windows": [{"tabs": [t_exact]}]}))
act_bad.write_text(json.dumps({"windows": [{"tabs": [{**t_exact, "pi": {"session": "pi-s2", "file": str(f2), "source": "guess"}}]}]}))
with redirect_stdout(io.StringIO()):
    assert ks.verify(exp_file, act_ok) == 0
buf = io.StringIO()
with redirect_stdout(buf):
    assert ks.verify(exp_file, act_bad) == 1
assert "(source guess)" in buf.getvalue() and "pi-s2" in buf.getvalue()
print("ok")
PY

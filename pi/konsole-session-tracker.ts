/**
 * Records which session this pi TUI instance is showing, keyed by PID.
 *
 * Writes $XDG_STATE_HOME/pi-tui-sessions/<pid>.json (default
 * ~/.local/state/...) whenever the session or cwd changes, and removes it on
 * quit. Consumed by ~/.local/bin/konsole-state to reopen the same session
 * after a reboot, regardless of how pi was started (pi overwrites
 * /proc/<pid>/cmdline with process.title = "pi") or which session the user
 * switched to inside the TUI.
 */
import { existsSync, mkdirSync, renameSync, rmSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent"

const POLL_MS = 1000

const stateDir = join(process.env.XDG_STATE_HOME || join(homedir(), ".local/state"), "pi-tui-sessions")
const stateFile = join(stateDir, `${process.pid}.json`)

interface Snapshot {
  sessionID: string | null
  sessionFile: string | null
  cwd: string
}

function snapshot(ctx: ExtensionContext): Snapshot {
  const cwd = ctx.sessionManager?.getCwd?.() || process.cwd()
  const persisted = ctx.sessionManager?.isPersisted?.() !== false
  const file = ctx.sessionManager?.getSessionFile?.()
  // Pi creates the session .jsonl lazily on the first message; skip writing
  // a path that does not exist yet so restore launches a blank session instead.
  if (persisted && typeof file === "string" && file.length > 0 && existsSync(file)) {
    return {
      sessionID: ctx.sessionManager?.getSessionId?.() ?? null,
      sessionFile: file,
      cwd,
    }
  }
  return { sessionID: null, sessionFile: null, cwd }
}

function write(snap: Snapshot) {
  mkdirSync(stateDir, { recursive: true })
  const tmp = `${stateFile}.tmp`
  writeFileSync(
    tmp,
    JSON.stringify({
      pid: process.pid,
      sessionID: snap.sessionID,
      sessionFile: snap.sessionFile,
      cwd: snap.cwd,
      updatedAt: Date.now(),
    }) + "\n",
  )
  renameSync(tmp, stateFile)
}

export default function (pi: ExtensionAPI) {
  let active = false
  let currentCtx: ExtensionContext | undefined
  let lastKey: string | undefined
  let timer: ReturnType<typeof setInterval> | undefined

  const removeState = () => {
    try {
      rmSync(stateFile, { force: true })
    } catch {
      // Never let bookkeeping break exit.
    }
  }

  const onExit = () => {
    removeState()
  }

  const refresh = (ctx?: ExtensionContext) => {
    const target = ctx ?? currentCtx
    if (!active || !target) return
    try {
      const snap = snapshot(target)
      const key = JSON.stringify([snap.sessionID, snap.sessionFile, snap.cwd])
      if (key === lastKey) return
      write(snap)
      lastKey = key
    } catch {
      // Never let bookkeeping break the TUI.
    }
  }

  const stopTimer = () => {
    if (timer) {
      clearInterval(timer)
      timer = undefined
    }
  }

  pi.on("session_start", (_event, ctx) => {
    // TUI only: print/json/rpc modes are headless, and rpc still sets hasUI=true.
    if (ctx?.mode !== "tui") return
    currentCtx = ctx
    if (!active) {
      active = true
      process.on("exit", onExit)
    }
    lastKey = undefined
    refresh(ctx)
    stopTimer()
    timer = setInterval(() => refresh(), POLL_MS)
    timer.unref?.()
  })

  for (const event of ["agent_start", "turn_start", "agent_settled"] as const) {
    pi.on(event, (_event, ctx) => {
      if (ctx?.mode !== "tui") return
      currentCtx = ctx
      refresh(ctx)
    })
  }

  pi.on("session_shutdown", (event) => {
    if (!active) return
    active = false
    currentCtx = undefined
    lastKey = undefined
    stopTimer()
    process.off("exit", onExit)
    // Keep the file across reload/new/resume/fork so the replacement session_start
    // overwrites it atomically without leaving a gap for konsole-state save.
    if (!event?.reason || event.reason === "quit") {
      removeState()
    }
  })
}

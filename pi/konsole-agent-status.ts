/**
 * Shows the agent state of this pi TUI as a glyph in its Konsole tab title.
 *
 *   🔴 blocked     a UI prompt or extension reports waiting on the user
 *   🟡 working     the agent is busy
 *   🔵 background  the agent is idle, but a tool or subagent it started still runs
 *   🟢 done        the agent finished; stays until the next prompt
 *
 * Konsole's default tab title format (e.g. "%d : %n") ignores titles set by
 * programs through OSC escapes, so the glyph is prepended to the tab title
 * *format* over D-Bus instead. The original formats are restored on exit.
 * Does nothing when not running inside Konsole or in non-TUI modes.
 */
import { execFile, execFileSync } from "node:child_process"
import { existsSync } from "node:fs"
import { delimiter, join } from "node:path"
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

type State = "none" | "working" | "background" | "blocked" | "done"

const GLYPH: Record<State, string> = { none: "", working: "🟡 ", background: "🔵 ", blocked: "🔴 ", done: "🟢 " }
const OWN_PREFIX = /^(?:🟡|🔵|🔴|🟢) /u
const CONTEXTS = [0, 1] // 0 = local tab title format, 1 = remote (ssh) tab title format

const service = process.env.KONSOLE_DBUS_SERVICE
const object = process.env.KONSOLE_DBUS_SESSION

function findQdbus(): string | null {
  const candidates = [
    "qdbus6",
    "qdbus-qt6",
    "/usr/lib/qt6/bin/qdbus",
    "/usr/lib64/qt6/bin/qdbus",
    "/usr/lib/x86_64-linux-gnu/qt6/bin/qdbus",
    "/usr/lib/aarch64-linux-gnu/qt6/bin/qdbus",
    "qdbus",
  ]
  const path = (process.env.PATH || "").split(delimiter).filter(Boolean)
  for (const c of candidates) {
    if (c.startsWith("/")) {
      if (existsSync(c)) return c
    } else {
      for (const dir of path) if (existsSync(join(dir, c))) return join(dir, c)
    }
  }
  return null
}

export default function (pi: ExtensionAPI) {
  if (!service || !object) return
  const qdbus = findQdbus()
  if (!qdbus) return

  const original = new Map<number, string>()
  let active = false
  let disposed = false
  let shown: State | undefined
  let agentActive = false
  let ran = false
  let uiPromptDepth = 0
  let extBlockedDepth = 0
  const activeTools = new Set<string>()
  let exitRegistered = false
  let offHerdrBlocked: (() => void) | undefined

  const readFormat = (tab: number): string | null => {
    try {
      const out = execFileSync(qdbus, [service, object, "tabTitleFormat", String(tab)], {
        encoding: "utf8",
        timeout: 2000,
      })
      // Strip a glyph left behind by an instance that did not exit cleanly.
      return out.replace(/\n$/, "").replace(OWN_PREFIX, "")
    } catch {
      return null
    }
  }

  const restoreFormats = () => {
    for (const [tab, fmt] of original) {
      try {
        execFileSync(qdbus, [service, object, "setTabTitleFormat", String(tab), fmt], { timeout: 2000 })
      } catch {}
    }
  }

  const compute = (): State => {
    if (uiPromptDepth > 0 || extBlockedDepth > 0) return "blocked"
    if (agentActive) {
      ran = true
      return "working"
    }
    if (activeTools.size > 0) {
      ran = true
      return "background"
    }
    return ran ? "done" : "none"
  }

  const apply = (state: State) => {
    for (const [tab, fmt] of original) {
      execFile(qdbus, [service, object, "setTabTitleFormat", String(tab), GLYPH[state] + fmt], { timeout: 2000 }, () => {})
    }
  }

  const update = () => {
    if (!active || disposed) return
    try {
      const next = compute()
      if (next === shown) return
      shown = next
      apply(next)
    } catch {
      // Never let the indicator break the TUI.
    }
  }

  const onExit = () => {
    if (disposed || original.size === 0) return
    disposed = true
    restoreFormats()
  }

  const cleanup = () => {
    if (!active && !exitRegistered) return
    active = false
    if (exitRegistered) {
      process.off("exit", onExit)
      exitRegistered = false
    }
    if (offHerdrBlocked) {
      offHerdrBlocked()
      offHerdrBlocked = undefined
    }
    if (!disposed && original.size > 0) {
      disposed = true
      restoreFormats()
    }
  }

  pi.on("session_start", (_event, ctx) => {
    // TUI only: print/json/rpc modes are headless, and rpc still sets hasUI=true.
    if (ctx?.mode !== "tui") return
    original.clear()
    for (const tab of CONTEXTS) {
      const fmt = readFormat(tab)
      if (fmt !== null) original.set(tab, fmt)
    }
    if (original.size === 0) return

    active = true
    disposed = false
    // Undefined forces the first write, which also clears a stale glyph left by a crash.
    shown = undefined
    uiPromptDepth = 0
    extBlockedDepth = 0
    activeTools.clear()
    // A reload can replace this extension mid-run without emitting another agent_start.
    agentActive = ctx?.isIdle?.() === false
    ran = agentActive

    if (!exitRegistered) {
      process.on("exit", onExit)
      exitRegistered = true
    }

    if (!offHerdrBlocked && pi.events?.on) {
      const maybeOff = pi.events.on("herdr:blocked", (data: unknown) => {
        if (!active || disposed) return
        const rec = data as { active?: boolean } | undefined
        if (rec?.active) {
          extBlockedDepth += 1
        } else {
          extBlockedDepth = Math.max(0, extBlockedDepth - 1)
        }
        update()
      })
      if (typeof maybeOff === "function") offHerdrBlocked = maybeOff
    }

    update()
  })

  for (const event of ["before_agent_start", "agent_start"] as const) {
    pi.on(event, () => {
      if (!active || disposed) return
      agentActive = true
      ran = true
      update()
    })
  }

  pi.on("agent_settled", (_event, ctx) => {
    if (!active || disposed) return
    if (ctx?.isIdle?.() !== false) {
      agentActive = false
    }
    update()
  })

  pi.on("ui_prompt_start", () => {
    if (!active || disposed) return
    uiPromptDepth += 1
    update()
  })

  pi.on("ui_prompt_end", () => {
    if (!active || disposed) return
    uiPromptDepth = Math.max(0, uiPromptDepth - 1)
    update()
  })

  pi.on("tool_execution_start", (event) => {
    if (!active || disposed) return
    if (event?.toolCallId) activeTools.add(event.toolCallId)
    update()
  })

  pi.on("tool_execution_end", (event) => {
    if (!active || disposed) return
    if (event?.toolCallId) activeTools.delete(event.toolCallId)
    update()
  })

  pi.on("session_shutdown", () => {
    cleanup()
  })
}

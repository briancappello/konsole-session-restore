# konsole-session-restore

Save your Konsole windows and tabs, and the place of all your windows, on KDE Plasma 6. Get them back after you log out or reboot.

A snapshot is recorded when you log out, restart or shut down, before any window closes. A systemd user timer also records one every 5 minutes, in case of a crash or power loss. When you log in, the tool opens your Konsole windows and tabs again. Then it puts each window back on its virtual desktop and monitor.

## What it restores

| Item | Restored | Note |
|---|---|---|
| Konsole windows, tab order, active tab | Yes | |
| Profile and working directory of each tab | Yes | |
| Visible screen text of each tab | Yes | The tool prints it again in the new tab. |
| Scrollback above the visible screen | No | Konsole does not supply it over D-Bus. |
| Command that ran in a tab | Shown | The tool shows the command. With `restore --run`, it runs the command again. |
| Running processes | No | A process cannot survive a reboot. |
| Split panes | As tabs | Each pane becomes a tab. |
| opencode sessions | Yes | Optional. Each opencode tab opens the session that it showed. |
| Antigravity CLI (`agy`) sessions | Yes | Optional. Each `agy` tab opens the conversation that it showed. |
| pi sessions | Yes | Optional. Each `pi` tab opens the session that it showed. |
| Virtual desktop, monitor, size, maximized state | Yes | For Konsole and for other applications, for example Firefox and JetBrains IDEs. |

## Requirements

- KDE Plasma 6, started with systemd (the default).
- A recent Konsole. The tool is tested with Konsole 26.08. `konsole-state doctor` tells you if your Konsole lacks a D-Bus method that the tool uses.
- Python 3.8 or later.
- The Qt 6 `qdbus` tool. Its package name is different on each distribution.
- The Python `dbus` module (`python3-dbus` or `python-dbus`). Without it, the tool does not move windows. Konsole windows and tabs are still restored.
- Optional: opencode 2, for the opencode features. For opencode 1, use the tag `opencode-v1`.
- Optional: Antigravity CLI (`agy`), for the `agy` session restore and tab status features.
- Optional: `pi`, for the `pi` session restore and tab status features.
- Optional: `spectacle`, ImageMagick and `kscreen-doctor`, for `--evidence` only.

The tool is tested on Plasma 6.7 with Wayland. X11 sessions are not tested.

## Install

1. Clone this repository.
2. Run the installer as your normal user, not as root:

   ```sh
   ./install.sh
   ```

3. Read the output of `konsole-state doctor` at the end. Each `FAIL` line tells you what is missing.
4. If you use opencode or `agy`, restart each running instance. If you use `pi`, run `/reload` (or restart) in each running instance. The plugins, extensions and title bridge load only at start or reload.

The installer writes these files:

- `~/.local/bin/konsole-state`
- `~/.config/systemd/user/konsole-state.service`, `konsole-state.timer` and `konsole-state-watch.service`
- `~/.config/autostart/konsole-state-restore.desktop`
- `~/.config/opencode/tui-plugins/konsole-session-tracker/tui.ts` and `konsole-agent-status/tui.ts`, and an entry for each directory in the `plugins` list of `~/.config/opencode/cli.json` (only if opencode is installed). opencode ignores an entry that points to a single file.
- `~/.gemini/antigravity-cli/konsole-bridge`, and a `title` command entry in `~/.gemini/antigravity-cli/settings.json` (only if `agy` is installed). If you already have a custom `title` command configured, the bridge chains it via `--chain` and `uninstall.sh` restores your original setting.
- `~/.pi/agent/extensions/konsole-session-tracker.ts` and `konsole-agent-status.ts` (only if `pi` is installed).

The installer also adds Konsole to `excludeApps` in `ksmserverrc`. This is the System Settings field "Applications to be excluded from sessions". Without it, Plasma opens an extra empty Konsole window at login. The installer keeps the applications that you already excluded.

Options:

- `--bin-dir DIR` installs the script into `DIR` instead of `~/.local/bin`.
- `--no-opencode` skips the opencode plugins.
- `--no-agy` skips the `agy` title bridge.
- `--no-pi` skips the `pi` extensions.

You can run the installer again. It does not add duplicate entries.

## Uninstall

```sh
./uninstall.sh            # keeps your saved snapshots
./uninstall.sh --purge    # also deletes them
```

The uninstaller reads the manifest that the installer wrote (`~/.local/state/konsole-state/install-manifest.json`). It removes only the files and settings that the installer added.

## Usage

The timer, the logout watcher and the login entry do the work. You do not have to run commands. These commands are available:

| Command | Purpose |
|---|---|
| `konsole-state save` | Record a snapshot now. |
| `konsole-state watch` | Record a snapshot when Plasma logs out, restarts or shuts down. The `konsole-state-watch` service runs it. |
| `konsole-state restore [FILE]` | Open the windows of a snapshot. Add `--run` to run saved commands again. |
| `konsole-state place FILE --dry-run` | Show how the windows of a snapshot match your open windows. Remove `--dry-run` to move them. |
| `konsole-state verify EXPECTED ACTUAL` | Compare two snapshots. |
| `konsole-state doctor` | Make sure that this system supports all the features. |

Snapshots are in `~/.local/state/konsole-state/`:

- `session.json` is the newest snapshot.
- `session.last-boot.json` is the last snapshot before the most recent reboot. If the restore at login did not run, restore from this file:

  ```sh
  konsole-state restore ~/.local/state/konsole-state/session.last-boot.json
  ```

## How it works

**Save.** The timer runs `konsole-state save` every 5 minutes. The script reads each Konsole window and tab over D-Bus. It reads the working directory and the command of each tab from `/proc`. It reads the desktop, position and size of every window from KWin over D-Bus. The new snapshot replaces the old one in one atomic step.

**Save at logout.** The `konsole-state-watch` service registers with the Plasma session manager (ksmserver) as a session client. When you log out, restart or shut down, ksmserver asks each client to save its state and waits for the answers. Plasma closes the windows only after that. The watcher records a snapshot at this moment, so recent changes are not lost.

A shutdown or reboot that does not go through Plasma, for example `systemctl reboot` in a terminal or over SSH, skips this step. For these, the watcher holds a systemd-logind delay lock (`systemd-inhibit --list` shows it). logind waits for the watcher to record a snapshot before it stops the session.

The watcher uses `libSM` (XSMP) directly and does not need Qt. Its log is in `journalctl --user -u konsole-state-watch`.

A save does not run in three cases. Plasma is shutting down (except the save of the logout watcher), no Konsole window is open, or another save or restore is running. In these cases the previous snapshot stays. The first save after a reboot keeps the old snapshot as `session.last-boot.json`.

**Restore.** At login, the autostart entry runs `konsole-state restore --if-none`. If a Konsole window is already open, the script does not open Konsole windows. Each saved window opens as a new Konsole process with all its tabs. The script then selects the saved active tab.

**Placement.** After the restore, the script moves windows to their saved desktop and position. It identifies restored Konsole windows by process ID. It identifies other windows by application and title:

1. The exact title.
2. The title without the browser suffix, for example " — Mozilla Firefox".
3. The JetBrains project name.
4. The only window of an application, after 20 seconds.

If no rule gives a match, the window stays where it is. The script looks for new windows for up to 2 minutes, because some applications start slowly. If a saved position is not on a monitor that exists now, the script restores only the desktop. The script moves windows with short KWin scripts.

**Self-check.** About 45 seconds after the restore, the script records a new snapshot and compares it with the restored snapshot. The result goes to the journal (see Troubleshooting).

**opencode.** The plugin records the session that each opencode instance shows. It writes the session ID to `~/.local/state/opencode-tui-sessions/<pid>.json`. The save uses this file, so each tab opens the same session again. This works also after you change the session inside opencode. If a tab has no record, the save uses the most recent session in the tab's directory.

**opencode tab status.** A second plugin shows the state of each opencode tab as a mark at the start of the tab title: 🟡 the agent works, 🔵 the agent is free but background work it started (a subagent or a shell command) still runs, 🔴 the agent waits for you (a permission or a question, also from a subagent), 🟢 the agent is done. The plugin restores the original tab title when opencode stops.

**Antigravity CLI (`agy`).** The `agy/konsole-bridge` script is registered as `agy`'s custom `title` command in `~/.gemini/antigravity-cli/settings.json`. On each state update it receives `agy`'s JSON session payload on stdin and does both jobs:
- Writes the active `conversation_id` to `~/.local/state/agy-tui-sessions/<pid>.json` so `konsole-state` reopens each `agy` tab with `agy --conversation <id>` (preserving flags such as `--project`, `--remote-agent`, `--mode` and `--model`, and falling back to live `flock` ownership on `~/.gemini/antigravity-cli/presence/*.lock`, then `-r`/`--conversation` on `argv`, then `agy --continue` if no tracker record exists).
- Prepends the same status glyphs (🟡 working / tool use, 🔵 background tasks or subagents, 🔴 reviewing / authenticating / waiting / error, 🟢 done) to the Konsole tab title format over D-Bus. Because `agy` has no exit hook, the bridge starts a detached per-PID reaper (using Linux `pidfd`) that restores the original tab title format and removes its state files as soon as `agy` exits. Set `KONSOLE_AGY_DEBUG_LOG=/path/to/log.jsonl` if you want to inspect raw payloads from `agy`.

**pi.** Two extensions in `~/.pi/agent/extensions/` handle session restore and tab status:
- `konsole-session-tracker.ts` records the active session file and ID in `~/.local/state/pi-tui-sessions/<pid>.json` (empty sessions record `null`). `konsole-state` reopens each tab with `pi --session <file>`. If no tracker record exists, it falls back to `--session` on `argv`, then to the newest unclaimed session `.jsonl` for the tab's working directory.
- `konsole-agent-status.ts` prepends the same status glyphs (🟡 working, 🔵 tools/background work still running after settling, 🔴 UI prompt or `herdr:blocked`, 🟢 done) to the Konsole tab title format over D-Bus and restores the original format on shutdown.

## Troubleshooting

To see what the restore did at the last login:

```sh
journalctl --user -b -u 'app-konsole\x2dstate\x2drestore@autostart.service' -o cat
```

Look for these lines:

| Line | Meaning |
|---|---|
| `verify: OK` | All tabs came back correctly. |
| `verify: FAIL ...` | A tab is different from the snapshot. The line gives the difference. |
| `place: ... -> Desktop N @ x,y` | The script moved a window. |
| `place: not found: ...` | A saved window did not open, or its title changed. |
| `place: MISMATCH ...` | A window did not go to the saved position. Usually the monitor layout changed. |
| `place: drift ...` | An application moved its own window after placement. The script moved it back. |
| `Konsole windows already open; not restoring` | A Konsole window was open before the restore. The line names it. |

To see skipped saves before the last reboot:

```sh
journalctl --user -b -1 -u konsole-state.service -o cat
```

A normal save writes nothing to the journal. Only skipped saves and errors appear.

If the panel shows a window from another desktop after login, run `restore` with `--evidence` to record screenshots of the panels. The screenshots go to `~/.local/state/konsole-state/panels/`.

## Known limits

- The tool uses some Konsole and KWin behavior that is not documented. A Plasma or Konsole update can change it. `konsole-state doctor` and the self-check show such changes in the journal.
- After a crash, a power loss or a forced shutdown, the snapshot can be up to 5 minutes old.
- Konsole reports the active tab only for the window that has focus. For this reason, the self-check reports a wrong active tab as a note, not as a failure.
- The window size at launch uses a title bar of 28 pixels (Breeze at scale 1). Placement corrects a small difference.
- Firefox can mark restored windows as "demands attention". The Plasma task manager shows such windows on all desktops. After placement, the script removes this mark from windows on other desktops.

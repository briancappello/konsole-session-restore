#!/usr/bin/env bash
# Install konsole-session-restore for the current user (no root needed).
#
#   ./install.sh [--bin-dir DIR] [--no-opencode] [--no-agy] [--no-pi]
#
# Safe to re-run: existing settings are merged, not overwritten, and every change
# is recorded in a manifest that uninstall.sh uses to undo exactly that.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="${HOME}/.local/bin"
WITH_OPENCODE=auto
WITH_AGY=auto
WITH_PI=auto
PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bin-dir) BIN_DIR="$2"; shift 2 ;;
        --no-opencode) WITH_OPENCODE=no; shift ;;
        --no-agy) WITH_AGY=no; shift ;;
        --no-pi) WITH_PI=no; shift ;;
        -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}"
AGY_DIR="${ANTIGRAVITY_APP_DATA_DIR:-$HOME/.gemini/antigravity-cli}"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/konsole-state"
UNIT_DIR="${CONFIG}/systemd/user"
AUTOSTART_DIR="${CONFIG}/autostart"
BIN="${BIN_DIR}/konsole-state"
MANIFEST="${STATE}/install-manifest.json"

say()  { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- Preflight -----------------------------------------------------------------
command -v python3 >/dev/null || die "python3 is required"
python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' || die "python3 >= 3.8 is required"
command -v systemctl >/dev/null || die "systemd is required"
systemctl --user show-environment >/dev/null 2>&1 || die "no systemd user session (systemctl --user)"
command -v konsole >/dev/null || die "konsole is not installed"
command -v kreadconfig6 >/dev/null && command -v kwriteconfig6 >/dev/null \
    || die "kreadconfig6/kwriteconfig6 not found (KDE Frameworks 6 is required)"
plasma_major="$(plasmashell --version 2>/dev/null | awk '{print $NF}' | cut -d. -f1)"
[[ "${plasma_major:-0}" -ge 6 ]] || die "KDE Plasma 6 is required (found: ${plasma_major:-none})"
qdbus_found=no
for q in qdbus6 qdbus-qt6 /usr/lib/qt6/bin/qdbus /usr/lib64/qt6/bin/qdbus \
         /usr/lib/x86_64-linux-gnu/qt6/bin/qdbus /usr/lib/aarch64-linux-gnu/qt6/bin/qdbus qdbus; do
    if command -v "$q" >/dev/null 2>&1; then qdbus_found=yes; break; fi
done
[[ "$qdbus_found" == yes ]] || die "qdbus (Qt 6) not found; install your distribution's qt6 tools package"
python3 -c 'import dbus' 2>/dev/null \
    || warn "python3 dbus module missing: window placement (desktops/monitors) will be skipped. Install python3-dbus / python-dbus."
[[ "${XDG_SESSION_TYPE:-}" == wayland ]] || warn "only Plasma Wayland sessions are tested (this is ${XDG_SESSION_TYPE:-unknown})"

if [[ "$WITH_OPENCODE" == auto ]]; then
    if command -v opencode >/dev/null || [[ -d "${CONFIG}/opencode" ]]; then WITH_OPENCODE=yes; else WITH_OPENCODE=no; fi
fi
if [[ "$WITH_AGY" == auto ]]; then
    if command -v agy >/dev/null || [[ -d "${AGY_DIR}" ]]; then WITH_AGY=yes; else WITH_AGY=no; fi
fi
if [[ "$WITH_PI" == auto ]]; then
    if command -v pi >/dev/null || [[ -d "$PI_AGENT_DIR" ]]; then WITH_PI=yes; else WITH_PI=no; fi
fi

# --- Files -----------------------------------------------------------------------
mkdir -p "$BIN_DIR" "$UNIT_DIR" "$AUTOSTART_DIR" "$STATE"
install -m 755 "${REPO}/bin/konsole-state" "$BIN"
sed "s|@BIN@|${BIN}|g" "${REPO}/systemd/konsole-state.service" > "${UNIT_DIR}/konsole-state.service"
install -m 644 "${REPO}/systemd/konsole-state.timer" "${UNIT_DIR}/konsole-state.timer"
sed "s|@BIN@|${BIN}|g" "${REPO}/systemd/konsole-state-watch.service" > "${UNIT_DIR}/konsole-state-watch.service"
sed "s|@BIN@|${BIN}|g" "${REPO}/autostart/konsole-state-restore.desktop" \
    > "${AUTOSTART_DIR}/konsole-state-restore.desktop"
say "installed ${BIN}, systemd timer, logout watcher and login autostart entry"

# --- Settings merges (recorded in the manifest) -----------------------------------
WITH_OPENCODE="$WITH_OPENCODE" WITH_AGY="$WITH_AGY" AGY_DIR="$AGY_DIR" WITH_PI="$WITH_PI" PI_AGENT_DIR="$PI_AGENT_DIR" \
CONFIG="$CONFIG" REPO="$REPO" BIN="$BIN" MANIFEST="$MANIFEST" \
UNIT_DIR="$UNIT_DIR" AUTOSTART_DIR="$AUTOSTART_DIR" python3 - <<'PY'
import json, os, re, shlex, shutil, subprocess
from pathlib import Path

env = os.environ
manifest_path = Path(env["MANIFEST"])
try:
    manifest = json.loads(manifest_path.read_text())
except (OSError, ValueError):
    manifest = {}
manifest.update({
    "bin": env["BIN"],
    "files": [env["BIN"], f"{env['UNIT_DIR']}/konsole-state.service", f"{env['UNIT_DIR']}/konsole-state.timer",
              f"{env['UNIT_DIR']}/konsole-state-watch.service",
              f"{env['AUTOSTART_DIR']}/konsole-state-restore.desktop"],
})

# Plasma's session restore relaunches Konsole empty at login; exclude it, keeping
# whatever the user already excludes.
KSM = ["kreadconfig6", "--file", "ksmserverrc", "--group", "General", "--key", "excludeApps"]
current = subprocess.run(KSM, capture_output=True, text=True).stdout.strip()
apps = [a for a in re.split(r"[,:]", current) if a]
added = [a for a in ("konsole", "org.kde.konsole", "org.kde.konsole.desktop") if a not in apps]
if added:
    subprocess.run(["kwriteconfig6", "--file", "ksmserverrc", "--group", "General",
                    "--key", "excludeApps", ",".join(apps + added)], check=True)
    print(f"excluded Konsole from Plasma's own session restore ({', '.join(added)})")
manifest["exclude_apps_added"] = sorted(set(manifest.get("exclude_apps_added", [])) | set(added))

# Optional opencode TUI plugins: the session tracker (used by restore) and the
# agent status glyph in the tab title. opencode 2 loads terminal plugins from
# the "plugins" list in cli.json (opencode 1 used tui.json; see tag opencode-v1).
# Each plugin must be a directory with a tui.ts entrypoint: opencode 2 silently
# ignores a cli.json entry that points at a single file.
if env["WITH_OPENCODE"] == "yes":
    oc = Path(env["CONFIG"]) / "opencode"
    cli = oc / "cli.json"
    # Older manifests recorded a single plugin; migrate them to the lists.
    plugins_installed = manifest.pop("opencode_plugins", None) or []
    if manifest.get("opencode_plugin"):
        plugins_installed.append(manifest.pop("opencode_plugin"))
    entries = manifest.pop("opencode_config_entries", None) or manifest.pop("tui_json_entries", None) or []
    if manifest.get("tui_json_entry"):
        entries.append(manifest.pop("tui_json_entry"))
    manifest.pop("tui_json_entries", None)
    for name, label in (("konsole-session-tracker.ts", "session tracker"),
                        ("konsole-agent-status.ts", "agent status")):
        plugin = oc / "tui-plugins" / Path(name).stem
        plugin.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(Path(env["REPO"]) / "opencode" / name, plugin / "tui.ts")
        # Earlier versions installed the plugin as a single file.
        legacy = str(oc / "tui-plugins" / name)
        Path(legacy).unlink(missing_ok=True)
        plugins_installed[:] = [p for p in plugins_installed if p != legacy]
        entries[:] = [e for e in entries if e != [str(cli), legacy]]
        if str(plugin) not in plugins_installed:
            plugins_installed.append(str(plugin))
        try:
            cfg = json.loads(cli.read_text()) if cli.exists() else {"$schema": "https://opencode.ai/v2/cli.json"}
        except ValueError:
            print(f"NOTE: {cli} is not plain JSON; add \"{plugin}\" to its \"plugins\" list by hand")
            continue
        plugins = cfg.setdefault("plugins", [])
        before = list(plugins)
        plugins[:] = [p for p in plugins if p != legacy]
        if str(plugin) not in plugins:
            plugins.append(str(plugin))
        if plugins != before:
            cli.write_text(json.dumps(cfg, indent=2) + "\n")
        if [str(cli), str(plugin)] not in entries:
            entries.append([str(cli), str(plugin)])
        print(f"installed opencode {label} plugin (restart opencode instances to load it)")
    manifest["opencode_plugins"] = plugins_installed
    manifest["opencode_config_entries"] = entries

# Optional Antigravity CLI (agy) bridge: installed as a custom `title` command in
# ~/.gemini/antigravity-cli/settings.json. Tracks the active conversation per PID
# and updates the Konsole tab title glyph over D-Bus. Any existing user `title`
# command is chained via --chain and restored verbatim on uninstall.
if env["WITH_AGY"] == "yes":
    agy_dir = Path(env["AGY_DIR"])
    agy_dir.mkdir(parents=True, exist_ok=True)
    bridge_dst = agy_dir / "konsole-bridge"
    shutil.copyfile(Path(env["REPO"]) / "agy/konsole-bridge", bridge_dst)
    bridge_dst.chmod(0o755)
    manifest["agy_bridge"] = str(bridge_dst)
    settings_path = agy_dir / "settings.json"
    try:
        cfg = json.loads(settings_path.read_text()) if settings_path.exists() else {}
        if not isinstance(cfg, dict):
            raise ValueError("settings.json root is not an object")
    except ValueError:
        print(f"NOTE: {settings_path} is not plain JSON; configure title.command = \"{bridge_dst}\" by hand")
    else:
        existing_title = cfg.get("title")
        already_ours = (
            isinstance(existing_title, dict)
            and "konsole-bridge" in str(existing_title.get("command", ""))
        )
        if "agy_previous_title" not in manifest and not already_ours:
            manifest["agy_previous_title"] = {
                "present": "title" in cfg,
                "value": existing_title,
            }
        prev = manifest.get("agy_previous_title") or {}
        prev_val = prev.get("value") if prev.get("present") else None
        chain_cmd = (
            prev_val.get("command")
            if isinstance(prev_val, dict)
            and isinstance(prev_val.get("command"), str)
            and prev_val.get("command").strip()
            and "konsole-bridge" not in prev_val.get("command")
            else None
        )
        bridge_cmd = (
            f"{shlex.quote(str(bridge_dst))} --chain {shlex.quote(chain_cmd)}"
            if chain_cmd
            else shlex.quote(str(bridge_dst))
        )
        desired_title = {"type": "command", "command": bridge_cmd, "enabled": True}
        if cfg.get("title") != desired_title:
            cfg["title"] = desired_title
            settings_path.write_text(json.dumps(cfg, indent=2) + "\n")
        manifest["agy_settings"] = str(settings_path)
        print(
            "installed agy Konsole title bridge"
            + (" (chaining existing title command)" if chain_cmd else "")
            + " (restart agy instances to load it)"
        )

# Optional pi extensions: session tracker (used by restore) and agent status
# glyph in the tab title. Pi auto-discovers *.ts files in <agentDir>/extensions/.
if env["WITH_PI"] == "yes":
    ext_dir = Path(env["PI_AGENT_DIR"]) / "extensions"
    ext_dir.mkdir(parents=True, exist_ok=True)
    pi_installed = list(manifest.get("pi_extensions", []))
    for name, label in (("konsole-session-tracker.ts", "session tracker"),
                        ("konsole-agent-status.ts", "agent status")):
        dest = ext_dir / name
        shutil.copyfile(Path(env["REPO"]) / "pi" / name, dest)
        if str(dest) not in pi_installed:
            pi_installed.append(str(dest))
        print(f"installed pi {label} extension (run /reload or restart pi to load it)")
    manifest["pi_extensions"] = pi_installed

manifest_path.write_text(json.dumps(manifest, indent=2) + "\n")
PY

# --- Activate ---------------------------------------------------------------------
systemctl --user daemon-reload
systemctl --user enable konsole-state.timer >/dev/null 2>&1
systemctl --user restart konsole-state.timer >/dev/null 2>&1  # pick up a changed interval
say "save timer enabled (every 5 minutes)"
systemctl --user enable konsole-state-watch.service >/dev/null 2>&1
systemctl --user restart konsole-state-watch.service >/dev/null 2>&1 \
    || warn "logout watcher did not start; see: journalctl --user -u konsole-state-watch"
say "logout watcher enabled (saves when Plasma logs out, reboots or shuts down)"
"$BIN" save --quiet || true

say ""
say "Checking the system:"
"$BIN" doctor || warn "doctor reported problems (see FAIL lines above)"
say ""
say "Done. Windows are saved at logout and every 5 minutes, and restored at the next login."
say "Uninstall with: ${REPO}/uninstall.sh [--purge]"

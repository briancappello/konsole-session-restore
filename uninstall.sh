#!/usr/bin/env bash
# Remove konsole-session-restore, undoing exactly what install.sh recorded.
#
#   ./uninstall.sh [--purge]
#
# --purge also deletes saved snapshots (~/.local/state/konsole-state) and the
# opencode/agy/pi tracker state; without it they are kept.
set -euo pipefail

PURGE=no
[[ "${1:-}" == "--purge" ]] && PURGE=yes
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

STATE_ROOT="${XDG_STATE_HOME:-$HOME/.local/state}"
STATE="${STATE_ROOT}/konsole-state"
MANIFEST="${STATE}/install-manifest.json"
[[ -f "$MANIFEST" ]] || { echo "error: no install manifest at ${MANIFEST}; nothing to undo" >&2; exit 1; }

systemctl --user disable --now konsole-state.timer >/dev/null 2>&1 || true
systemctl --user disable --now konsole-state-watch.service >/dev/null 2>&1 || true

MANIFEST="$MANIFEST" python3 - <<'PY'
import json, os, re, shutil, subprocess
from pathlib import Path

m = json.loads(Path(os.environ["MANIFEST"]).read_text())
for f in m.get("files", []):
    Path(f).unlink(missing_ok=True)
    print(f"removed {f}")

added = set(m.get("exclude_apps_added", []))
if added:
    KSM = ["--file", "ksmserverrc", "--group", "General", "--key", "excludeApps"]
    current = subprocess.run(["kreadconfig6", *KSM], capture_output=True, text=True).stdout.strip()
    keep = [a for a in re.split(r"[,:]", current) if a and a not in added]
    subprocess.run(["kwriteconfig6", *KSM, ",".join(keep)], check=True)
    print("restored Plasma session-restore exclusions")

# Entries are [config file, plugin]: cli.json ("plugins") since opencode 2,
# tui.json ("plugin") in older manifests, which also used single keys.
entries = (list(m.get("opencode_config_entries", [])) + list(m.get("tui_json_entries", []))
           + ([m["tui_json_entry"]] if m.get("tui_json_entry") else []))
plugins = list(m.get("opencode_plugins", [])) + ([m["opencode_plugin"]] if m.get("opencode_plugin") else [])
for conf, plugin in entries:
    try:
        cfg = json.loads(Path(conf).read_text())
        for key in ("plugins", "plugin"):
            if plugin in cfg.get(key, []):
                cfg[key].remove(plugin)
                Path(conf).write_text(json.dumps(cfg, indent=2) + "\n")
                print(f"removed {plugin} entry from {conf}")
    except FileNotFoundError:
        pass
    except (OSError, ValueError):
        print(f"NOTE: remove \"{plugin}\" from {conf} by hand")
for plugin in plugins:
    if Path(plugin).is_dir():
        shutil.rmtree(plugin)
    else:
        Path(plugin).unlink(missing_ok=True)
    print(f"removed {plugin}")

agy_settings = m.get("agy_settings")
if agy_settings:
    spath = Path(agy_settings)
    try:
        cfg = json.loads(spath.read_text())
        cur_title = cfg.get("title") if isinstance(cfg, dict) else None
        if isinstance(cur_title, dict) and "konsole-bridge" in str(cur_title.get("command", "")):
            prev = m.get("agy_previous_title") or {}
            if prev.get("present"):
                cfg["title"] = prev.get("value")
            else:
                cfg.pop("title", None)
            spath.write_text(json.dumps(cfg, indent=2) + "\n")
            print(f"restored title setting in {spath}")
    except FileNotFoundError:
        pass
    except (OSError, ValueError):
        print(f"NOTE: remove konsole-bridge from {spath} by hand")
agy_bridge = m.get("agy_bridge")
if agy_bridge:
    Path(agy_bridge).unlink(missing_ok=True)
    print(f"removed {agy_bridge}")
for ext in m.get("pi_extensions", []):
    Path(ext).unlink(missing_ok=True)
    print(f"removed {ext}")
PY

systemctl --user daemon-reload
rm -f "$MANIFEST"
if [[ "$PURGE" == yes ]]; then
    rm -rf "$STATE" "${STATE_ROOT}/opencode-tui-sessions" "${STATE_ROOT}/agy-tui-sessions" "${STATE_ROOT}/pi-tui-sessions"
    echo "deleted saved snapshots"
else
    echo "kept saved snapshots in ${STATE} (use --purge to delete)"
fi
echo "Uninstalled. Running opencode/agy/pi instances keep their integration until restarted or reloaded."

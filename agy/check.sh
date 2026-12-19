#!/usr/bin/env bash
# Behavioral check for the agy (Antigravity CLI) Konsole bridge and konsole-state
# agy session resolution. Needs python3. Run: agy/check.sh
set -euo pipefail
repo=${1:-$(cd "$(dirname "$0")/.." && pwd)}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir "$work/bin" "$work/state"
cat > "$work/bin/qdbus6" <<'EOF'
#!/bin/sh
echo "$*" >> "$QDBUS_LOG"
if [ "$3" = tabTitleFormat ]; then
    # Simulate a stale glyph left behind by a prior crash.
    echo "🟢 %d : %n"
fi
exit 0
EOF
chmod +x "$work/bin/qdbus6"

REPO="$repo" QDBUS_LOG="$work/qdbus.log" XDG_STATE_HOME="$work/state" PATH="$work/bin:$PATH" \
KONSOLE_DBUS_SERVICE=org.kde.konsole-test KONSOLE_DBUS_SESSION=/Sessions/1 \
python3 - <<'PY'
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import time
from pathlib import Path

repo = Path(os.environ["REPO"])
bridge = repo / "agy/konsole-bridge"
qdbus_log = Path(os.environ["QDBUS_LOG"])
state_dir = Path(os.environ["XDG_STATE_HOME"]) / "agy-tui-sessions"


def log_lines():
    return qdbus_log.read_text().splitlines() if qdbus_log.exists() else []


def title_writes(tab=0):
    prefix = f"org.kde.konsole-test /Sessions/1 setTabTitleFormat {tab} "
    return [l[len(prefix):] for l in log_lines() if l.startswith(prefix)]


def last_title(tab=0):
    ws = title_writes(tab)
    return ws[-1] if ws else None


def fail(msg):
    print("FAIL:", msg, file=sys.stderr)
    if qdbus_log.exists():
        print(qdbus_log.read_text(), file=sys.stderr)
    sys.exit(1)


def send(pid, payload, extra_args=()):
    r = subprocess.run(
        [sys.executable, str(bridge), "--pid", str(pid), *extra_args],
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        check=True,
    )
    return r.stdout.rstrip("\n")


# Spawn a dummy long-lived process standing in for `agy`.
dummy = subprocess.Popen(["sleep", "60"])
try:
    pid = dummy.pid
    tracker = state_dir / f"{pid}.json"
    bridge_file = state_dir / f"{pid}.bridge.json"

    # 1. First write clears stale glyph and does not mark `initializing` as ran.
    out = send(pid, {"agent_state": "initializing", "conversation_id": "", "cwd": "/tmp/proj"})
    if last_title(0) != "%d : %n" or last_title(1) != "%d : %n":
        fail(f"first write should clear stale glyph, got {last_title(0)!r}")
    if out != "proj — agy":
        fail(f"unexpected default stdout title: {out!r}")
    if json.loads(tracker.read_text())["sessionID"] is not None:
        fail("empty conversation_id should record sessionID=None")

    # 2. Idle on a fresh session stays un-glyphed.
    send(pid, {"agent_state": "idle", "conversation_id": "conv-1", "cwd": "/tmp/proj"})
    if last_title(0) != "%d : %n":
        fail(f"fresh idle session should have no glyph, got {last_title(0)!r}")
    if json.loads(tracker.read_text())["sessionID"] != "conv-1":
        fail("tracker did not update to conv-1")

    # 3. Working and tool_use show yellow; duplicate state does not spam qdbus.
    send(pid, {"agent_state": "working", "conversation_id": "conv-1", "conversation_title": "Fix bug", "cwd": "/tmp/proj"})
    if last_title(0) != "🟡 %d : %n":
        fail(f"working should show yellow, got {last_title(0)!r}")
    writes_before = len(title_writes(0))
    out = send(pid, {"agent_state": "tool_use", "conversation_id": "conv-1", "conversation_title": "Fix bug", "cwd": "/tmp/proj"})
    if len(title_writes(0)) != writes_before:
        fail("unchanged glyph should skip redundant qdbus setTabTitleFormat calls")
    if out != "🟡 Fix bug":
        fail(f"expected conversation_title stdout, got {out!r}")

    # 4. Blocked states (reviewing, authenticating, error) show red.
    send(pid, {"agent_state": "reviewing", "conversation_id": "conv-1", "cwd": "/tmp/proj"})
    if last_title(0) != "🔴 %d : %n":
        fail(f"reviewing should show red, got {last_title(0)!r}")
    send(pid, {"agent_state": "working", "conversation_id": "conv-1", "cwd": "/tmp/proj"})
    if last_title(0) != "🟡 %d : %n":
        fail(f"returning to working should show yellow, got {last_title(0)!r}")
    send(pid, {"agent_state": "authenticating", "conversation_id": "conv-1", "cwd": "/tmp/proj"})
    if last_title(0) != "🔴 %d : %n":
        fail(f"authenticating should show red, got {last_title(0)!r}")

    # 5. Idle after work shows green (done).
    send(pid, {"agent_state": "idle", "conversation_id": "conv-1", "cwd": "/tmp/proj"})
    if last_title(0) != "🟢 %d : %n":
        fail(f"idle after work should show green, got {last_title(0)!r}")

    # 6. Background tasks & running subagents show blue, returning to green when done.
    send(pid, {"agent_state": "idle", "conversation_id": "conv-1", "task_count": 2, "cwd": "/tmp/proj"})
    if last_title(0) != "🔵 %d : %n":
        fail(f"idle with task_count > 0 should show blue, got {last_title(0)!r}")
    send(pid, {"agent_state": "idle", "conversation_id": "conv-1", "task_count": 0, "cwd": "/tmp/proj"})
    if last_title(0) != "🟢 %d : %n":
        fail(f"task_count=0 should return to green, got {last_title(0)!r}")
    send(pid, {"agent_state": "idle", "conversation_id": "conv-1", "subagents": [{"name": "s1", "status": "running"}], "cwd": "/tmp/proj"})
    if last_title(0) != "🔵 %d : %n":
        fail(f"running subagent should show blue, got {last_title(0)!r}")
    send(pid, {"agent_state": "idle", "conversation_id": "conv-1", "subagents": [{"name": "s1", "status": "completed"}], "cwd": "/tmp/proj"})
    if last_title(0) != "🟢 %d : %n":
        fail(f"completed subagent should return to green, got {last_title(0)!r}")

    # 7. Switching to another conversation updates tracker and resets glyph for unseen session.
    send(pid, {"agent_state": "idle", "conversation_id": "conv-2", "cwd": "/tmp/proj"})
    if last_title(0) != "%d : %n":
        fail(f"unseen conversation should clear glyph, got {last_title(0)!r}")
    if json.loads(tracker.read_text())["sessionID"] != "conv-2":
        fail("tracker did not update to conv-2")
    send(pid, {"agent_state": "idle", "conversation_id": "conv-1", "cwd": "/tmp/proj"})
    if last_title(0) != "🟢 %d : %n":
        fail(f"switching back to completed conv-1 should show green, got {last_title(0)!r}")

    # 8. --chain forwards stdin payload and emits chained stdout.
    chained = send(
        pid,
        {"agent_state": "idle", "conversation_id": "conv-1", "cwd": "/tmp/proj"},
        extra_args=("--chain", "python3 -c 'import json,sys; d=json.load(sys.stdin); print(\"custom:\" + d[\"conversation_id\"])'"),
    )
    if chained != "custom:conv-1":
        fail(f"--chain output mismatch: {chained!r}")

    # 9. Test konsole-state agy detection, argv parsing, relaunch command, resolution & verify.
    loader = importlib.machinery.SourceFileLoader("konsole_state", str(repo / "bin/konsole-state"))
    spec = importlib.util.spec_from_loader("konsole_state", loader)
    ks = importlib.util.module_from_spec(spec)
    loader.exec_module(ks)

    assert ks.is_agy(["agy"])
    assert ks.is_agy(["/home/u/.local/bin/agy", "--mode", "auto", "-r", "c1"])
    assert not ks.is_agy(["agy", "-p", "hello"])
    assert not ks.is_agy(["agy", "--print=hello"])
    assert not ks.is_agy(["agy", "conversations", "list"])
    assert not ks.is_agy(["agy", "acp"])
    assert not ks.is_agy(["agy", "--help"])
    assert not ks.is_agy(["agy", "server"])
    assert not ks.is_agy(["agy", "agentview"])
    assert not ks.is_agy(["agy", "login"])
    assert not ks.is_agy(["agy", "usage"])
    assert not ks.is_agy(["agy", "--hub"])
    assert not ks.is_agy(["agy", "--output-format", "json", "--print-timeout", "15s", "-p", "/usage"])
    assert not ks.is_agy(["opencode"])

    assert ks.agy_argv_session(["agy", "-r", "c1"]) == "c1"
    assert ks.agy_argv_session(["agy", "-rc2"]) == "c2"
    assert ks.agy_argv_session(["agy", "--resume=c3"]) == "c3"
    assert ks.agy_argv_session(["agy", "--conversation", "c4"]) == "c4"
    assert ks.agy_argv_session(["agy", "--continue"]) is None

    rebuilt = ks.agy_relaunch_argv(
        ["/usr/bin/agy", "--remote-agent", "--project", "p1", "--mode=plan", "-r", "old", "-i", "hi", "--new-project"],
        "new-id",
    )
    assert rebuilt == ["/usr/bin/agy", "--remote-agent", "--project", "p1", "--mode=plan", "--conversation", "new-id"], rebuilt

    t_bridge = {"cwd": "/tmp/proj", "profile": "Default"}
    t_argv = {"cwd": "/tmp/proj", "profile": "Default"}
    t_cont = {"cwd": "/tmp/proj", "profile": "Default"}
    t_pres = {"cwd": "/tmp/proj", "profile": "Default"}
    t_pres_child = {"cwd": "/tmp/proj", "profile": "Default"}
    pres_dir = Path(os.environ["XDG_STATE_HOME"]) / "agy-presence"
    pres_dir.mkdir()
    lock_p = pres_dir / "pres-root.lock"
    lock_c = pres_dir / "pres-child.lock"
    lock_p.touch()
    lock_c.touch()
    import sqlite3
    sum_db = Path(os.environ["XDG_STATE_HOME"]) / "conversation_summaries.db"
    with sqlite3.connect(sum_db) as db:
        db.execute("CREATE TABLE conversation_summaries (conversation_id text primary key, parent_conversation_id text not null default '')")
        db.execute("CREATE TABLE conversation_parents (conversation_id text primary key, parent_id text not null)")
        db.execute("INSERT INTO conversation_summaries VALUES ('pres-root', '')")
        db.execute("INSERT INTO conversation_summaries VALUES ('pres-child', 'pres-root')")
        db.commit()
    locks_file = Path(os.environ["XDG_STATE_HOME"]) / "locks"
    locks_file.write_text(
        f"1: FLOCK ADVISORY WRITE {pid} 00:00:{lock_p.stat().st_ino} 0 EOF\n"
        f"2: FLOCK ADVISORY WRITE 999997 00:00:{lock_p.stat().st_ino} 0 EOF\n"
        f"3: FLOCK ADVISORY WRITE 999996 00:00:{lock_c.stat().st_ino} 0 EOF\n"
    )
    ks.resolve_agy_tabs([
        (t_bridge, pid, ["agy", "--model", "pro"]),
        (t_pres, 999997, ["agy"]),
        (t_pres_child, 999996, ["agy"]),
        (t_argv, 999999, ["agy", "--resume", "from-argv"]),
        (t_cont, 999998, ["agy"]),
    ], quiet=True, presence_dir=pres_dir, db_path=sum_db, locks_path=str(locks_file))
    # Bridge tracker wins over presence lock when both exist.
    assert t_bridge["agy"] == {"session": "conv-1", "source": "bridge"}, t_bridge
    assert t_bridge["command"] == "agy --model pro --conversation conv-1" and t_bridge["autorun"] is True
    assert t_pres["agy"] == {"session": "pres-root", "source": "presence"}, t_pres
    assert t_pres["command"] == "agy --conversation pres-root" and t_pres["autorun"] is True
    assert t_pres_child["agy"] == {"session": "pres-root", "source": "presence"}, t_pres_child
    assert t_pres_child["command"] == "agy --conversation pres-root" and t_pres_child["autorun"] is True
    assert t_argv["agy"] == {"session": "from-argv", "source": "argv"}, t_argv
    assert t_argv["command"] == "agy --conversation from-argv" and t_argv["autorun"] is True
    assert t_cont["agy"] == {"session": None, "source": "continue"}, t_cont
    assert t_cont["command"] == "agy --continue" and t_cont["autorun"] is True

    # Verify accepts both exact bridge matches and --continue fallback tabs.
    exp_file = Path(os.environ["XDG_STATE_HOME"]) / "exp.json"
    act_file = Path(os.environ["XDG_STATE_HOME"]) / "act.json"
    exp_file.write_text(json.dumps({"windows": [{"tabs": [t_bridge, t_cont]}]}))
    t_cont_after = {**t_cont, "agy": {"session": "resumed-uuid", "source": "bridge"}}
    act_file.write_text(json.dumps({"windows": [{"tabs": [t_bridge, t_cont_after]}]}))
    assert ks.verify(exp_file, act_file) == 0

    # 10. Killing the dummy process triggers the detached reaper to restore title & clean files.
    dummy.terminate()
    dummy.wait(timeout=5)
    deadline = time.time() + 5.0
    while time.time() < deadline:
        if last_title(0) == "%d : %n" and last_title(1) == "%d : %n" and not tracker.exists() and not bridge_file.exists():
            break
        time.sleep(0.05)
    if last_title(0) != "%d : %n" or last_title(1) != "%d : %n":
        fail(f"reaper did not restore original tab formats (0={last_title(0)!r}, 1={last_title(1)!r})")
    if tracker.exists() or bridge_file.exists():
        fail("reaper did not remove tracker/bridge state files")
finally:
    if dummy.poll() is None:
        dummy.kill()
        dummy.wait()

print("ok")
PY

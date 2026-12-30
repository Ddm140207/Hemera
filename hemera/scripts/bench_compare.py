#!/usr/bin/env python3
"""Hemera vs local baselines - apples-to-apples comparison on one Linux host.

Measures, on the same machine in one run:
  - Hemera (Linux, durable per-event commits): single-event rounds, 50-event batch, daemon RSS
  - Raw process spawn floor: a trivial native binary (Blood hello if present, else /bin/true)
  - Naive "spawn an agent process per event" in Python with fsync'd JSON state
  - Resident Python actor worker with fsync'd JSON state per event (in-process actor library style)
  - Resident Python actor worker with SQLite WAL synchronous=FULL commit per event
  - Resident Python worker that only keeps state in memory (no persistence) - IPC floor
  - Docker container start (warm alpine image) as the container-per-event / sandbox baseline
  - Hemera cold Python process-adapter wake (from scripts/bench_portable.py pattern)

Run in WSL/Linux:  python3 scripts/bench_compare.py --out tests/bench-compare-linux.json
"""

import argparse
import json
import os
import platform
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)


def ms_now():
    return time.perf_counter() * 1000.0


def pct(values, q):
    if not values:
        return None
    s = sorted(values)
    if len(s) == 1:
        return s[0]
    idx = (len(s) - 1) * q
    lo = int(idx)
    hi = min(lo + 1, len(s) - 1)
    frac = idx - lo
    return s[lo] * (1 - frac) + s[hi] * frac


def summary_ms(values):
    if not values:
        return {}
    return {
        "n": len(values),
        "min_ms": min(values),
        "p50_ms": pct(values, 0.5),
        "p95_ms": pct(values, 0.95),
        "max_ms": max(values),
        "mean_ms": statistics.fmean(values),
    }


def rss_kb(pid):
    try:
        with open(f"/proc/{pid}/status", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1])
    except Exception:
        return None
    return None


def wait_ping(exe, root, deadline=15):
    end = time.time() + deadline
    while time.time() < end:
        r = subprocess.run([exe, "--root", root, "ping"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        if r.returncode == 0 and r.stdout.strip() == "pong":
            return True
        time.sleep(0.05)
    return False


def bench_hemera(repo, rounds=25, batch=50, do_python_adapter=True):
    exe = os.path.join(repo, "hemera")
    if not os.path.isfile(exe):
        return {"error": "hemera binary not found"}
    root = tempfile.mkdtemp(prefix="hemera-compare-")
    out = {}
    proc = None
    try:
        subprocess.run([exe, "--root", root, "init"], check=True, stdout=subprocess.DEVNULL)
        proc = subprocess.Popen([exe, "--root", root, "daemon"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if not wait_ping(exe, root):
            raise RuntimeError("daemon not ready")

        def H(args):
            return subprocess.run([exe, "--root", root] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=True)

        H(["actor", "create", "cmp-notes", "--adapter", "builtin:notes"])
        # single-event rounds: daemon-reported wake/checkpoint + CLI round-trip wall
        wake, cp, cli_wall = [], [], []
        for i in range(rounds):
            t0 = ms_now()
            H(["actor", "send", "cmp-notes", "--kind", "add", "--payload", json.dumps({"text": f"r{i}"})])
            t1 = ms_now()
            r = json.loads(H(["--json", "actor", "run", "cmp-notes"]).stdout)
            t2 = ms_now()
            wake.append(r["wake_us"] / 1000.0)
            cp.append(r["checkpoint_us"] / 1000.0)
            cli_wall.append((t2 - t0))
        out["hemera_single_event_rounds"] = {
            "rounds": rounds,
            "daemon_wake": summary_ms(wake),
            "daemon_checkpoint": summary_ms(cp),
            "cli_send_plus_run_wall": summary_ms(cli_wall),
        }
        # batch: 50 durable sends then one run
        H(["actor", "create", "cmp-batch", "--adapter", "builtin:notes"])
        t0 = ms_now()
        for i in range(batch):
            H(["actor", "send", "cmp-batch", "--kind", "add", "--payload", json.dumps({"text": f"b{i}"})])
        send_ms = ms_now() - t0
        t0 = ms_now()
        r = json.loads(H(["--json", "actor", "run", "cmp-batch"]).stdout)
        run_ms = ms_now() - t0
        out["hemera_batch"] = {
            "events": batch,
            "send_total_ms": send_ms,
            "send_ms_per_event": send_ms / batch,
            "run_total_ms": run_ms,
            "run_ms_per_event": run_ms / batch,
            "run_events_per_sec": batch / (run_ms / 1000.0),
            "processed": r["processed"],
        }
        # python adapter cold wake
        if do_python_adapter:
            adapter = os.path.join(repo, "adapters", "python_adapter.py")
            cmd = f"{sys.executable} {adapter}"
            H(["actor", "create", "cmp-py", "--adapter", "process", "--command", cmd, "--fidelity", "logical"])
            H(["actor", "send", "cmp-py", "--kind", "inc", "--payload", ""])
            H(["actor", "run", "cmp-py"])
            pw = []
            for i in range(10):
                H(["actor", "send", "cmp-py", "--kind", "inc", "--payload", json.dumps({"by": 1})])
                rr = json.loads(H(["--json", "actor", "run", "cmp-py"]).stdout)
                pw.append(rr["wake_us"] / 1000.0)
            out["hemera_python_adapter_cold"] = summary_ms(pw)
        # 1000 idle actors for RSS
        for i in range(1000):
            H(["actor", "create", f"idle{i:04d}", "--adapter", "builtin:counter"])
        time.sleep(0.2)
        out["daemon_rss_kb_after_1000_idle_actors"] = rss_kb(proc.pid)
        out["daemon_rss_kb_final"] = rss_kb(proc.pid)
    finally:
        if proc is not None:
            try:
                proc.kill()
                proc.wait(timeout=5)
            except Exception:
                pass
        shutil.rmtree(root, ignore_errors=True)
    out.pop("unused", None)
    return out


def bench_native_spawn(n=50):
    cand = ["/home/diego/bench1/bench1", "/home/diego/hello/hello", "/bin/true"]
    exe = next((p for p in cand if os.path.isfile(p) and os.access(p, os.X_OK)), "/bin/true")
    samples = []
    for _ in range(n):
        t0 = ms_now()
        subprocess.run([exe], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        samples.append(ms_now() - t0)
    return {"binary": exe, **summary_ms(samples)}


def bench_docker(n=10):
    if not shutil.which("docker"):
        return {"skipped": "docker not found"}
    try:
        r = subprocess.run(["docker", "image", "inspect", "alpine:3.20"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if r.returncode != 0:
            return {"skipped": "alpine:3.20 image not present"}
        samples = []
        for _ in range(n):
            t0 = ms_now()
            subprocess.run(["docker", "run", "--rm", "--network", "none", "alpine:3.20", "true"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
            samples.append(ms_now() - t0)
        return {"image": "alpine:3.20", "network": "none", **summary_ms(samples)}
    except Exception as exc:
        return {"skipped": f"docker run failed: {exc}"}


SPAWN_PER_EVENT = r'''
import json, os, sys, tempfile
state_path, text = sys.argv[1], sys.argv[2]
try:
    with open(state_path, "r", encoding="utf-8") as f:
        state = json.load(f)
except FileNotFoundError:
    state = {"notes": []}
state["notes"].append(text)
d = os.path.dirname(state_path)
fd, tmp = tempfile.mkstemp(dir=d)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(state, f)
    f.flush()
    os.fsync(f.fileno())
os.replace(tmp, state_path)
dfd = os.open(d, os.O_RDONLY)
os.fsync(dfd)
os.close(dfd)
print(len(state["notes"]))
'''

RESIDENT_WORKER = r'''
import json, os, sys, tempfile, sqlite3
mode = sys.argv[1]
state_path = sys.argv[2]
state = {"notes": []}
conn = None
if mode == "sqlite":
    conn = sqlite3.connect(state_path, isolation_level=None)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=FULL")
    conn.execute("CREATE TABLE IF NOT EXISTS notes(id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL)")
def durable_write():
    d = os.path.dirname(state_path)
    fd, tmp = tempfile.mkstemp(dir=d)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(state, f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, state_path)
    dfd = os.open(d, os.O_RDONLY)
    os.fsync(dfd)
    os.close(dfd)
sys.stdout.write("ready\n"); sys.stdout.flush()
for line in sys.stdin:
    msg = json.loads(line)
    state["notes"].append(msg["text"])
    if mode == "json":
        durable_write()
    elif mode == "sqlite":
        conn.execute("INSERT INTO notes(text) VALUES (?)", (msg["text"],))
    sys.stdout.write(json.dumps({"count": len(state["notes"])}) + "\n")
    sys.stdout.flush()
'''


def bench_python_resident(mode, repo, n=50):
    tmp = tempfile.mkdtemp(prefix="hemera-baseline-")
    script = os.path.join(tmp, "worker.py")
    with open(script, "w", encoding="utf-8") as f:
        f.write(RESIDENT_WORKER)
    state_path = os.path.join(tmp, "state.sqlite" if mode == "sqlite" else "state.json")
    proc = subprocess.Popen([sys.executable, script, mode, state_path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
    try:
        ready = proc.stdout.readline().strip()
        if ready != "ready":
            return {"error": "worker not ready"}
        samples = []
        for i in range(n):
            t0 = ms_now()
            proc.stdin.write(json.dumps({"text": f"e{i}"}) + "\n")
            proc.stdin.flush()
            proc.stdout.readline()
            samples.append(ms_now() - t0)
        rss = rss_kb(proc.pid)
    finally:
        try:
            proc.kill(); proc.wait(timeout=5)
        except Exception:
            pass
        shutil.rmtree(tmp, ignore_errors=True)
    return {"mode": mode, **summary_ms(samples), "worker_rss_kb": rss}


def bench_python_spawn(n=50):
    tmp = tempfile.mkdtemp(prefix="hemera-spawn-")
    script = os.path.join(tmp, "one.py")
    with open(script, "w", encoding="utf-8") as f:
        f.write(SPAWN_PER_EVENT)
    state = os.path.join(tmp, "state.json")
    samples = []
    try:
        for i in range(n):
            t0 = ms_now()
            subprocess.run([sys.executable, script, state, f"e{i}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
            samples.append(ms_now() - t0)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return {"spawn_per_event_python_fsync_json": summary_ms(samples)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", default=REPO)
    ap.add_argument("--out", default="")
    ap.add_argument("--rounds", type=int, default=25)
    ap.add_argument("--events", type=int, default=50)
    args = ap.parse_args()

    t_all = ms_now()
    res = {
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "environment": {
            "platform": platform.platform(),
            "cpu_count": os.cpu_count(),
            "python": platform.python_version(),
            "sqlite": sqlite3.sqlite_version,
        },
        "hemera": bench_hemera(args.repo, rounds=args.rounds, batch=args.events),
        "native_spawn": bench_native_spawn(),
        "docker_run": bench_docker(),
        "python_spawn_per_event": bench_python_spawn(),
        "python_resident_json_fsync": bench_python_resident("json", args.repo),
        "python_resident_sqlite_wal_full": bench_python_resident("sqlite", args.repo),
        "python_resident_memory_only": bench_python_resident("memory", args.repo),
    }
    res["total_wall_ms"] = ms_now() - t_all
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(res, f, indent=2)
    print(json.dumps(res, indent=2))


if __name__ == "__main__":
    main()

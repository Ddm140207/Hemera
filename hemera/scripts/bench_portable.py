#!/usr/bin/env python3
"""Hemera portable benchmark (Linux, macOS, Windows) - Python stdlib only.

Usage:
  python3 scripts/bench_portable.py --label linux   --out tests/bench-results-linux.json
  python  scripts\\bench_portable.py --label windows --out tests\\bench-results-windows.json

Measures the real CLI/daemon on a fresh temp data root:
  - binary size, CLI process startup
  - sequential actor creation
  - durable send throughput and notes batch run throughput
  - wake/checkpoint latency from the daemon's own --json fields
  - cold Python process-adapter invocations
  - daemon RSS (Linux /proc, macOS ps, Windows GetProcessMemoryInfo)
"""

import argparse
import ctypes
import json
import os
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)


def now_ms():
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


def summary(values):
    if not values:
        return {}
    return {
        "n": len(values),
        "min": min(values),
        "p50": pct(values, 0.5),
        "p95": pct(values, 0.95),
        "max": max(values),
        "mean": statistics.fmean(values),
    }


class Hemera:
    def __init__(self, exe, root, timeout=60):
        self.exe = exe
        self.root = root
        self.timeout = timeout
        self.proc = None

    def start_daemon(self):
        self.proc = subprocess.Popen(
            [self.exe, "--root", self.root, "daemon"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.time() + 15
        while time.time() < deadline:
            r = self.raw(["ping"])
            if r.returncode == 0 and r.stdout.strip() == "pong":
                return
            time.sleep(0.05)
        raise RuntimeError("daemon did not become ready")

    def stop_daemon(self):
        if self.proc is not None:
            try:
                self.proc.kill()
                self.proc.wait(timeout=10)
            except Exception:
                pass
            self.proc = None

    def raw(self, args):
        return subprocess.run(
            [self.exe, "--root", self.root] + args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=self.timeout,
        )

    def ok(self, args):
        r = self.raw(args)
        if r.returncode != 0:
            raise RuntimeError(f"hemera {' '.join(args)} failed ({r.returncode}): {r.stderr.strip() or r.stdout.strip()}")
        return r.stdout

    def ok_json(self, args):
        return json.loads(self.ok(["--json"] + args))

    def send(self, actor, kind, payload=""):
        return self.ok(["actor", "send", actor, "--kind", kind, "--payload", payload])

    def run(self, actor):
        return self.ok_json(["actor", "run", actor])


def daemon_rss_kb(pid):
    system = platform.system()
    try:
        if system == "Linux":
            with open(f"/proc/{pid}/status", "r", encoding="utf-8") as f:
                for line in f:
                    if line.startswith("VmRSS:"):
                        return int(line.split()[1])
            return None
        if system == "Darwin":
            out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip()
            return int(out) if out else None
        if system == "Windows":
            class PROCESS_MEMORY_COUNTERS(ctypes.Structure):
                _fields_ = [
                    ("cb", ctypes.c_uint32),
                    ("PageFaultCount", ctypes.c_uint32),
                    ("PeakWorkingSetSize", ctypes.c_size_t),
                    ("WorkingSetSize", ctypes.c_size_t),
                    ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                    ("PagefileUsage", ctypes.c_size_t),
                    ("PeakPagefileUsage", ctypes.c_size_t),
                ]

            kernel32 = ctypes.windll.kernel32
            psapi = ctypes.windll.psapi
            PROCESS_QUERY_INFORMATION = 0x0400
            PROCESS_VM_READ = 0x0010
            handle = kernel32.OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, False, int(pid))
            if not handle:
                return None
            try:
                pmc = PROCESS_MEMORY_COUNTERS()
                pmc.cb = ctypes.sizeof(PROCESS_MEMORY_COUNTERS)
                if psapi.GetProcessMemoryInfo(handle, ctypes.byref(pmc), pmc.cb):
                    return int(pmc.WorkingSetSize / 1024)
                return None
            finally:
                kernel32.CloseHandle(handle)
    except Exception:
        return None
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--hemera", default=os.path.join(REPO, "hemera.exe" if os.name == "nt" else "hemera"))
    ap.add_argument("--label", default=platform.system().lower())
    ap.add_argument("--out", default="")
    ap.add_argument("--actors", type=int, default=300)
    ap.add_argument("--events", type=int, default=200)
    ap.add_argument("--rounds", type=int, default=20)
    ap.add_argument("--py-invocations", type=int, default=10)
    ap.add_argument("--skip-python-adapter", action="store_true")
    args = ap.parse_args()

    exe = os.path.abspath(args.hemera)
    if not os.path.isfile(exe):
        raise SystemExit(f"hemera binary not found: {exe}")
    adapter = os.path.join(REPO, "adapters", "python_adapter.py")
    python_cmd = "python" if os.name == "nt" and shutil.which("python") else sys.executable

    root = tempfile.mkdtemp(prefix="hemera-bench-")
    h = Hemera(exe, root)
    result = {
        "label": args.label,
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "environment": {
            "platform": platform.platform(),
            "system": platform.system(),
            "machine": platform.machine(),
            "python": platform.python_version(),
            "cpu_count": os.cpu_count(),
        },
        "binary_bytes": os.path.getsize(exe),
        "hemera_version": None,
    }
    try:
        result["hemera_version"] = h.ok(["version"]).strip()
        h.ok(["init"])

        # CLI process startup (spawn + connect-free version command)
        startup = []
        for _ in range(20):
            t0 = now_ms()
            h.ok(["version"])
            startup.append((now_ms() - t0) * 1000.0)  # us
        result["cli_startup_us"] = summary(startup)

        h.start_daemon()

        # 1) Sequential actor creation
        t0 = now_ms()
        for i in range(args.actors):
            h.ok(["actor", "create", f"a{i:04d}", "--adapter", "builtin:counter"])
        total = now_ms() - t0
        result["create"] = {
            "count": args.actors,
            "total_ms": total,
            "avg_ms_per_actor": total / args.actors,
            "actors_per_sec": args.actors / (total / 1000.0),
        }
        result["daemon_rss_kb_after_create"] = daemon_rss_kb(h.proc.pid)

        # 2) Notes batch: N events sent individually, then one run
        h.ok(["actor", "create", "bench-notes", "--adapter", "builtin:notes"])
        t0 = now_ms()
        for i in range(args.events):
            h.send("bench-notes", "add", json.dumps({"text": f"note-{i}"}))
        send_ms = now_ms() - t0
        r = h.run("bench-notes")
        result["notes_batch"] = {
            "events": args.events,
            "send_ms": send_ms,
            "send_per_sec": args.events / (send_ms / 1000.0),
            "processed": r["processed"],
            "run_wall_ms": None,
            "wake_us": r["wake_us"],
            "checkpoint_us": r["checkpoint_us"],
        }
        # Re-run a same-size batch with wall timing around run only (fresh actor)
        h.ok(["actor", "create", "bench-batch", "--adapter", "builtin:notes"])
        for i in range(args.events):
            h.send("bench-batch", "add", json.dumps({"text": f"b-{i}"}))
        t0 = now_ms()
        rb = h.ok_json(["actor", "run", "bench-batch"])
        run_ms = now_ms() - t0
        result["notes_batch"]["run_wall_ms"] = run_ms
        result["notes_batch"]["run_events_per_sec_wall"] = args.events / (run_ms / 1000.0)
        result["notes_batch"]["second_run_wake_us"] = rb["wake_us"]
        result["notes_batch"]["second_run_checkpoint_us"] = rb["checkpoint_us"]

        # 3) Repeated rounds: 5 events per round, measure daemon-reported wake/checkpoint
        wake, cp = [], []
        for rd in range(args.rounds):
            for j in range(5):
                h.send("bench-notes", "add", json.dumps({"text": f"r{rd}-{j}"}))
            rr = h.run("bench-notes")
            wake.append(rr["wake_us"])
            cp.append(rr["checkpoint_us"])
        result["rounds"] = {"rounds": args.rounds, "events_per_round": 5, "wake_us": summary(wake), "checkpoint_us": summary(cp)}

        # 4) Python process adapter cold invocations
        if not args.skip_python_adapter and os.path.isfile(adapter):
            cmd = f"{python_cmd} {adapter}"
            h.ok(["actor", "create", "py-kv", "--adapter", "process", "--command", cmd, "--fidelity", "logical"])
            h.send("py-kv", "inc", "")
            h.run("py-kv")
            pw, pc = [], []
            for i in range(args.py_invocations):
                h.send("py-kv", "inc", json.dumps({"by": 1}))
                rr = h.run("py-kv")
                pw.append(rr["wake_us"])
                pc.append(rr["checkpoint_us"])
            result["python_adapter"] = {"invocations": args.py_invocations, "wake_us": summary(pw), "checkpoint_us": summary(pc)}
        result["daemon_rss_kb_final"] = daemon_rss_kb(h.proc.pid)
        result["total_wall_ms"] = None
    finally:
        h.stop_daemon()
        shutil.rmtree(root, ignore_errors=True)

    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(result, f, indent=2)
    printable = {k: v for k, v in result.items() if k not in ("environment",)}
    print(json.dumps(printable, indent=2))


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Hemera 10,000-event full benchmark (Linux, macOS, Windows).

Scenarios (10,000 events each, fresh data root):
  counter_10k         built-in counter: bulk send + run + verify + rerun + extra event
  notes_10k           built-in notes with growing state (10k notes) + list verify
  counter_10k_crash   bulk send 10k, kill -9 / hard terminate daemon, restart, run
  adapter_10k         Python process adapter (hemesandbox + Landlock/cgroup on Linux,
                      Job Object on Windows): 10k mixed inc/put/get events
  multi_actor_10k     100 counter actors x 100 events each = 10k events

Command:
  python3 scripts/bench_10k.py --out tests/bench-10k-linux.json
  python  scripts\\bench_10k.py --out tests\\bench-10k-windows.json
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
    i = (len(s) - 1) * q
    lo = int(i)
    hi = min(lo + 1, len(s) - 1)
    return s[lo] * (1 - (i - lo)) + s[hi] * (i - lo)


def summary(values):
    return {"n": len(values), "min": min(values), "p50": pct(values, 0.5), "p95": pct(values, 0.95), "max": max(values)}


def rss_kb(pid):
    if pid is None:
        return None
    try:
        if os.name == "nt":
            class PMC(ctypes.Structure):
                _fields_ = [("cb", ctypes.c_uint32), ("PageFaultCount", ctypes.c_uint32),
                            ("PeakWorkingSetSize", ctypes.c_size_t), ("WorkingSetSize", ctypes.c_size_t),
                            ("QuotaPeakPagedPoolUsage", ctypes.c_size_t), ("QuotaPagedPoolUsage", ctypes.c_size_t),
                            ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t), ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                            ("PagefileUsage", ctypes.c_size_t), ("PeakPagefileUsage", ctypes.c_size_t)]
            k32 = ctypes.windll.kernel32
            psapi = ctypes.windll.psapi
            h = k32.OpenProcess(0x0400 | 0x0010, False, int(pid))
            if not h:
                return None
            try:
                pmc = PMC()
                pmc.cb = ctypes.sizeof(PMC)
                if psapi.GetProcessMemoryInfo(h, ctypes.byref(pmc), pmc.cb):
                    return int(pmc.WorkingSetSize / 1024)
            finally:
                k32.CloseHandle(h)
            return None
        if platform.system() == "Darwin":
            out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip()
            return int(out) if out else None
        with open(f"/proc/{pid}/status", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1])
    except Exception:
        return None
    return None


def dir_size(path):
    total = 0
    for root, _, files in os.walk(path):
        for f in files:
            try:
                total += os.path.getsize(os.path.join(root, f))
            except OSError:
                pass
    return total


class Hemera:
    def __init__(self, exe, root):
        self.exe = exe
        self.root = root
        self.proc = None

    def start(self, settle=0.0):
        self.proc = subprocess.Popen([self.exe, "--root", self.root, "daemon"], cwd=REPO,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        end = time.time() + 25
        while time.time() < end:
            try:
                r = subprocess.run([self.exe, "--root", self.root, "ping"], stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, text=True, timeout=3)
                if r.returncode == 0 and r.stdout.strip() == "pong":
                    if settle:
                        time.sleep(settle)
                    return
            except Exception:
                pass
            time.sleep(0.05)
        raise RuntimeError("daemon did not start")

    def stop(self, hard=False):
        if self.proc is not None:
            try:
                if hard:
                    self.proc.kill()
                else:
                    self.proc.terminate()
                self.proc.wait(timeout=15)
            except Exception:
                pass
            self.proc = None

    def run(self, args, timeout=900):
        t0 = now_ms()
        r = subprocess.run([self.exe, "--root", self.root] + args, cwd=REPO, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, text=True, timeout=timeout)
        return r, now_ms() - t0

    def ok(self, args, timeout=900):
        r, wall = self.run(args, timeout)
        if r.returncode != 0:
            raise RuntimeError(f"hemera {' '.join(args[:4])} failed ({r.returncode}): {(r.stderr or r.stdout)[:500]}")
        return r.stdout, wall

    def ok_json(self, args, timeout=900):
        out, wall = self.ok(["--json"] + args, timeout)
        return json.loads(out), wall


def write_events(path, lines):
    t0 = now_ms()
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        for line in lines:
            f.write(line + "\n")
    return now_ms() - t0


def sizes(root, name):
    out = {"data_dir_bytes": dir_size(root)}
    for fn in ["mailbox.log", "journal.log", "meta.json", "workspace/notes.json"]:
        p = os.path.join(root, "actors", name, fn)
        if os.path.exists(p):
            out["size_" + fn.replace("/", "_")] = os.path.getsize(p)
    return out


def scenario_counter(exe, count, evdir):
    root = tempfile.mkdtemp(prefix="hemera-10k-counter-")
    h = Hemera(exe, root)
    evfile = os.path.join(evdir, f"counter-{count}.tsv")
    res = {"scenario": "counter_10k", "events": count}
    try:
        gen = write_events(evfile, ['inc\t{"by":1}'] * count)
        h.ok(["init"])
        h.start()
        h.ok(["actor", "create", "big", "--adapter", "builtin:counter"])
        _, send_ms = h.ok(["actor", "send-batch", "big", "--file", evfile])
        run, run_ms = h.ok_json(["actor", "run", "big"])
        ins, ins_ms = h.ok_json(["actor", "inspect", "big"])
        run2, run2_ms = h.ok_json(["actor", "run", "big"])
        _, single_ms = h.ok(["actor", "send", "big", "--kind", "inc", "--payload", '{"by":5}'])
        run3, run3_ms = h.ok_json(["actor", "run", "big"])
        res.update({
            "generate_file_ms": gen, "events_file_bytes": os.path.getsize(evfile),
            "send_batch_ms": send_ms, "send_events_per_sec": count / (send_ms / 1000.0),
            "run_ms": run_ms, "run_events_per_sec": count / (run_ms / 1000.0),
            "wake_us": run["wake_us"], "checkpoint_us": run["checkpoint_us"], "processed": run["processed"],
            "reply": run["reply"], "daemon_rss_kb_after_send": rss_kb(h.proc.pid),
            "daemon_rss_kb_after_run": rss_kb(h.proc.pid),
            "inspect_ms": ins_ms, "inspect": {"status": ins["status"], "pending": ins["pending_events"], "events_processed": ins["events_processed"], "state_bytes": ins["state_bytes"]},
            "second_run_ms": run2_ms, "second_run_processed": run2["processed"],
            "single_send_ms": single_ms, "run_after_single_ms": run3_ms, "run_after_single_reply": run3["reply"],
            "correct": (run["processed"] == count and json.loads(run["reply"])["count"] == count
                        and ins["pending_events"] == 0 and ins["events_processed"] == count
                        and run2["processed"] == 0 and run3["processed"] == 1
                        and json.loads(run3["reply"])["count"] == count + 5),
        })
        res.update(sizes(root, "big"))
    finally:
        h.stop()
        shutil.rmtree(root, ignore_errors=True)
        try: os.remove(evfile)
        except OSError: pass
    return res


def scenario_notes(exe, count, evdir):
    root = tempfile.mkdtemp(prefix="hemera-10k-notes-")
    h = Hemera(exe, root)
    evfile = os.path.join(evdir, f"notes-{count}.tsv")
    res = {"scenario": "notes_10k", "events": count}
    try:
        gen = write_events(evfile, ['add\t{"text":"note-%06d"}' % i for i in range(count)])
        h.ok(["init"])
        h.start()
        h.ok(["actor", "create", "notes", "--adapter", "builtin:notes"])
        _, send_ms = h.ok(["actor", "send-batch", "notes", "--file", evfile])
        run, run_ms = h.ok_json(["actor", "run", "notes"])
        h.ok(["actor", "send", "notes", "--kind", "list"])
        lst, list_ms = h.ok_json(["actor", "run", "notes"])
        notes = json.loads(lst["reply"])["notes"]
        run2, run2_ms = h.ok_json(["actor", "run", "notes"])
        ins, ins_ms = h.ok_json(["actor", "inspect", "notes"])
        res.update({
            "generate_file_ms": gen, "events_file_bytes": os.path.getsize(evfile),
            "send_batch_ms": send_ms, "send_events_per_sec": count / (send_ms / 1000.0),
            "run_ms": run_ms, "run_events_per_sec": count / (run_ms / 1000.0),
            "wake_us": run["wake_us"], "checkpoint_us": run["checkpoint_us"], "processed": run["processed"],
            "reply": run["reply"], "state_bytes": run["processed_bytes"],
            "daemon_rss_kb_after_send": rss_kb(h.proc.pid), "daemon_rss_kb_after_run": rss_kb(h.proc.pid),
            "list_verify_ms": list_ms, "list_count": len(notes), "list_unique": len(set(notes)),
            "list_reply_bytes": len(lst["reply"]), "list_first": notes[0] if notes else None, "list_last": notes[-1] if notes else None,
            "second_run_ms": run2_ms, "second_run_processed": run2["processed"],
            "inspect_ms": ins_ms, "inspect": {"status": ins["status"], "pending": ins["pending_events"], "events_processed": ins["events_processed"], "state_bytes": ins["state_bytes"]},
            "correct": (run["processed"] == count and len(notes) == count and len(set(notes)) == count
                        and notes[0] == "note-000000" and notes[-1] == f"note-{count-1:06d}"
                        and run2["processed"] == 0 and ins["pending_events"] == 0),
        })
        res.update(sizes(root, "notes"))
    finally:
        h.stop()
        shutil.rmtree(root, ignore_errors=True)
        try: os.remove(evfile)
        except OSError: pass
    return res


def scenario_crash(exe, count, evdir):
    root = tempfile.mkdtemp(prefix="hemera-10k-crash-")
    h = Hemera(exe, root)
    evfile = os.path.join(evdir, f"crash-{count}.tsv")
    res = {"scenario": "counter_10k_crash", "events": count}
    try:
        write_events(evfile, ['inc\t{"by":1}'] * count)
        h.ok(["init"])
        h.start()
        h.ok(["actor", "create", "big", "--adapter", "builtin:counter"])
        _, send_ms = h.ok(["actor", "send-batch", "big", "--file", evfile])
        h.stop(hard=True)
        time.sleep(0.3)
        h.start()
        run, run_ms = h.ok_json(["actor", "run", "big"])
        run2, run2_ms = h.ok_json(["actor", "run", "big"])
        res.update({"send_batch_ms": send_ms, "run_after_restart_ms": run_ms, "run_after_restart_events_per_sec": count / (run_ms / 1000.0),
                    "processed": run["processed"], "reply": run["reply"], "wake_us": run["wake_us"], "checkpoint_us": run["checkpoint_us"],
                    "second_run_processed": run2["processed"],
                    "correct": run["processed"] == count and json.loads(run["reply"])["count"] == count and run2["processed"] == 0})
    finally:
        h.stop()
        shutil.rmtree(root, ignore_errors=True)
        try: os.remove(evfile)
        except OSError: pass
    return res


def scenario_adapter(exe, count, evdir, python_cmd):
    root = tempfile.mkdtemp(prefix="hemera-10k-adapter-")
    h = Hemera(exe, root)
    adapter = os.path.join(REPO, "adapters", "python_adapter.py")
    evfile = os.path.join(evdir, f"adapter-{count}.tsv")
    res = {"scenario": "adapter_10k", "events": count}
    try:
        lines = []
        for i in range(count):
            m = i % 4
            if m == 0:
                lines.append('inc\t{"by":1}')
            elif m == 1:
                lines.append('put\t{"key":"k%d","value":"v%d"}' % (i % 500, i))
            elif m == 2:
                lines.append('get\t{"key":"k%d"}' % (i % 500))
            else:
                lines.append('inc\t{"by":2}')
        gen = write_events(evfile, lines)
        expected_count = 2500 * 1 + 2500 * 2  # i%4==0 -> +1, i%4==3 -> +2
        h.ok(["init"])
        h.start()
        cmd = f"{python_cmd} {adapter}"
        h.ok(["actor", "create", "py", "--adapter", "process", "--command", cmd, "--fidelity", "logical"])
        _, send_ms = h.ok(["actor", "send-batch", "py", "--file", evfile])
        run, run_ms = h.ok_json(["actor", "run", "py"])
        ins, ins_ms = h.ok_json(["actor", "inspect", "py"])
        run2, run2_ms = h.ok_json(["actor", "run", "py"])
        # Warm second batch: exercises the warm adapter pool (Linux) - the same
        # sandboxed worker handles another full 10k batch without cold startup.
        _, warm_send_ms = h.ok(["actor", "send-batch", "py", "--file", evfile])
        wrun, warm_run_ms = h.ok_json(["actor", "run", "py"])
        wrep = json.loads(wrun["reply"])
        rep = json.loads(run["reply"])
        res.update({
            "generate_file_ms": gen, "events_file_bytes": os.path.getsize(evfile),
            "send_batch_ms": send_ms, "send_events_per_sec": count / (send_ms / 1000.0),
            "run_ms": run_ms, "run_events_per_sec": count / (run_ms / 1000.0),
            "wake_us": run["wake_us"], "checkpoint_us": run["checkpoint_us"], "processed": run["processed"],
            "reply": run["reply"], "expected_count": expected_count,
            "daemon_rss_kb_after_run": rss_kb(h.proc.pid),
            "inspect_ms": ins_ms, "inspect": {"status": ins["status"], "events_processed": ins["events_processed"], "last_error": ins["last_error"]},
            "second_run_ms": run2_ms, "second_run_processed": run2["processed"],
            "warm_send_ms": warm_send_ms,
            "warm_run_ms": warm_run_ms, "warm_events_per_sec": count / (warm_run_ms / 1000.0),
            "warm_wake_us": wrun["wake_us"], "warm_checkpoint_us": wrun["checkpoint_us"],
            "warm_processed": wrun["processed"], "warm_reply": wrun["reply"],
            "correct": run["processed"] == count and rep.get("count") == expected_count and rep.get("value") is None
                        and run2["processed"] == 0 and ins["last_error"] == ""
                        and wrun["processed"] == count and wrep.get("count") == expected_count * 2,
        })
        res.update(sizes(root, "py"))
    finally:
        h.stop()
        shutil.rmtree(root, ignore_errors=True)
        try: os.remove(evfile)
        except OSError: pass
    return res


def scenario_multi(exe, count, evdir, actors=100):
    per = count // actors
    root = tempfile.mkdtemp(prefix="hemera-10k-multi-")
    h = Hemera(exe, root)
    evfile = os.path.join(evdir, f"multi-{per}.tsv")
    res = {"scenario": "multi_actor_10k", "events": per * actors, "actors": actors, "events_per_actor": per}
    try:
        write_events(evfile, ['inc\t{"by":1}'] * per)
        h.ok(["init"])
        h.start()
        # Daemon-side batch create (one RPC) and multi-actor batch send (one RPC).
        multi_evfile = os.path.join(evdir, f"multi-all-{per}.tsv")
        with open(multi_evfile, "w", encoding="utf-8", newline="\n") as f:
            for a in range(actors):
                f.write(f'c{a}\tinc\t{{"by":1}}\n' * per)
        t0 = now_ms()
        h.ok(["actors", "create-batch", "c", "--count", str(actors), "--adapter", "builtin:counter"])
        create_ms = now_ms() - t0
        t0 = now_ms()
        h.ok(["actors", "send-batch", multi_evfile])
        send_ms = now_ms() - t0
        try:
            os.remove(multi_evfile)
        except OSError:
            pass
        # Single daemon-side batch call (new): run every actor with pending work in one RPC.
        t0 = now_ms()
        rr, run_ms = h.ok_json(["run-all"])
        processed = sum(x["processed"] for x in rr)
        replies = [x["reply"] for x in rr if x["processed"] > 0]
        last_reply = replies[-1] if replies else None
        res.update({
            "create_ms": create_ms, "create_ms_per_actor": create_ms / actors,
            "send_ms": send_ms, "send_events_per_sec": (per * actors) / (send_ms / 1000.0),
            "run_ms": run_ms, "run_events_per_sec": (per * actors) / (run_ms / 1000.0),
            "processed": processed, "actors_with_work": len(replies), "last_reply": last_reply,
            "daemon_rss_kb_final": rss_kb(h.proc.pid),
            "correct": processed == per * actors and len(replies) == actors and all(json.loads(x)["count"] == per for x in replies),
        })
        res.update(sizes(root, "c0"))
    finally:
        h.stop()
        shutil.rmtree(root, ignore_errors=True)
        try: os.remove(evfile)
        except OSError: pass
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--hemera", default=os.path.join(REPO, "hemera.exe" if os.name == "nt" else "hemera"))
    ap.add_argument("--label", default=platform.system().lower())
    ap.add_argument("--count", type=int, default=10000)
    ap.add_argument("--out", default="")
    ap.add_argument("--skip-adapter", action="store_true")
    args = ap.parse_args()
    exe = os.path.abspath(args.hemera)
    if not os.path.isfile(exe):
        raise SystemExit(f"hemera binary not found: {exe}")
    python_cmd = "python" if os.name == "nt" and shutil.which("python") else sys.executable
    evdir = tempfile.mkdtemp(prefix="hemera-10k-events-")
    t_all = now_ms()
    results = {
        "label": args.label, "count": args.count,
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "environment": {"platform": platform.platform(), "system": platform.system(), "machine": platform.machine(),
                        "python": platform.python_version(), "cpu_count": os.cpu_count()},
        "binary_bytes": os.path.getsize(exe),
        "hemera_version": subprocess.run([exe, "version"], capture_output=True, text=True).stdout.strip(),
        "counter_10k": scenario_counter(exe, args.count, evdir),
        "notes_10k": scenario_notes(exe, args.count, evdir),
        "counter_10k_crash": scenario_crash(exe, args.count, evdir),
        "adapter_10k": {"skipped": True} if args.skip_adapter else scenario_adapter(exe, args.count, evdir, python_cmd),
        "multi_actor_10k": scenario_multi(exe, args.count, evdir),
    }
    results["total_wall_ms"] = now_ms() - t_all
    shutil.rmtree(evdir, ignore_errors=True)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(results, f, indent=2)
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Hemera 100,000-event stress benchmark and correctness test (Linux/WSL).

Runs three scenarios on fresh data roots:
  A. counter_100k         - 100k `inc` events sent in bulk, one run, inspect, second run, one extra event
  B. notes_100k           - 100k `add` events with growing state (1.4 MB state), list verification
  C. counter_100k_crash   - 100k queued events, daemon killed -9 before run, restart + run

Prints a summary and writes JSON to --out (default tests/bench-100k-linux.json).
"""

import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)


def ms_now():
    return time.perf_counter() * 1000.0


def pct(v, q):
    if not v:
        return None
    s = sorted(v)
    if len(s) == 1:
        return s[0]
    i = (len(s) - 1) * q
    lo = int(i)
    hi = min(lo + 1, len(s) - 1)
    return s[lo] * (1 - (i - lo)) + s[hi] * (i - lo)


def rss_kb(pid):
    try:
        for line in open(f"/proc/{pid}/status", encoding="utf-8"):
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

    def start(self):
        self.proc = subprocess.Popen([self.exe, "--root", self.root, "daemon"],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        end = time.time() + 20
        while time.time() < end:
            try:
                r = subprocess.run([self.exe, "--root", self.root, "ping"],
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2)
                if r.returncode == 0 and r.stdout.strip() == "pong":
                    return
            except Exception:
                pass
            time.sleep(0.05)
        raise RuntimeError("daemon did not start")

    def stop(self, hard=False):
        if self.proc is not None:
            try:
                self.proc.kill() if hard else self.proc.terminate()
                self.proc.wait(timeout=10)
            except Exception:
                pass
            self.proc = None

    def run(self, args, timeout=600):
        t0 = ms_now()
        r = subprocess.run([self.exe, "--root", self.root] + args, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, text=True, timeout=timeout)
        return r, ms_now() - t0

    def ok(self, args, timeout=600):
        r, wall = self.run(args, timeout)
        if r.returncode != 0:
            raise RuntimeError(f"hemera {' '.join(args[:4])} failed ({r.returncode}): {(r.stderr or r.stdout)[:400]}")
        return r.stdout, wall

    def ok_json(self, args, timeout=600):
        out, wall = self.ok(["--json"] + args, timeout)
        return json.loads(out), wall


def make_events(path, kind, count, template):
    t0 = ms_now()
    with open(path, "w", encoding="utf-8") as f:
        for i in range(count):
            f.write(f"{kind}\t{template(i)}\n")
    return ms_now() - t0


def run_scenario_counter(exe, count):
    root = tempfile.mkdtemp(prefix="hemera-100k-counter-")
    res = {"scenario": "counter_100k", "events": count, "root": root}
    h = Hemera(exe, root)
    evfile = os.path.join(tempfile.gettempdir(), f"hemera-events-counter-{count}.tsv")
    try:
        gen_ms = make_events(evfile, "inc", count, lambda i: '{"by":1}')
        res["generate_file_ms"] = gen_ms
        res["events_file_bytes"] = os.path.getsize(evfile)
        h.ok(["init"])
        h.start()
        h.ok(["actor", "create", "big", "--adapter", "builtin:counter"])
        out, send_ms = h.ok(["actor", "send-batch", "big", "--file", evfile])
        res["send_batch"] = {"wall_ms": send_ms, "events_per_sec": count / (send_ms / 1000.0), "output": out.strip(),
                             "daemon_rss_kb_after_send": rss_kb(h.proc.pid)}
        run, run_ms = h.ok_json(["actor", "run", "big"], timeout=900)
        res["run"] = {"wall_ms": run_ms, "events_per_sec": count / (run_ms / 1000.0), "processed": run["processed"],
                      "wake_us": run["wake_us"], "checkpoint_us": run["checkpoint_us"], "reply": run["reply"],
                      "daemon_rss_kb_after_run": rss_kb(h.proc.pid)}
        ins, ins_ms = h.ok_json(["actor", "inspect", "big"])
        res["inspect"] = {"wall_ms": ins_ms, "status": ins["status"], "pending": ins["pending_events"],
                          "events_processed": ins["events_processed"], "state_bytes": ins["state_bytes"],
                          "generation": ins["generation"]}
        run2, run2_ms = h.ok_json(["actor", "run", "big"])
        res["second_run"] = {"wall_ms": run2_ms, "processed": run2["processed"]}
        # one more single event after a huge mailbox (sequence allocation + replay correctness)
        out, send1_ms = h.ok(["actor", "send", "big", "--kind", "inc", "--payload", '{"by":5}'])
        res["single_send_after_100k"] = {"wall_ms": send1_ms, "output": out.strip()}
        run3, run3_ms = h.ok_json(["actor", "run", "big"])
        res["run_after_single"] = {"wall_ms": run3_ms, "processed": run3["processed"], "reply": run3["reply"]}
        res["correct"] = (run["processed"] == count and json.loads(run["reply"])["count"] == count
                          and ins["pending_events"] == 0 and ins["events_processed"] == count
                          and run2["processed"] == 0 and run3["processed"] == 1
                          and json.loads(run3["reply"])["count"] == count + 5)
        res["correct_expected"] = f"count={count} then 0 then count={count + 5}"
        res["data_dir_bytes"] = dir_size(root)
        for fn in ["mailbox.log", "journal.log", "meta.json"]:
            p = os.path.join(root, "actors", "big", fn)
            res[f"size_{fn}"] = os.path.getsize(p) if os.path.exists(p) else None
    finally:
        h.stop()
        shutil.rmtree(root, ignore_errors=True)
        try:
            os.remove(evfile)
        except OSError:
            pass
    return res


def run_scenario_notes(exe, count):
    root = tempfile.mkdtemp(prefix="hemera-100k-notes-")
    res = {"scenario": "notes_100k", "events": count, "root": root}
    h = Hemera(exe, root)
    evfile = os.path.join(tempfile.gettempdir(), f"hemera-events-notes-{count}.tsv")
    try:
        gen_ms = make_events(evfile, "add", count, lambda i: json.dumps({"text": f"note-{i:06d}"}))
        res["generate_file_ms"] = gen_ms
        res["events_file_bytes"] = os.path.getsize(evfile)
        h.ok(["init"])
        h.start()
        h.ok(["actor", "create", "notes", "--adapter", "builtin:notes"])
        out, send_ms = h.ok(["actor", "send-batch", "notes", "--file", evfile])
        res["send_batch"] = {"wall_ms": send_ms, "events_per_sec": count / (send_ms / 1000.0),
                             "daemon_rss_kb_after_send": rss_kb(h.proc.pid)}
        run, run_ms = h.ok_json(["actor", "run", "notes"], timeout=900)
        res["run"] = {"wall_ms": run_ms, "events_per_sec": count / (run_ms / 1000.0), "processed": run["processed"],
                      "wake_us": run["wake_us"], "checkpoint_us": run["checkpoint_us"], "reply": run["reply"],
                      "state_bytes": run["processed_bytes"], "daemon_rss_kb_after_run": rss_kb(h.proc.pid)}
        h.ok(["actor", "send", "notes", "--kind", "list"])
        lst, list_ms = h.ok_json(["actor", "run", "notes"], timeout=900)
        notes = json.loads(lst["reply"])["notes"]
        res["list_verify"] = {"wall_ms": list_ms, "count": len(notes), "first": notes[0], "last": notes[-1],
                              "unique": len(set(notes)), "reply_bytes": len(lst["reply"])}
        run2, run2_ms = h.ok_json(["actor", "run", "notes"])
        res["second_run"] = {"wall_ms": run2_ms, "processed": run2["processed"]}
        ins, ins_ms = h.ok_json(["actor", "inspect", "notes"])
        res["inspect"] = {"wall_ms": ins_ms, "status": ins["status"], "pending": ins["pending_events"],
                          "events_processed": ins["events_processed"], "state_bytes": ins["state_bytes"]}
        res["correct"] = (run["processed"] == count and len(notes) == count and len(set(notes)) == count
                          and notes[0] == "note-000000" and notes[-1] == f"note-{count-1:06d}"
                          and run2["processed"] == 0 and ins["pending_events"] == 0)
        res["data_dir_bytes"] = dir_size(root)
        for fn in ["mailbox.log", "journal.log", "meta.json", "workspace/notes.json"]:
            p = os.path.join(root, "actors", "notes", fn)
            res[f"size_{fn}"] = os.path.getsize(p) if os.path.exists(p) else None
    finally:
        h.stop()
        shutil.rmtree(root, ignore_errors=True)
        try:
            os.remove(evfile)
        except OSError:
            pass
    return res


def run_scenario_crash(exe, count):
    root = tempfile.mkdtemp(prefix="hemera-100k-crash-")
    res = {"scenario": "counter_100k_crash", "events": count, "root": root}
    h = Hemera(exe, root)
    evfile = os.path.join(tempfile.gettempdir(), f"hemera-events-crash-{count}.tsv")
    try:
        make_events(evfile, "inc", count, lambda i: '{"by":1}')
        h.ok(["init"])
        h.start()
        h.ok(["actor", "create", "big", "--adapter", "builtin:counter"])
        out, send_ms = h.ok(["actor", "send-batch", "big", "--file", evfile])
        res["send_batch_ms"] = send_ms
        h.stop(hard=True)  # kill -9 after durable send, before run
        time.sleep(0.3)
        h.start()
        run, run_ms = h.ok_json(["actor", "run", "big"], timeout=900)
        res["run_after_restart"] = {"wall_ms": run_ms, "processed": run["processed"], "reply": run["reply"],
                                    "wake_us": run["wake_us"], "checkpoint_us": run["checkpoint_us"]}
        run2, _ = h.ok_json(["actor", "run", "big"])
        res["second_run_processed"] = run2["processed"]
        res["correct"] = (run["processed"] == count and json.loads(run["reply"])["count"] == count and run2["processed"] == 0)
    finally:
        h.stop()
        shutil.rmtree(root, ignore_errors=True)
        try:
            os.remove(evfile)
        except OSError:
            pass
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--hemera", default=os.path.join(REPO, "hemera"))
    ap.add_argument("--count", type=int, default=100000)
    ap.add_argument("--out", default="")
    ap.add_argument("--skip-notes", action="store_true")
    args = ap.parse_args()
    exe = os.path.abspath(args.hemera)
    t_all = ms_now()
    results = {
        "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "count": args.count,
        "platform": os.uname().sysname + " " + os.uname().release,
        "counter_100k": run_scenario_counter(exe, args.count),
    }
    if not args.skip_notes:
        results["notes_100k"] = run_scenario_notes(exe, args.count)
    results["counter_100k_crash"] = run_scenario_crash(exe, args.count)
    results["total_wall_ms"] = ms_now() - t_all
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(results, f, indent=2)
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()

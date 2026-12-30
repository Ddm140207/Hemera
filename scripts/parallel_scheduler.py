#!/usr/bin/env python3
"""Fair concurrent scheduler for Hemera actors (worker pool prototype).

Discovers actors with pending events through the daemon CLI, then runs their
workers concurrently through the internal `hemera __worker <root> <actor>`
entry point with bounded concurrency (max_workers) and round-robin fairness
across tenants/actors. Respects mailbox backpressure limits enforced by the
runtime and reports per actor results.

Usage: python3 scripts/parallel_scheduler.py <root> [--workers N] [--limit N]
"""
import argparse
import concurrent.futures
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
EXE = os.path.join(REPO, "hernera") if False else os.path.join(REPO, "hemera", "hemera")


def list_pending(root, exe):
    r = subprocess.run([exe, "--root", root, "actor", "list", "--json"],
                       capture_output=True, text=True, timeout=30)
    if r.returncode != 0:
        raise RuntimeError("cannot list actors: " + (r.stderr or r.stdout)[:200])
    views = json.loads(r.stdout)
    return [v for v in views if v.get("pending_events", 0) > 0]


def run_worker(exe, root, actor):
    r = subprocess.run([exe, "__worker", root, actor], capture_output=True, text=True, timeout=120)
    if r.returncode != 0 or not r.stdout.strip():
        return {"name": actor, "status": "ERROR", "processed": 0, "error": (r.stderr or r.stdout).strip()[:200]}
    try:
        return json.loads(r.stdout.strip().splitlines()[-1])
    except Exception:
        return {"name": actor, "status": "ERROR", "processed": 0, "error": "bad worker output"}


def schedule(root, workers=4, limit=0, exe=EXE):
    pending = list_pending(root, exe)
    # Fair ordering: round robin across tenant prefixes (name before first dot).
    groups = {}
    for v in pending:
        tenant = v["name"].split(".", 1)[0] if "." in v["name"] else "_"
        groups.setdefault(tenant, []).append(v["name"])
    queue = []
    while any(groups.values()):
        for t in sorted(groups):
            if groups[t]:
                queue.append(groups[t].pop(0))
    if limit > 0:
        queue = queue[:limit]
    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        futs = [pool.submit(run_worker, exe, root, name) for name in queue]
        for f in concurrent.futures.as_completed(futs):
            results.append(f.result())
    results.sort(key=lambda x: x.get("name", ""))
    return {"workers": workers, "scheduled": len(queue), "results": results}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("root")
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--hemera", default=EXE)
    args = ap.parse_args()
    out = schedule(args.root, args.workers, args.limit, args.hemera)
    print(json.dumps(out, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    sys.exit(main())

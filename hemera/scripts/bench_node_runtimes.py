#!/usr/bin/env python3
"""Final runtime comparison: Hemera (Blood runtime) vs Node.js v22 actor kernel
(same workload as kernel_blood/kernel_rust/kernel_python), plus Blood/Rust/Python
kernel references from tests/bench-languages-linux.json and full Hemera runtime
numbers from tests/bench-10k-linux.json.

Run inside WSL/Linux with Node.js available (NODE_BIN or /tmp/nodejs/bin/node):
  NODE_BIN=/tmp/nodejs/bin/node python3 scripts/bench_node_runtimes.py \
      --out tests/bench-runtimes-linux.json
"""
import argparse
import json
import os
import platform
import shutil
import statistics
import subprocess
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
NODE_KERNEL = os.path.join(REPO, "comparisons", "kernel_node", "kernel.js")


def pct(vals, q):
    if not vals:
        return None
    s = sorted(vals)
    if len(s) == 1:
        return s[0]
    i = (len(s) - 1) * q
    lo = int(i)
    hi = min(lo + 1, len(s) - 1)
    return s[lo] * (1 - (i - lo)) + s[hi] * (i - lo)


def summ(vals):
    return {"n": len(vals), "p50": pct(vals, 0.5), "p95": pct(vals, 0.95),
            "min": min(vals), "max": max(vals), "mean": statistics.fmean(vals)}


def find_node():
    for cand in (os.environ.get("NODE_BIN", ""), "/tmp/nodejs/bin/node", shutil.which("node") or ""):
        if cand and os.path.isfile(cand):
            return cand
    raise SystemExit("node binary not found (set NODE_BIN)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="")
    ap.add_argument("--reps-10k", type=int, default=12)
    ap.add_argument("--reps-100k", type=int, default=6)
    args = ap.parse_args()
    node = find_node()
    tmp = tempfile.mkdtemp(prefix="hemera-node-bench-")
    results = {}
    versions = {}
    try:
        r = subprocess.run([node, "--version"], capture_output=True, text=True)
        versions["node"] = r.stdout.strip()
        versions["hemmera_blood"] = "Blood 0.0.27 runtime"
        events = {}
        for count in (10000, 100000):
            for mode in ("counter", "notes"):
                p = os.path.join(tmp, f"{mode}_{count}.tsv")
                with open(p, "w", encoding="utf-8", newline="\n") as f:
                    if mode == "counter":
                        f.write("inc\t1\n" * count)
                    else:
                        for i in range(count):
                            f.write("add\tnote-%06d\n" % i)
                events[(mode, count)] = p
        for count in (10000, 100000):
            reps = args.reps_10k if count == 10000 else args.reps_100k
            for mode in ("counter", "notes"):
                for sync in (True, False):
                    inner, outer, startup = [], [], []
                    out_bytes = None
                    for _ in range(reps):
                        od = tempfile.mkdtemp(prefix="nout-", dir=tmp)
                        env = dict(os.environ)
                        if not sync:
                            env["KERNEL_NOSYNC"] = "1"
                        t0 = time.perf_counter()
                        r = subprocess.run([node, NODE_KERNEL, mode, events[(mode, count)], od],
                                           capture_output=True, text=True, env=env, timeout=120)
                        wall = (time.perf_counter() - t0) * 1000.0
                        if r.returncode != 0:
                            raise RuntimeError("node kernel failed: " + r.stderr[:300])
                        res = json.loads(r.stdout.strip())
                        inner.append(res["elapsed_us"] / 1000.0)
                        outer.append(wall)
                        startup.append(wall - res["elapsed_us"] / 1000.0)
                        out_bytes = res["output_bytes"]
                        with open(os.path.join(od, "meta.json"), "r", encoding="utf-8") as f:
                            meta = f.read()
                        if len(meta.encode("utf-8")) != out_bytes or res["events"] != count:
                            raise RuntimeError("node kernel output mismatch")
                        if mode == "counter" and meta != '{"count":%d}' % count:
                            raise RuntimeError("node counter mismatch")
                        if mode == "notes" and (not meta.startswith('{"notes":["note-000000"') or
                                                not meta.endswith('"note-%06d"]}' % (count - 1))):
                            raise RuntimeError("node notes mismatch")
                        shutil.rmtree(od, ignore_errors=True)
                    key = f"node_{mode}_{count}_{'sync' if sync else 'nosync'}"
                    results[key] = {
                        "lang": "node", "mode": mode, "events": count, "sync": sync, "reps": reps,
                        "inner_ms": summ(inner), "outer_wall_ms": summ(outer),
                        "startup_overhead_ms": summ(startup), "output_bytes": out_bytes, "correct": True,
                        "events_per_sec_inner_p50": count / (pct(inner, 0.5) / 1000.0),
                    }
                    print(f"{key:36s} inner_p50={pct(inner,0.5):8.3f} ms outer_p50={pct(outer,0.5):8.3f} ms "
                          f"ev/s={count/(pct(inner,0.5)/1000.0):12.0f}")
        refs = {}
        for name, path in (("languages", "tests/bench-languages-linux.json"),
                           ("hemera_10k", "tests/bench-10k-linux.json")):
            fp = os.path.join(REPO, path)
            if os.path.exists(fp):
                refs[name] = json.load(open(fp, "r", encoding="utf-8"))
        out = {
            "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "environment": {"platform": platform.platform(), "cpu_count": os.cpu_count(),
                            "python": platform.python_version(), "node": versions["node"]},
            "node_kernel": results, "references": refs,
        }
        if args.out:
            with open(args.out, "w", encoding="utf-8") as f:
                json.dump(out, f, indent=2)
        print("wrote", args.out)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()

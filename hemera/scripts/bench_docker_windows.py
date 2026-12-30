#!/usr/bin/env python3
"""Docker Desktop baseline benchmark on the Windows host (pair with Windows
Hemera numbers from tests/bench-10k-windows.json). Measures warm-image container
startup, a durable state append+sync inside a container, and Python-in-Docker
cold startup. Run from Windows: python scripts/bench_docker_windows.py --out tests/bench-docker-windows.json"""
import argparse
import json
import platform
import shutil
import statistics
import subprocess
import time

def pct(vals, q):
    s = sorted(vals)
    if len(s) == 1:
        return s[0]
    i = (len(s) - 1) * q
    lo = int(i)
    hi = min(lo + 1, len(s) - 1)
    return s[lo] * (1 - (i - lo)) + s[hi] * (i - lo)

def bench(cmd, reps):
    inner = []
    for _ in range(reps):
        t0 = time.perf_counter()
        r = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=180)
        dt = (time.perf_counter() - t0) * 1000.0
        if r.returncode != 0:
            raise RuntimeError(f"{cmd[:4]} failed: {r.stderr[:300]!r}")
        inner.append(dt)
    return {"n": len(inner), "p50": pct(inner, 0.5), "p95": pct(inner, 0.95), "min": min(inner), "max": max(inner),
            "mean": statistics.fmean(inner)}

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="tests/bench-docker-windows.json")
    ap.add_argument("--reps", type=int, default=10)
    args = ap.parse_args()
    if not shutil.which("docker"):
        raise SystemExit("docker not found")
    out = {"timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "environment": {"platform": platform.platform(), "python": platform.python_version()},
           "docker_version": subprocess.run(["docker", "version", "--format", "{{.Server.Version}}"], capture_output=True, text=True).stdout.strip(),
           "benches": {}}
    durable_sh = (
        "printf '{\"count\":10000}' > /tmp/meta.tmp && mv /tmp/meta.tmp /tmp/meta.json && "
        "printf '{\"count\":10000}\\n' >> /tmp/journal.log && sync && cat /tmp/meta.json >/dev/null"
    )
    cases = {
        "docker_alpine_true": ["docker", "run", "--rm", "--network", "none", "alpine:3.20", "true"],
        "docker_alpine_durable_state": ["docker", "run", "--rm", "--network", "none", "alpine:3.20", "sh", "-c", durable_sh],
        "docker_python_cold": ["docker", "run", "--rm", "--network", "none", "python:3.12-alpine", "python", "-c", "print(1)"],
    }
    for name, cmd in cases.items():
        try:
            r = bench(cmd, args.reps)
            out["benches"][name] = r
            print(f"{name:32s} p50={r['p50']:7.1f} ms p95={r['p95']:7.1f} ms")
        except Exception as e:
            out["benches"][name] = {"error": str(e)}
            print(name, "ERROR", e)
    with open(args.out, "w", encoding="utf-8") as f:
        json.dump(out, f, indent=2)
    print("wrote", args.out)

if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Blood vs Rust vs Python - identical actor-kernel workload benchmark (Linux/WSL).

Workload (same source logic in comparisons/kernel_{blood,rust,python}):
  read N events from a TSV file (kind<TAB>value), apply to counter or notes state,
  encode the state JSON, append it to journal.log (fdatasync, or KERNEL_NOSYNC=1),
  write meta.json via temp + rename. Prints inner elapsed microseconds as JSON.

Measures for each (lang, mode, count, sync/nosync):
  inner elapsed ms (from program), outer wall ms, process startup overhead, RSS,
  build time, binary size.

Run inside WSL/Linux:
  export PATH="$HOME/blood:$HOME/.cargo/bin:$HOME/bin:$PATH"
  export BLOOD_CC="$HOME/bin/blood-cc"
  python3 scripts/bench_languages.py --out tests/bench-languages-linux.json
"""
import argparse
import json
import os
import platform
import resource
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
COMP = os.path.join(REPO, "comparisons")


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


def summ(values):
    if not values:
        return {}
    return {"n": len(values), "min": min(values), "p50": pct(values, 0.5), "p95": pct(values, 0.95),
            "max": max(values), "mean": statistics.fmean(values)}


def run_capture(cmd, env=None, cwd=None, timeout=600):
    t0 = time.perf_counter()
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env, cwd=cwd, timeout=timeout)
    wall_ms = (time.perf_counter() - t0) * 1000.0
    return r, wall_ms


def loc(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return sum(1 for _ in f)
    except OSError:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="")
    ap.add_argument("--reps-10k", type=int, default=12)
    ap.add_argument("--reps-100k", type=int, default=6)
    args = ap.parse_args()

    build_dir = tempfile.mkdtemp(prefix="hemera-lang-build-")
    work_dir = tempfile.mkdtemp(prefix="hemera-lang-work-")
    env = dict(os.environ)
    env.setdefault("PATH", os.path.expanduser("~/.cargo/bin") + ":" + os.path.expanduser("~/blood") + ":" + os.path.expanduser("~/bin") + ":" + os.environ.get("PATH", ""))
    env.setdefault("BLOOD_CC", os.path.expanduser("~/bin/blood-cc"))
    linker = env["BLOOD_CC"]

    builds = {}
    try:
        # --- Build measurement ---
        blood_bin = os.path.join(build_dir, "kernel_blood")
        r, wall = run_capture(["blood", "build", "-o", blood_bin], env=env, cwd=os.path.join(COMP, "kernel_blood"))
        if r.returncode != 0:
            raise RuntimeError("blood build failed: " + (r.stderr or r.stdout)[:500])
        builds["blood"] = {"build_ms": wall, "binary_bytes": os.path.getsize(blood_bin), "loc": loc(os.path.join(COMP, "kernel_blood", "main.blood"))}

        rust_bin = os.path.join(build_dir, "kernel_rust")
        r, wall = run_capture(["rustc", "-O", "-C", "strip=symbols", "-C", f"linker={linker}", "-o", rust_bin,
                               os.path.join(COMP, "kernel_rust", "main.rs")], env=env)
        if r.returncode != 0:
            raise RuntimeError("rustc failed: " + (r.stderr or r.stdout)[:500])
        builds["rust"] = {"build_ms": wall, "binary_bytes": os.path.getsize(rust_bin), "loc": loc(os.path.join(COMP, "kernel_rust", "main.rs"))}

        py_script = os.path.join(COMP, "kernel_python", "kernel.py")
        builds["python"] = {"build_ms": 0.0, "binary_bytes": os.path.getsize(py_script), "loc": loc(py_script),
                            "note": "interpreted: script size only; interpreter is the system python3"}

        versions = {}
        r, _ = run_capture(["blood", "--version"], env=env)
        versions["blood"] = r.stdout.strip()
        r, _ = run_capture(["rustc", "--version"], env=env)
        versions["rust"] = r.stdout.strip()
        versions["python"] = platform.python_version()

        cmds = {
            "blood": [blood_bin],
            "rust": [rust_bin],
            "python": [sys.executable, py_script],
        }

        # --- Generate event files ---
        events = {}
        for count in (10000, 100000):
            for mode in ("counter", "notes"):
                p = os.path.join(work_dir, f"{mode}_{count}.tsv")
                with open(p, "w", encoding="utf-8", newline="\n") as f:
                    if mode == "counter":
                        f.write("inc\t1\n" * count)
                    else:
                        for i in range(count):
                            f.write("add\tnote-%06d\n" % i)
                events[(mode, count)] = p

        results = {}
        for count in (10000, 100000):
            reps = args.reps_10k if count == 10000 else args.reps_100k
            for mode in ("counter", "notes"):
                evfile = events[(mode, count)]
                for sync in (True, False):
                    for lang in ("blood", "rust", "python"):
                        inner = []
                        outer = []
                        rss_list = []
                        out_bytes = None
                        ok = True
                        for _ in range(reps):
                            od = tempfile.mkdtemp(prefix="hemera-kout-", dir=work_dir)
                            run_env = dict(env)
                            if not sync:
                                run_env["KERNEL_NOSYNC"] = "1"
                            before = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
                            r, wall = run_capture(cmds[lang] + [mode, evfile, od], env=run_env)
                            after = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
                            if r.returncode != 0:
                                ok = False
                                raise RuntimeError(f"{lang} {mode} {count} failed: {r.stderr[:200]}")
                            res = json.loads(r.stdout.strip())
                            inner.append(res["elapsed_us"] / 1000.0)
                            outer.append(wall)
                            out_bytes = res["output_bytes"]
                            # correctness check: meta.json equals expected
                            with open(os.path.join(od, "meta.json"), "r", encoding="utf-8") as f:
                                meta = f.read()
                            if len(meta.encode("utf-8")) != out_bytes or res["events"] != count:
                                ok = False
                            if mode == "counter" and meta != '{"count":%d}' % count:
                                ok = False
                            if mode == "notes" and (not meta.startswith('{"notes":["note-000000"') or not meta.endswith('"note-%06d"]}' % (count - 1))):
                                ok = False
                            shutil.rmtree(od, ignore_errors=True)
                        key = f"{lang}_{mode}_{count}_{'sync' if sync else 'nosync'}"
                        results[key] = {
                            "lang": lang, "mode": mode, "events": count, "sync": sync, "reps": reps,
                            "inner_ms": summ(inner), "outer_wall_ms": summ(outer),
                            "startup_overhead_ms": summ([o - i for o, i in zip(outer, inner)]),
                            "max_child_rss_kb_delta_peak": after - before if reps else None,
                            "output_bytes": out_bytes, "correct": ok,
                            "events_per_sec_inner_p50": count / (pct(inner, 0.5) / 1000.0),
                        }
        out = {
            "timestamp_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "environment": {"platform": platform.platform(), "cpu_count": os.cpu_count(),
                            "python": platform.python_version(), "task": "actor-kernel workload (parse TSV events, apply state, encode JSON, append journal [+fdatasync], atomic meta snapshot)"},
            "versions": versions, "builds": builds, "results": results,
        }
        if args.out:
            with open(args.out, "w", encoding="utf-8") as f:
                json.dump(out, f, indent=2)
        # print concise summary
        print(f"builds: blood {builds['blood']} | rust {builds['rust']} | python {builds['python']}")
        print(f"{'key':38s} {'inner_p50':>10s} {'inner_p95':>10s} {'outer_p50':>10s} {'startup_ms':>10s} {'ev/s':>12s}")
        for k, v in results.items():
            print(f"{k:38s} {v['inner_ms']['p50']:10.3f} {v['inner_ms']['p95']:10.3f} {v['outer_wall_ms']['p50']:10.3f} {v['startup_overhead_ms']['p50']:10.3f} {v['events_per_sec_inner_p50']:12.0f}")
    finally:
        shutil.rmtree(build_dir, ignore_errors=True)
        shutil.rmtree(work_dir, ignore_errors=True)


if __name__ == "__main__":
    main()

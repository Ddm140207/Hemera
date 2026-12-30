#!/usr/bin/env python3
"""Language benchmark kernel: same workload as kernel_blood and kernel_rust.
Reads N events from a TSV file (kind<TAB>value), applies counter/notes state,
appends state JSON to journal.log + fdatasync, writes meta.json via temp+rename
(no fsync). Prints a one-line JSON result to stdout."""
import json
import os
import sys
import time


def main():
    if len(sys.argv) < 4:
        print("usage: python kernel.py <counter|notes> <events.tsv> <outdir>", file=sys.stderr)
        return 2
    mode, evpath, outdir = sys.argv[1], sys.argv[2], sys.argv[3]
    t0 = time.perf_counter()
    with open(evpath, "r", encoding="utf-8") as f:
        text = f.read()
    value = 0
    notes = []
    count = 0
    for line in text.split("\n"):
        if not line:
            continue
        tab = line.find("\t")
        if tab < 0:
            continue
        v = line[tab + 1:].strip()
        count += 1
        if mode == "counter":
            value += int(v)
        else:
            notes.append(v)
    if mode == "counter":
        state = '{"count":%d}' % value
    else:
        state = json.dumps({"notes": notes}, ensure_ascii=False, separators=(",", ":"))
    fd = os.open(os.path.join(outdir, "journal.log"), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    try:
        os.write(fd, (state + "\n").encode("utf-8"))
        if os.environ.get("KERNEL_NOSYNC") != "1":
            os.fdatasync(fd)
    finally:
        os.close(fd)
    tmp = os.path.join(outdir, "meta.json.tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(state)
    os.replace(tmp, os.path.join(outdir, "meta.json"))
    elapsed_us = int((time.perf_counter() - t0) * 1_000_000)
    print(json.dumps({"lang": "python", "mode": mode, "events": count, "elapsed_us": elapsed_us, "output_bytes": len(state.encode("utf-8"))}))
    return 0


if __name__ == "__main__":
    sys.exit(main())

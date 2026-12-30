#!/usr/bin/env python3
"""End to end test for the Hemera Python SDK."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
EXE = os.path.join(REPO, "hemera", "hemera")
sys.path.insert(0, HERE)
from hemera_sdk import HemeraClient, HemeraError  # noqa: E402

PASS = 0
FAIL = 0

def check(name, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1
        print("PASS:", name)
    else:
        FAIL += 1
        print("FAIL:", name, detail)

def main():
    root = tempfile.mkdtemp(prefix="hemera_sdk_test_")
    proc = None
    try:
        subprocess.run([EXE, "--root", root, "init"], check=True, stdout=subprocess.DEVNULL)
        proc = subprocess.Popen([EXE, "--root", root, "daemon"],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        h = HemeraClient(root)
        for _ in range(100):
            try:
                if h.ping() == "pong":
                    break
            except Exception:
                time.sleep(0.05)
        check("SDK ping", h.ping() == "pong")
        created = h.create("counter1", adapter="builtin:counter")
        check("SDK create actor", created.get("name") == "counter1")
        res = h.send_batch("counter1", [("inc", {"by": 5}), ("emit", {"event": "paid", "amount": 10})])
        check("SDK send_batch", res["queued"] == 2)
        run = h.run("counter1")
        check("SDK run", run["processed"] == 2 and json.loads(run["reply"]) == {"emitted": True})
        ob = h.outbox("counter1")
        check("SDK outbox deterministic key", len(ob) == 1 and ob[0]["idempotency_key"] == "counter1:2:0" and ob[0]["status"] == "pending")
        ack = h.ack_outbox("counter1", ob[0]["id"])
        check("SDK outbox ack", ack["acked"] == ob[0]["id"] and h.outbox("counter1")[0]["status"] == "done")
        # Large request + large reply through chunked transport (300 KB payload)
        h.create("notes1", adapter="builtin:notes")
        big = "A" * 300000
        h.send_batch("notes1", [("add", {"text": big})])
        r2 = h.run("notes1")
        rep = json.loads(r2["reply"])
        check("SDK chunked request and reply 300 KB", rep.get("count") == 1 and len(rep.get("added", "")) == 300000)
        # Batch multi actor
        cb = h.create_batch("w", 5, adapter="builtin:counter")
        check("SDK actors create_batch", cb.get("created") == 5)
        sm = h.send_many([(f"w{i}", "inc", {"by": i + 1}) for i in range(5)])
        check("SDK actors send_many", sm["queued"] == 5)
        rr = h.run_all()
        counts = sorted(json.loads(x["reply"])["count"] for x in rr if x["processed"] > 0)
        check("SDK run_all", counts == [1, 2, 3, 4, 5], counts)
        # Timers
        h.create("echo1", adapter="builtin:echo")
        h.schedule("echo1", 0, kind="tick", payload='{"t":1}')
        h.tick()
        r3 = h.run("echo1")
        check("SDK timer fires", r3["processed"] == 1 and json.loads(r3["reply"]) == {"t": 1}, r3)
        # Admin verify / gc / metrics / doctor
        v = h.verify()
        check("SDK verify clean", v.get("ok") is True and v.get("errors") == 0, v)
        g = h.gc()
        check("SDK gc returns counters", "removed" in g and "total_before" in g)
        check("SDK metrics JSON", "actors" in h.metrics())
        # Error mapping: unknown actor raises HemeraError with server code
        try:
            h.inspect("does_not_exist")
            check("SDK error mapping", False)
        except HemeraError as e:
            check("SDK error mapping", e.code == "E_NOT_FOUND", e.code)
        print(f"SDK SUMMARY: passed={PASS} failed={FAIL}")
        return 0 if FAIL == 0 else 1
    finally:
        if proc is not None:
            proc.kill()
            proc.wait(timeout=5)
        shutil.rmtree(root, ignore_errors=True)

if __name__ == "__main__":
    sys.exit(main())

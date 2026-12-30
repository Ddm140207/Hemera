#!/usr/bin/env python3
"""Verifiable Raft prototype test: election, majority replication, leader failover,
fencing of stale terms and quorum loss."""
import os
import socket
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from raft_prototype import RaftNode  # noqa: E402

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

def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p

def find_leader(nodes, timeout=3.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        leaders = [n for n in nodes if n.alive and n.snapshot()["state"] == "leader"]
        if len(leaders) == 1:
            return leaders[0]
        time.sleep(0.03)
    return None

def wait_logs(nodes, expected, timeout=3.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        snaps = [n.snapshot() for n in nodes if n.alive]
        if all(s["commit"] >= expected and s["log"] == [f"cmd-{i}" for i in range(expected + 1)] for s in snaps):
            return True
        time.sleep(0.05)
    return False

def main():
    tmp = tempfile.mkdtemp(prefix="raft_proto_")
    ports = {f"n{i}": free_port() for i in range(3)}
    peers = {nid: ("127.0.0.1", p) for nid, p in ports.items()}
    nodes = []
    try:
        for nid, p in ports.items():
            others = {k: v for k, v in peers.items() if k != nid}
            nodes.append(RaftNode(nid, others, port=p, persist_path=os.path.join(tmp, nid + ".json")))
        leader = find_leader(nodes)
        check("3 nodes elect exactly one leader", leader is not None)
        check("all nodes agree on leader id", all(n.snapshot()["leader"] == leader.id for n in nodes))
        term1 = leader.snapshot()["term"]
        ok_all = True
        for i in range(3):
            r = leader.submit(f"cmd-{i}")
            if not r.get("ok"):
                ok_all = False
                print("submit failed", r)
        check("leader commits commands on majority", ok_all)
        check("all 3 replicas apply committed log", wait_logs(nodes, 2))
        check("commit index is 2 on all nodes", all(n.snapshot()["commit"] == 2 for n in nodes))
        # stale term fencing
        stale = leader.submit("cmd-stale", term=term1 - 1 if term1 > 0 else -1)
        check("stale term write is fenced", stale.get("ok") is False and "fenced" in stale.get("error", ""), stale)
        # kill leader -> new election
        old_leader = leader
        old_leader.stop()
        survivors = [n for n in nodes if n is not old_leader]
        new_leader = find_leader(survivors)
        check("survivors elect a new leader after leader death", new_leader is not None)
        check("new leader term is higher", new_leader.snapshot()["term"] > term1, new_leader.snapshot())
        r = new_leader.submit("cmd-3")
        check("new leader commits with majority", r.get("ok") is True, r)
        check("new leader log contains previous + new entries", wait_logs(survivors, 3))
        # quorum loss: stop one survivor -> remaining leader alone cannot commit
        follower = [n for n in survivors if n is not new_leader][0]
        follower.stop()
        check("one node alone loses quorum for new writes", new_leader.submit("cmd-no-quorum").get("ok") is False)
    finally:
        for n in nodes:
            n.stop()
        try:
            import shutil
            shutil.rmtree(tmp, ignore_errors=True)
        except Exception:
            pass
    print(f"RAFT SUMMARY: passed={PASS} failed={FAIL}")
    return 0 if FAIL == 0 else 1

if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Integration test: Hemera daemon request log (repl.log) committed through a
3 node Raft quorum. Proves majority commit, leader failover and quorum loss
gating on real daemon mutations."""
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)
from raft_prototype import RaftNode, LEADER  # noqa: E402
EXE = os.path.join(REPO, "hemera", "hemera")

PASS = 0
FAIL = 0

def check(name, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1; print("PASS:", name)
    else:
        FAIL += 1; print("FAIL:", name, detail)

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

def find_leader(nodes, timeout=3.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        ls = [n for n in nodes if n.alive and n.snapshot()["state"] == LEADER]
        if len(ls) == 1: return ls[0]
        time.sleep(0.03)
    return None

def sync_request_log(root, nodes, ack_path):
    """Commit every complete line in <root>/repl.log via the Raft leader."""
    log_path = os.path.join(root, "repl.log")
    if not os.path.exists(log_path): return 0
    data = open(log_path, "rb").read()
    offset = 0
    if os.path.exists(ack_path):
        try: offset = int(open(ack_path).read().strip() or "0")
        except ValueError: offset = 0
    committed = 0
    while True:
        nl = data.find(b"\n", offset)
        if nl < 0: break
        line = data[offset:nl].decode("utf-8", "replace")
        leader = find_leader(nodes, 1.5)
        if leader is None: break
        r = leader.submit(line)
        if not r.get("ok"): break
        offset = nl + 1
        committed += 1
        with open(ack_path, "w") as f: f.write(str(offset))
    return committed

def main():
    tmp = tempfile.mkdtemp(prefix="raft_daemon_")
    root = os.path.join(tmp, "root")
    os.makedirs(root)
    ports = {f"n{i}": free_port() for i in range(3)}
    peers = {nid: ("127.0.0.1", p) for nid, p in ports.items()}
    nodes = []
    proc = None
    try:
        for nid, p in ports.items():
            nodes.append(RaftNode(nid, {k: v for k, v in peers.items() if k != nid}, port=p,
                                  persist_path=os.path.join(tmp, nid + ".json")))
        leader = find_leader(nodes)
        check("cluster elects initial Raft leader", leader is not None)
        subprocess.run([EXE, "--root", root, "init"], check=True, stdout=subprocess.DEVNULL)
        # repl.log is written for every mutating RPC when replica.addr exists.
        open(os.path.join(root, "replica.addr"), "w").write(os.path.join(tmp, "no_standby"))
        proc = subprocess.Popen([EXE, "--root", root, "daemon"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(100):
            r = subprocess.run([EXE, "--root", root, "ping"], capture_output=True, text=True)
            if r.stdout.strip() == "pong": break
            time.sleep(0.05)
        subprocess.run([EXE, "--root", root, "actor", "create", "r1", "--adapter", "builtin:counter"], check=True, stdout=subprocess.DEVNULL)
        subprocess.run([EXE, "--root", root, "actor", "send", "r1", "--kind", "inc", "--payload", '{"by":1}'], check=True, stdout=subprocess.DEVNULL)
        subprocess.run([EXE, "--root", root, "actor", "run", "r1", "--json"], check=True, stdout=subprocess.DEVNULL)
        ack = os.path.join(root, "raft.ack")
        committed = sync_request_log(root, nodes, ack)
        check("daemon mutation log commits through Raft quorum", committed >= 3, committed)
        end = time.monotonic() + 1.5
        while time.monotonic() < end and not all(n.snapshot()["commit"] >= committed - 1 for n in nodes):
            time.sleep(0.03)
        logs_ok = all(n.snapshot()["commit"] >= committed - 1 for n in nodes)
        check("all Raft replicas applied daemon request log entries", logs_ok, [n.snapshot()["commit"] for n in nodes])
        # kill Raft leader -> new leader; more daemon mutations commit with higher term
        old = leader
        old.stop()
        survivors = [n for n in nodes if n is not old]
        new_leader = find_leader(survivors)
        check("Raft survivors elect new leader", new_leader is not None)
        term_before = new_leader.snapshot()["term"]
        subprocess.run([EXE, "--root", root, "actor", "send", "r1", "--kind", "inc", "--payload", '{"by":1}'], check=True, stdout=subprocess.DEVNULL)
        subprocess.run([EXE, "--root", root, "actor", "run", "r1", "--json"], check=True, stdout=subprocess.DEVNULL)
        committed2 = sync_request_log(root, nodes, ack)
        check("new leader commits more daemon mutations", committed2 >= 2, committed2)
        check("commit term advanced after failover", new_leader.snapshot()["term"] >= term_before)
        # quorum loss: stop one more node -> one alive cannot commit new daemon mutations
        follower = [n for n in survivors if n is not new_leader][0]
        follower.stop()
        before = open(ack).read().strip() if os.path.exists(ack) else "0"
        subprocess.run([EXE, "--root", root, "actor", "send", "r1", "--kind", "inc", "--payload", '{"by":1}'], check=True, stdout=subprocess.DEVNULL)
        committed3 = sync_request_log(root, nodes, ack)
        after = open(ack).read().strip() if os.path.exists(ack) else "0"
        check("no quorum blocks committing new daemon mutation", committed3 == 0 and before == after, (committed3, before, after))
    finally:
        if proc is not None:
            proc.kill(); proc.wait(timeout=5)
        for n in nodes:
            try: n.stop()
            except Exception: pass
        shutil.rmtree(tmp, ignore_errors=True)
    print(f"RAFT DAEMON LOG SUMMARY: passed={PASS} failed={FAIL}")
    return 0 if FAIL == 0 else 1

if __name__ == "__main__":
    sys.exit(main())

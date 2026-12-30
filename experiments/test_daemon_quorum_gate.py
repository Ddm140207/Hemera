#!/usr/bin/env python3
"""End-to-end: Blood daemon mutations are gated on a Raft majority ack from the
external Raft gateway. Proves success with quorum, leader failover and E_QUORUM
rejection when the majority is lost."""
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)
from raft_prototype import RaftNode, LEADER  # noqa: E402
from test_raft_daemon_log import find_leader, sync_request_log, free_port  # noqa: E402
EXE = os.path.join(REPO, "hemera", "hemera")

PASS = 0
FAIL = 0

def check(name, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1; print("PASS:", name)
    else:
        FAIL += 1; print("FAIL:", name, detail)

def cli(root, args, env=None, timeout=20):
    e = dict(os.environ)
    if env: e.update(env)
    return subprocess.run([EXE, "--root", root] + args, capture_output=True, text=True, env=e, timeout=timeout)

def main():
    tmp = tempfile.mkdtemp(prefix="raft_gate_")
    root = os.path.join(tmp, "root"); os.makedirs(root)
    ports = {f"n{i}": free_port() for i in range(3)}
    peers = {nid: ("127.0.0.1", p) for nid, p in ports.items()}
    nodes = []
    proc = None
    stop_gate = threading.Event()
    try:
        for nid, p in ports.items():
            nodes.append(RaftNode(nid, {k: v for k, v in peers.items() if k != nid}, port=p,
                                  persist_path=os.path.join(tmp, nid + ".json")))
        check("initial Raft leader elected", find_leader(nodes) is not None)
        subprocess.run([EXE, "--root", root, "init"], check=True, stdout=subprocess.DEVNULL)
        open(os.path.join(root, "quorum.json"), "w").write("{}")
        ack = os.path.join(root, "raft.ack")
        env_daemon = dict(os.environ); env_daemon["HEMERA_QUORUM_TIMEOUT_MS"] = "1000"
        proc = subprocess.Popen([EXE, "--root", root, "daemon"], stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, env=env_daemon)
        for _ in range(100):
            if cli(root, ["ping"]).stdout.strip() == "pong": break
            time.sleep(0.05)
        def gateway():
            while not stop_gate.is_set():
                try: sync_request_log(root, nodes, ack)
                except Exception: pass
                time.sleep(0.02)
        gt = threading.Thread(target=gateway, daemon=True); gt.start()
        r = cli(root, ["actor", "create", "q1", "--adapter", "builtin:counter"])
        check("mutation succeeds when Raft gateway confirms majority", r.returncode == 0 and "created actor q1" in r.stdout, r.stderr + r.stdout)
        r = cli(root, ["actor", "send", "q1", "--kind", "inc", "--payload", '{"by":1}'])
        check("second mutation committed through quorum", r.returncode == 0, r.stderr + r.stdout)
        old = find_leader(nodes)
        old.stop()
        check("new Raft leader after failover", find_leader([n for n in nodes if n is not old]) is not None)
        r = cli(root, ["actor", "run", "q1", "--json"])
        check("mutation succeeds under new Raft leader", r.returncode == 0 and '"processed":1' in r.stdout, r.stderr + r.stdout)
        # lose quorum: stop one more node (1 alive only)
        survivors = [n for n in nodes if n is not old]
        survivors[0].stop()
        r = cli(root, ["actor", "create", "q2", "--adapter", "builtin:counter"])
        check("mutation rejected with E_QUORUM without majority", r.returncode != 0 and "E_QUORUM" in (r.stderr + r.stdout), r.stderr + r.stdout)
    finally:
        stop_gate.set()
        if proc is not None:
            proc.kill(); proc.wait(timeout=5)
        for n in nodes:
            try: n.stop()
            except Exception: pass
        shutil.rmtree(tmp, ignore_errors=True)
    print(f"QUORUM GATE SUMMARY: passed={PASS} failed={FAIL}")
    return 0 if FAIL == 0 else 1

if __name__ == "__main__":
    sys.exit(main())

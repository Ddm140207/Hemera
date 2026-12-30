#!/usr/bin/env python3
"""Verifiable Raft / quorum replication prototype for Hemera (3+ nodes, TCP loopback).

Implements leader election, terms, RequestVote, AppendEntries, majority commit,
fencing on higher term, log catch-up and quorum loss detection. This is the
reference protocol layer proposed for `hemera/src/raft.blood`; it is intentionally
small and testable.
"""
import json
import os
import random
import socket
import sys
import threading
import time

FOLLOWER, CANDIDATE, LEADER = "follower", "candidate", "leader"


def send_rpc(addr, rpc, timeout=0.25):
    host, port = addr
    try:
        with socket.create_connection((host, port), timeout=timeout) as s:
            s.settimeout(timeout)
            s.sendall((json.dumps(rpc, separators=(",", ":")) + "\n").encode())
            data = b""
            while not data.endswith(b"\n"):
                c = s.recv(65536)
                if not c:
                    break
                data += c
            return json.loads(data.decode()) if data.strip() else None
    except Exception:
        return None


class RaftNode:
    def __init__(self, node_id, peers, port=0, persist_path=None):
        self.id = node_id
        self.peers = peers  # {id: (host, port)}
        self.lock = threading.RLock()
        self.term = 0
        self.voted_for = None
        self.log = []  # entries {"term": int, "cmd": str}
        self.commit_index = -1
        self.state = FOLLOWER
        self.leader_id = None
        self.next_index = {}
        self.match_index = {}
        self.alive = True
        self.persist_path = persist_path
        self._load()
        self.srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv.bind(("127.0.0.1", port))
        self.srv.listen(64)
        self.srv.settimeout(0.2)
        self.port = self.srv.getsockname()[1]
        self.addr = ("127.0.0.1", self.port)
        self.last_heartbeat = time.monotonic()
        self.election_deadline = time.monotonic() + random.uniform(0.4, 0.8)
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    # ---- persistence -------------------------------------------------
    def _save(self):
        if not self.persist_path:
            return
        state = {"term": self.term, "voted_for": self.voted_for, "log": self.log}
        tmp = self.persist_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f, separators=(",", ":"))
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.persist_path)

    def _load(self):
        if not self.persist_path or not os.path.exists(self.persist_path):
            return
        try:
            st = json.load(open(self.persist_path, encoding="utf-8"))
            self.term = int(st.get("term", 0))
            self.voted_for = st.get("voted_for")
            self.log = list(st.get("log", []))
            self.commit_index = len(self.log) - 1 if self.log else -1
        except Exception:
            pass

    # ---- helpers -----------------------------------------------------
    def _last_index(self):
        return len(self.log) - 1

    def _last_term(self):
        return self.log[-1]["term"] if self.log else 0

    def _step_down(self, term, leader=None):
        if term > self.term:
            self.term = term
            self.voted_for = None
            self.state = FOLLOWER
            self._save()
        if leader is not None:
            self.leader_id = leader
        self.last_heartbeat = time.monotonic()
        self.election_deadline = self.last_heartbeat + random.uniform(0.4, 0.8)

    def _become_leader(self):
        self.state = LEADER
        self.leader_id = self.id
        self.next_index = {p: len(self.log) for p in self.peers}
        self.match_index = {p: -1 for p in self.peers}

    # ---- election ----------------------------------------------------
    def _start_election(self):
        with self.lock:
            self.state = CANDIDATE
            self.term += 1
            self.voted_for = self.id
            self._save()
            term = self.term
            last_i, last_t = self._last_index(), self._last_term()
            self.election_deadline = time.monotonic() + random.uniform(0.4, 0.8)
        votes = 1
        needed = (len(self.peers) + 1) // 2 + 1
        results = {}

        def ask(pid, addr):
            results[pid] = send_rpc(addr, {"type": "RequestVote", "term": term, "candidateId": self.id,
                                           "lastLogIndex": last_i, "lastLogTerm": last_t})
        threads = [threading.Thread(target=ask, args=(pid, addr)) for pid, addr in self.peers.items()]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        with self.lock:
            if self.state != CANDIDATE or self.term != term:
                return
            for resp in results.values():
                if not resp:
                    continue
                if resp.get("term", 0) > self.term:
                    self._step_down(resp["term"])
                    return
                if resp.get("voteGranted"):
                    votes += 1
            if votes >= needed:
                self._become_leader()
                self._replicate_round()

    # ---- replication -------------------------------------------------
    def _replicate_round(self):
        with self.lock:
            if self.state != LEADER:
                return
            term = self.term
            for pid, addr in self.peers.items():
                if pid not in self.next_index:
                    self.next_index[pid] = len(self.log)
                    self.match_index[pid] = -1
                next_i = max(0, self.next_index[pid])
                prev_i = next_i - 1
                prev_t = self.log[prev_i]["term"] if prev_i >= 0 else 0
                entries = [dict(e) for e in self.log[next_i:]]
                rpc = {"type": "AppendEntries", "term": term, "leaderId": self.id,
                       "prevLogIndex": prev_i, "prevLogTerm": prev_t,
                       "entries": entries, "leaderCommit": self.commit_index}
                threading.Thread(target=self._send_append, args=(pid, addr, term, rpc), daemon=True).start()

    def _send_append(self, pid, addr, term, rpc):
        resp = send_rpc(addr, rpc)
        with self.lock:
            if resp is None or self.state != LEADER or self.term != term:
                return
            if resp.get("term", 0) > self.term:
                self._step_down(resp["term"])
                return
            if resp.get("success"):
                match = rpc["prevLogIndex"] + len(rpc["entries"])
                self.match_index[pid] = max(self.match_index.get(pid, -1), match)
                self.next_index[pid] = self.match_index[pid] + 1
                self._advance_commit()
            else:
                self.next_index[pid] = max(0, self.next_index.get(pid, 1) - 1)

    def _advance_commit(self):
        if self.state != LEADER:
            return
        matches = sorted([self._last_index()] + [self.match_index.get(p, -1) for p in self.peers])
        majority_index = matches[len(matches) // 2]
        if majority_index > self.commit_index and self.log[majority_index]["term"] == self.term:
            self.commit_index = majority_index

    # ---- RPC handlers -----------------------------------------------
    def _handle(self, rpc):
        typ = rpc.get("type")
        with self.lock:
            if typ == "RequestVote":
                term = rpc.get("term", 0)
                if term < self.term:
                    return {"term": self.term, "voteGranted": False}
                if term > self.term:
                    self._step_down(term)
                last_i, last_t = self._last_index(), self._last_term()
                up_to_date = (rpc.get("lastLogTerm", 0) > last_t) or (
                    rpc.get("lastLogTerm", 0) == last_t and rpc.get("lastLogIndex", 0) >= last_i)
                granted = False
                if (self.voted_for is None or self.voted_for == rpc.get("candidateId")) and up_to_date:
                    self.voted_for = rpc.get("candidateId")
                    self._save()
                    self.election_deadline = time.monotonic() + random.uniform(0.4, 0.8)
                    granted = True
                return {"term": self.term, "voteGranted": granted}
            if typ == "AppendEntries":
                term = rpc.get("term", 0)
                if term < self.term:
                    return {"term": self.term, "success": False}
                self._step_down(term, rpc.get("leaderId"))
                prev_i = rpc.get("prevLogIndex", -1)
                prev_t = rpc.get("prevLogTerm", 0)
                if prev_i >= 0:
                    if prev_i >= len(self.log) or self.log[prev_i]["term"] != prev_t:
                        return {"term": self.term, "success": False}
                idx = prev_i + 1
                for entry in rpc.get("entries", []):
                    if idx < len(self.log):
                        if self.log[idx]["term"] != entry["term"]:
                            self.log = self.log[:idx]
                            self.log.append({"term": entry["term"], "cmd": entry["cmd"]})
                            self._save()
                    else:
                        self.log.append({"term": entry["term"], "cmd": entry["cmd"]})
                        self._save()
                    idx += 1
                leader_commit = rpc.get("leaderCommit", -1)
                if leader_commit > self.commit_index:
                    self.commit_index = min(leader_commit, self._last_index())
                return {"term": self.term, "success": True}
            if typ == "ClientSubmit":
                if self.state != LEADER:
                    return {"ok": False, "error": "not leader", "leader": self.leader_id}
                req_term = rpc.get("term")
                if req_term is not None and req_term < self.term:
                    return {"ok": False, "error": "stale term fenced", "term": self.term}
                self.log.append({"term": self.term, "cmd": rpc.get("command", "")})
                self._save()
                index = len(self.log) - 1
        # replicate outside lock and wait for majority commit
        deadline = time.monotonic() + 1.5
        while time.monotonic() < deadline:
            self._replicate_round()
            time.sleep(0.03)
            with self.lock:
                if self.state != LEADER:
                    return {"ok": False, "error": "lost leadership", "term": self.term}
                if self.commit_index >= index:
                    return {"ok": True, "term": self.term, "index": index}
        with self.lock:
            return {"ok": False, "error": "no quorum", "term": self.term}

    def submit(self, command, term=None):
        return self._handle({"type": "ClientSubmit", "command": command, "term": term})

    # ---- loops -------------------------------------------------------
    def _run(self):
        while self.alive:
            try:
                conn, _ = self.srv.accept()
            except socket.timeout:
                conn = None
            except OSError:
                break
            if conn is not None:
                threading.Thread(target=self._serve_conn, args=(conn,), daemon=True).start()
            now = time.monotonic()
            with self.lock:
                state = self.state
                deadline = self.election_deadline
            if state == LEADER:
                if now - self.last_heartbeat >= 0.08:
                    self.last_heartbeat = now
                    self._replicate_round()
            elif now >= deadline and self.alive:
                self._start_election()

    def _serve_conn(self, conn):
        try:
            conn.settimeout(0.5)
            data = b""
            while not data.endswith(b"\n"):
                c = conn.recv(65536)
                if not c:
                    break
                data += c
            if data.strip():
                resp = self._handle(json.loads(data.decode().strip()))
                conn.sendall((json.dumps(resp, separators=(",", ":")) + "\n").encode())
        except Exception:
            pass
        finally:
            try:
                conn.close()
            except Exception:
                pass

    def stop(self):
        self.alive = False
        try:
            self.srv.close()
        except Exception:
            pass
        self.thread.join(timeout=1.0)

    def wait_leader(self, timeout=3.0):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            with self.lock:
                if self.state == LEADER:
                    return True
            time.sleep(0.02)
        return False

    def snapshot(self):
        with self.lock:
            return {"id": self.id, "state": self.state, "term": self.term, "leader": self.leader_id,
                    "commit": self.commit_index, "log": [e["cmd"] for e in self.log]}

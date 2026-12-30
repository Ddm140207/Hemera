#!/usr/bin/env python3
"""Warm adapter pool broker for Hemera (Linux UDS + Windows TCP).

The daemon starts one broker per data root (detached launcher; lifetime bound
to the daemon: pidfd_open on Linux, OpenProcess+WaitForSingleObject on Windows).
Each process-adapter run spawns the tiny native bridge (`hemepool` on Linux,
`hemepool.exe` on Windows), which connects to the broker and forwards the
normal AAP JSON-line protocol. The broker keeps sandboxed adapter workers alive
between runs (keyed by workspace, limits, sandbox and command), so Python
startup + sandbox setup is paid only on the first run of an actor or after a
worker failure. `shutdown` from the runtime returns a worker to the pool; an
unexpected disconnect (crash/abort) kills the worker (at-least-once retry).

The broker is optional: direct sandboxed spawn remains the fallback.
"""
import base64
import json
import os
import queue
import select
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.request

READY_TIMEOUT = 30.0
HELLO_TIMEOUT = 0.25
SESSION_TIMEOUT = 130.0
LOG_PATH = os.environ.get("HEMERA_POOL_LOG", "")


def dbg(msg):
    if not LOG_PATH:
        return
    try:
        with open(LOG_PATH, "a", encoding="utf-8") as f:
            f.write("%s %s\n" % (time.strftime("%H:%M:%S"), msg))
    except OSError:
        pass


class LineConn:
    """Line reader over a connected socket (select works on sockets on both
    POSIX and Windows)."""

    def __init__(self, sock):
        self.sock = sock
        self.buf = b""

    def read_line(self, timeout):
        deadline = time.monotonic() + timeout
        while True:
            idx = self.buf.find(b"\n")
            if idx >= 0:
                line = self.buf[:idx]
                self.buf = self.buf[idx + 1:]
                return line.decode("utf-8", "replace")
            rem = deadline - time.monotonic()
            if rem <= 0:
                return None
            try:
                r, _, _ = select.select([self.sock], [], [], rem)
            except (OSError, ValueError):
                return None
            if not r:
                return None
            try:
                chunk = self.sock.recv(65536)
            except OSError:
                return None
            if not chunk:
                return None
            self.buf += chunk


class Worker:
    """A live sandboxed adapter process. Stdout is drained by a reader thread
    into a queue so read_line works identically on POSIX pipes and Windows."""

    def __init__(self, proc, cfg, ready):
        self.proc = proc
        self.cfg = cfg
        self.ready = ready
        self.lines = queue.Queue()
        self.reader = threading.Thread(target=self._reader, daemon=True)
        self.reader.start()

    def _reader(self):
        try:
            while True:
                line = self.proc.stdout.readline()
                if not line:
                    break
                self.lines.put(line.decode("utf-8", "replace").rstrip("\r\n"))
        except Exception:
            pass
        try:
            self.lines.put(None)
        except Exception:
            pass

    def alive(self):
        return self.proc.poll() is None

    def send_line(self, line):
        try:
            self.proc.stdin.write((line + "\n").encode("utf-8"))
            self.proc.stdin.flush()
            return True
        except Exception:
            return False

    def read_line(self, timeout):
        try:
            return self.lines.get(timeout=timeout)
        except queue.Empty:
            return None

    def kill(self):
        try:
            self.proc.kill()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=2)
        except Exception:
            pass


class Broker:
    def __init__(self, sock_path=None, addr_file=None, parent_pid=0, token="", root=""):
        self.sock_path = sock_path
        self.addr_file = addr_file
        self.parent_pid = parent_pid
        self.token = token
        self.root = root
        self.lock = threading.Lock()
        self.pools = {}
        self.all_workers = set()
        self.stop = False
        self.server = None
        # hemesandbox arms PR_SET_PDEATHSIG (Linux) / Job Object parent watchdog
        # (Windows) against the spawning thread/process. Workers are spawned from
        # one long-lived thread that stays alive for the broker's lifetime.
        self.spawn_queue = queue.Queue()
        self.spawner = threading.Thread(target=self._spawner_loop, daemon=True)
        self.spawner.start()
        if self.root:
            threading.Thread(target=self._timer_loop, daemon=True).start()
            threading.Thread(target=self._replica_loop, daemon=True).start()
            threading.Thread(target=self._jwks_loop, daemon=True).start()
            threading.Thread(target=self._tls_loop, daemon=True).start()
            threading.Thread(target=self._ha_loop, daemon=True).start()

    def _ha_loop(self):
        """Leader election + fencing via a shared POSIX file lock: when
        <root>/ha.json has lease_path, this node holds LOCK_EX on that lease
        file only while it is the leader and writes <root>/leader.active
        (fencing term = monotonic counter stored at <lease>.term). A standby
        polls the non-blocking lock and promotes itself automatically when the
        old leader dies (OS releases the lock)."""
        if os.name == "nt":
            return
        import fcntl
        import json as _json
        cfg_path = os.path.join(self.root, "ha.json")
        active = os.path.join(self.root, "leader.active")
        held_fd = None
        while not self.stop:
            lease = ""
            try:
                with open(cfg_path, "r", encoding="utf-8") as f:
                    cfg = _json.load(f)
                lease = cfg.get("lease_path", "") if isinstance(cfg, dict) else ""
            except Exception:
                lease = ""
            if not lease:
                if held_fd is not None:
                    try:
                        os.close(held_fd)
                    except OSError:
                        pass
                    held_fd = None
                    try:
                        os.unlink(active)
                    except OSError:
                        pass
                time.sleep(0.25)
                continue
            if held_fd is None:
                fd = None
                try:
                    fd = os.open(lease, os.O_RDWR | os.O_CREAT, 0o600)
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    held_fd = fd
                    term_path = lease + ".term"
                    term = 0
                    try:
                        with open(term_path, "r", encoding="utf-8") as f:
                            term = int(f.read().strip() or "0")
                    except (OSError, ValueError):
                        term = 0
                    term += 1
                    try:
                        with open(term_path, "w", encoding="utf-8") as f:
                            f.write(str(term))
                    except OSError:
                        pass
                    tmp = active + ".tmp"
                    with open(tmp, "w", encoding="utf-8") as f:
                        f.write(_json.dumps({"term": term, "pid": os.getpid(), "lease": lease}))
                    os.replace(tmp, active)
                except OSError:
                    if fd is not None:
                        try:
                            os.close(fd)
                        except OSError:
                            pass
                    try:
                        os.unlink(active)
                    except OSError:
                        pass
            time.sleep(0.2)

    def _jwks_loop(self):
        """OIDC JWKS discovery: if <root>/auth.oidc.json has jwks_uri, fetch it
        (http/https via urllib; system CA store for https) and atomically write
        <root>/auth.jwks.json for daemon RS256 verification."""
        cfg_path = os.path.join(self.root, "auth.oidc.json")
        jwks_path = os.path.join(self.root, "auth.jwks.json")
        while not self.stop:
            fetched = False
            try:
                with open(cfg_path, "r", encoding="utf-8") as f:
                    cfg = json.load(f)
                uri = cfg.get("jwks_uri", "") if isinstance(cfg, dict) else ""
                if uri:
                    req = urllib.request.Request(uri, headers={"Accept": "application/json"})
                    with urllib.request.urlopen(req, timeout=5) as r:
                        data = r.read(1_000_000)
                    obj = json.loads(data.decode("utf-8"))
                    if isinstance(obj, dict) and isinstance(obj.get("keys"), list):
                        tmp = jwks_path + ".tmp"
                        with open(tmp, "w", encoding="utf-8") as f:
                            json.dump(obj, f, separators=(",", ":"))
                        os.replace(tmp, jwks_path)
                        fetched = True
            except Exception:
                pass
            time.sleep(15 if fetched else 1)

    def _tls_handle(self, conn, ctx):
        try:
            tls = ctx.wrap_socket(conn, server_side=True)
        except Exception:
            try:
                conn.close()
            except Exception:
                pass
            return
        try:
            tls.settimeout(10.0)
            buf = b""

            def read_line():
                nonlocal buf
                while b"\n" not in buf:
                    chunk = tls.recv(65536)
                    if not chunk:
                        return None
                    buf += chunk
                nl = buf.find(b"\n")
                line = buf[:nl]
                buf = buf[nl + 1:]
                return line

            first = read_line()
            if first is None:
                return
            text = first.decode("utf-8", "replace")
            if text.startswith("__HEMERA_CHUNKED__ "):
                parts = text.split(" ")
                n = int(parts[1]) if len(parts) >= 3 else 0
                out = bytearray()
                for _ in range(n):
                    ln = read_line()
                    if ln is None:
                        return
                    out += base64.b64decode(ln.strip())
                text = out.decode("utf-8", "replace")
            req = json.loads(text)
            token = ""
            if os.name == "nt":
                with open(os.path.join(self.root, "hemerad.addr"), "r", encoding="utf-8") as f:
                    addr = f.read().strip()
                port_s, token = addr.split(":", 1)
                req["token"] = token
                daemon = socket.create_connection(("127.0.0.1", int(port_s)), timeout=5.0)
            else:
                daemon = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                daemon.settimeout(5.0)
                daemon.connect(os.path.join(self.root, "hemerad.sock"))
            daemon.settimeout(30.0)
            daemon.sendall((json.dumps(req, separators=(",", ":")) + "\n").encode("utf-8"))
            # Relay the daemon response (single line or streamed chunks) verbatim.
            while True:
                data = daemon.recv(65536)
                if not data:
                    break
                tls.sendall(data)
            daemon.close()
        except Exception as e:
            dbg("tls handle exception: %r" % (e,))
        finally:
            try:
                tls.close()
            except Exception:
                pass

    def _tls_loop(self):
        """Optional TLS front: <root>/tls.json {port, bind, cert, key} -> binds
        a TLS listener (writes <root>/tls.addr with the selected port) and
        proxies RPC requests to the local daemon."""
        cfg_path = os.path.join(self.root, "tls.json")
        while not self.stop:
            if not os.path.exists(cfg_path):
                time.sleep(0.5)
                continue
            try:
                with open(cfg_path, "r", encoding="utf-8") as f:
                    cfg = json.load(f)
                cert = cfg.get("cert", "")
                key = cfg.get("key", "")
                if cert and not os.path.isabs(cert):
                    cert = os.path.join(self.root, cert)
                if key and not os.path.isabs(key):
                    key = os.path.join(self.root, key)
                ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                ctx.minimum_version = ssl.TLSVersion.TLSv1_2
                ctx.load_cert_chain(certfile=cert, keyfile=key)
                bind = cfg.get("bind", "127.0.0.1")
                port = int(cfg.get("port", 0))
                srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                srv.bind((bind, port))
                actual = srv.getsockname()[1]
                srv.listen(64)
                srv.settimeout(0.5)
                with open(os.path.join(self.root, "tls.addr"), "w", encoding="utf-8") as f:
                    f.write("%d" % actual)
                while not self.stop:
                    try:
                        conn, addr = srv.accept()
                    except socket.timeout:
                        continue
                    except OSError:
                        break
                    threading.Thread(target=self._tls_handle, args=(conn, ctx), daemon=True).start()
                try:
                    srv.close()
                except Exception:
                    pass
            except Exception as e:
                dbg("tls loop exception: %r" % (e,))
            time.sleep(0.5)

    def _replica_target(self):
        try:
            with open(os.path.join(self.root, "replica.addr"), "r", encoding="utf-8") as f:
                return f.read().strip()
        except OSError:
            return ""

    def _send_to_node(self, target_root, req_wire):
        token = ""
        if os.name == "nt":
            with open(os.path.join(target_root, "hemerad.addr"), "r", encoding="utf-8") as f:
                addr = f.read().strip()
            port_s, token = addr.split(":", 1)
            sock = socket.create_connection(("127.0.0.1", int(port_s)), timeout=3.0)
        else:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.settimeout(3.0)
            sock.connect(os.path.join(target_root, "hemerad.sock"))
        try:
            req = json.loads(req_wire)
            req["replica"] = "1"
            req["token"] = token
            # Standby auth (static token file) if present.
            try:
                with open(os.path.join(target_root, "auth.token"), "r", encoding="utf-8") as f:
                    req["auth"] = f.read().strip()
            except OSError:
                req["auth"] = ""
            sock.sendall((json.dumps(req, separators=(",", ":")) + "\n").encode("utf-8"))
            data = b""
            while b"\n" not in data and len(data) < 65536:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                data += chunk
            if not data:
                return False
            resp = json.loads(data.split(b"\n")[0].decode("utf-8", "replace"))
            return bool(resp.get("ok"))
        finally:
            try:
                sock.close()
            except Exception:
                pass

    def _replica_loop(self):
        repl_path = os.path.join(self.root, "repl.log")
        ack_path = os.path.join(self.root, "repl.ack")
        while not self.stop:
            target = self._replica_target()
            if not target:
                time.sleep(0.2)
                continue
            try:
                with open(ack_path, "r", encoding="utf-8") as f:
                    offset = int(f.read().strip() or "0")
            except (OSError, ValueError):
                offset = 0
            try:
                with open(repl_path, "rb") as f:
                    f.seek(offset)
                    chunk = f.read()
            except OSError:
                time.sleep(0.1)
                continue
            if not chunk:
                time.sleep(0.05)
                continue
            nl = chunk.find(b"\n")
            if nl < 0:
                time.sleep(0.05)
                continue
            line = chunk[:nl].decode("utf-8", "replace")
            try:
                ok = self._send_to_node(target, line)
            except Exception:
                ok = False
            if ok:
                offset += nl + 1
                try:
                    tmp = ack_path + ".tmp"
                    with open(tmp, "w", encoding="utf-8") as f:
                        f.write(str(offset))
                    os.replace(tmp, ack_path)
                except OSError:
                    pass
            else:
                time.sleep(0.2)

    def _rpc_tick(self):
        """Fire due timers on an idle daemon by sending actors.tick over the
        local RPC transport (UDS on POSIX, token TCP on Windows)."""
        try:
            if os.name == "nt":
                with open(os.path.join(self.root, "hemerad.addr"), "r", encoding="utf-8") as f:
                    addr = f.read().strip()
                port_s, token = addr.split(":", 1)
                sock = socket.create_connection(("127.0.0.1", int(port_s)), timeout=2.0)
            else:
                token = ""
                sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                sock.settimeout(2.0)
                sock.connect(os.path.join(self.root, "hemerad.sock"))
            req = {"id": 1, "method": "actors.tick", "name": "", "manifest": "",
                   "kind": "", "payload": "", "flag": "", "token": token}
            sock.sendall((json.dumps(req, separators=(",", ":")) + "\n").encode("utf-8"))
            data = b""
            while b"\n" not in data and len(data) < 65536:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                data += chunk
            sock.close()
        except Exception:
            pass

    def _timer_loop(self):
        actors_dir = os.path.join(self.root, "actors")
        while not self.stop:
            now = time.time_ns()
            due = False
            next_due = None
            try:
                with os.scandir(actors_dir) as it:
                    for ent in it:
                        tf = os.path.join(ent.path, "timers.json")
                        try:
                            with open(tf, "r", encoding="utf-8") as f:
                                timers = json.load(f)
                        except (OSError, ValueError):
                            continue
                        if not isinstance(timers, list):
                            continue
                        for item in timers:
                            if not isinstance(item, dict):
                                continue
                            dn = item.get("due_ns")
                            if not isinstance(dn, (int, float)):
                                continue
                            if dn <= now:
                                due = True
                            elif next_due is None or dn < next_due:
                                next_due = dn
            except OSError:
                pass
            if due:
                self._rpc_tick()
                time.sleep(0.05)
                continue
            if next_due is not None:
                wait = max(0.02, min(0.5, (next_due - time.time_ns()) / 1e9))
            else:
                wait = 0.25
            time.sleep(wait)

    def _spawner_loop(self):
        while True:
            item = self.spawn_queue.get()
            if item is None:
                return
            cfg, holder, ev = item
            try:
                holder.append(self._spawn_worker_here(cfg))
            except Exception as e:
                dbg("spawner exception: %r" % (e,))
                holder.append(None)
            ev.set()

    def spawn_worker(self, cfg):
        holder = []
        ev = threading.Event()
        self.spawn_queue.put((cfg, holder, ev))
        ev.wait()
        return holder[0] if holder else None

    def _spawn_worker_here(self, cfg):
        ws, mem, pids, sandbox, seccomp, cmd = cfg
        dbg("spawn_worker cfg=%r" % (cfg,))
        argv = [sandbox, "--workspace", ws, "--memory-mb", mem, "--pids-max", pids]
        if seccomp and seccomp != "-":
            argv += ["--seccomp", seccomp]
        if os.name == "nt" and os.environ.get("HEMERA_WIN_APP_CONTAINER") == "1":
            argv += ["--appcontainer"]
        if os.name != "nt" and os.environ.get("HEMERA_READ_JAIL", "1") != "0":
            argv += ["--read-jail"]
            allows = ["/usr", "/lib", "/lib64", "/bin", "/sbin", "/etc", "/proc", "/sys", "/dev"]
            extra = os.environ.get("HEMERA_READ_ALLOW", "")
            if extra:
                allows += [p for p in extra.split(":") if p]
            for tok in cmd:
                if tok.startswith("/"):
                    parent = os.path.dirname(tok)
                    if parent:
                        allows.append(parent)
                        grand = os.path.dirname(parent)
                        if grand and grand != "/":
                            allows.append(grand)
            seen = set()
            for pth in allows:
                if pth not in seen:
                    seen.add(pth)
                    argv += ["--read-allow", pth]
        if os.name != "nt":
            vols = os.environ.get("HEMERA_VOLUMES", "")
            for item in vols.split(","):
                it = item.strip()
                if not it:
                    continue
                if it.endswith(":ro"):
                    argv += ["--volume-ro", it[:-3]]
                elif it.endswith(":rw"):
                    argv += ["--volume", it[:-3]]
                else:
                    argv += ["--volume", it]
        argv += ["--"] + list(cmd)
        try:
            p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, bufsize=0, close_fds=True)
        except Exception as e:
            dbg("spawn exception: %r" % (e,))
            return None
        w = Worker(p, cfg, "")
        ready = w.read_line(READY_TIMEOUT)
        dbg("worker ready=%r rc=%r" % (ready, p.poll()))
        if not ready or '"ready"' not in ready:
            w.kill()
            return None
        w.ready = ready
        with self.lock:
            self.all_workers.add(w)
        return w

    def acquire(self, cfg):
        with self.lock:
            lst = self.pools.get(cfg)
            while lst:
                w = lst.pop()
                if w.alive():
                    return w
                self.all_workers.discard(w)
        return self.spawn_worker(cfg)

    def release(self, w, clean):
        if clean and w.alive():
            with self.lock:
                self.pools.setdefault(w.cfg, []).append(w)
        else:
            w.kill()
            with self.lock:
                self.all_workers.discard(w)

    def handle(self, conn, addr):
        client = LineConn(conn)
        w = None
        clean = False
        try:
            open_line = client.read_line(10.0)
            if self.token:
                expected = "AUTH\t" + self.token
                if open_line != expected:
                    dbg("bad auth")
                    return
                open_line = client.read_line(10.0)
            dbg("open_line=%r" % (open_line,))
            if not open_line:
                return
            parts = open_line.split("\t")
            if len(parts) < 7 or parts[0] != "OPEN":
                dbg("bad open parts=%r" % (parts,))
                return
            ws, mem, pids, sandbox, seccomp = parts[1], parts[2], parts[3], parts[4], parts[5]
            rest = parts[6:]
            if rest and rest[0] == "--":
                rest = rest[1:]
            if not ws or not sandbox or not rest:
                return
            cfg = (ws, mem, pids, sandbox, seccomp, tuple(rest))
            w = self.acquire(cfg)
            if w is None:
                return
            conn.sendall((w.ready + "\n").encode("utf-8"))
            while not self.stop:
                line = client.read_line(SESSION_TIMEOUT)
                if line is None:
                    break
                if line.strip() == '{"t":"shutdown"}':
                    clean = True
                    break
                if line.strip() == "":
                    continue
                if not w.send_line(line):
                    break
                if line.lstrip().startswith('{"t":"hello"'):
                    # Capability probe: batch adapters answer immediately; legacy
                    # adapters ignore hello and the runtime's own timeout takes over.
                    resp = w.read_line(HELLO_TIMEOUT)
                    if resp is not None:
                        conn.sendall((resp + "\n").encode("utf-8"))
                    continue
                resp = w.read_line(SESSION_TIMEOUT)
                if resp is None:
                    break
                conn.sendall((resp + "\n").encode("utf-8"))
        except Exception as e:
            dbg("handle exception: %r" % (e,))
        finally:
            if w is not None:
                self.release(w, clean)
            try:
                conn.close()
            except Exception:
                pass

    def cleanup(self):
        try:
            self.spawn_queue.put(None)
            self.spawner.join(timeout=2)
        except Exception:
            pass
        with self.lock:
            workers = list(self.all_workers)
            self.all_workers.clear()
            self.pools.clear()
        for w in workers:
            w.kill()
        try:
            if self.server is not None:
                self.server.close()
        except Exception:
            pass
        for p in (self.sock_path, self.addr_file):
            if p:
                try:
                    os.unlink(p)
                except OSError:
                    pass

    def parent_alive(self):
        if self.parent_pid <= 0:
            return True
        if os.name == "nt":
            # On Windows os.kill(pid, 0) calls TerminateProcess; the dedicated
            # watcher thread owns parent-liveness detection via Win32 handles.
            return True
        try:
            os.kill(self.parent_pid, 0)
            return True
        except OSError:
            return False

    def run(self):
        srv = None
        if self.addr_file:
            # Windows/portable TCP loopback transport with a per-broker token.
            try:
                os.unlink(self.addr_file)
            except OSError:
                pass
            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.bind(("127.0.0.1", 0))
            port = srv.getsockname()[1]
            if not self.token:
                self.token = os.urandom(16).hex()
            tmp = self.addr_file + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                f.write("%d:%s" % (port, self.token))
            os.replace(tmp, self.addr_file)
            srv.listen(64)
            srv.settimeout(0.5)
        else:
            try:
                os.unlink(self.sock_path)
            except OSError:
                pass
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(self.sock_path)
            try:
                os.chmod(self.sock_path, 0o600)
            except OSError:
                pass
            srv.listen(64)
            srv.settimeout(0.5)
        self.server = srv
        while not self.stop:
            try:
                conn, addr = srv.accept()
            except socket.timeout:
                if not self.parent_alive():
                    break
                continue
            except OSError:
                break
            t = threading.Thread(target=self.handle, args=(conn, addr), daemon=True)
            t.start()
        self.cleanup()


def watch_parent_linux(pid):
    try:
        fd = os.pidfd_open(pid)
    except (AttributeError, OSError):
        fd = None
    if fd is not None:
        try:
            select.select([fd], [], [])
        except Exception:
            pass
        os._exit(0)
    while True:
        try:
            os.kill(pid, 0)
        except OSError:
            os._exit(0)
        time.sleep(0.02)


def watch_parent_windows(pid):
    try:
        import ctypes
        k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        SYNCHRONIZE = 0x00100000
        INFINITE = 0xFFFFFFFF
        h = k32.OpenProcess(SYNCHRONIZE, False, int(pid))
        if h:
            k32.WaitForSingleObject(h, INFINITE)
            os._exit(0)
    except Exception:
        pass
    while True:
        # Fallback: check via OpenProcess existence.
        try:
            import ctypes
            k32 = ctypes.WinDLL("kernel32", use_last_error=True)
            PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
            STILL_ACTIVE = 259
            h = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, int(pid))
            if not h:
                os._exit(0)
            code = ctypes.c_ulong(0)
            if k32.GetExitCodeProcess(h, ctypes.byref(code)) and code.value != STILL_ACTIVE:
                os._exit(0)
            k32.CloseHandle(h)
        except Exception:
            pass
        time.sleep(0.05)


def daemonize():
    if os.fork() > 0:
        os._exit(0)
    os.setsid()
    if os.fork() > 0:
        os._exit(0)
    os.chdir("/")
    devnull = os.open("/dev/null", os.O_RDWR)
    for fd in (0, 1, 2):
        os.dup2(devnull, fd)
    if devnull > 2:
        os.close(devnull)


def launch_windows_child(addr_file, parent_pid, root=""):
    flags = 0
    for name in ("DETACHED_PROCESS", "CREATE_NEW_PROCESS_GROUP", "CREATE_NO_WINDOW"):
        flags |= getattr(subprocess, name, 0)
    try:
        dbg("launch_windows_child exe=%r script=%r addr=%r flags=%r" % (sys.executable, os.path.abspath(__file__), addr_file, flags))
        argv = [sys.executable, os.path.abspath(__file__), "--serve",
                "--addr", addr_file, "--parent", str(parent_pid)]
        if root:
            argv += ["--root", root]
        subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, close_fds=True,
                         creationflags=flags)
    except Exception as e:
        dbg("launch exception: %r" % (e,))
        raise


def main():
    args = sys.argv[1:]
    sock_path = ""
    addr_file = ""
    parent_pid = 0
    root = ""
    daemon = False
    serve = False
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--socket" and i + 1 < len(args):
            sock_path = args[i + 1]
            i += 2
        elif a == "--addr" and i + 1 < len(args):
            addr_file = args[i + 1]
            i += 2
        elif a == "--parent" and i + 1 < len(args):
            try:
                parent_pid = int(args[i + 1])
            except ValueError:
                parent_pid = 0
            i += 2
        elif a == "--root" and i + 1 < len(args):
            root = args[i + 1]
            i += 2
        elif a == "--daemon":
            daemon = True
            i += 1
        elif a == "--serve":
            serve = True
            i += 1
        else:
            i += 1
    if not sock_path and not addr_file:
        print("usage: adapter_pool.py --socket PATH | --addr FILE [--parent PID] [--daemon]", file=sys.stderr)
        return 2

    if daemon and not serve:
        if parent_pid <= 0:
            parent_pid = os.getppid()
        if os.name == "nt":
            launch_windows_child(addr_file, parent_pid, root)
            return 0
        daemonize()

    if parent_pid <= 0:
        parent_pid = os.getppid()
    dbg("main start serve=%r daemon=%r addr_file=%r parent=%r" % (serve, daemon, addr_file, parent_pid))
    broker = Broker(sock_path=sock_path or None, addr_file=addr_file or None,
                    parent_pid=parent_pid, root=root)
    if parent_pid > 0:
        watcher = watch_parent_windows if os.name == "nt" else watch_parent_linux
        threading.Thread(target=watcher, args=(parent_pid,), daemon=True).start()

    def on_signal(signum, frame):
        broker.stop = True

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(sig, on_signal)
        except Exception:
            pass
    try:
        broker.run()
    finally:
        broker.cleanup()
    return 0


if __name__ == "__main__":
    sys.exit(main())

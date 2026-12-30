"""Official Hemera Python SDK (standard library only).

Sync client for the Hemera JSON-RPC daemon over Unix domain socket or Windows
TCP loopback. Handles transport tokens, auth tokens, chunked streaming
requests/replies and exposes typed-ish helpers for actors, batch ops, timers,
outbox (with idempotent ack), DLQ, GC and verification.

Example (daemon already running for the root):
    from hemera_sdk import HemeraClient
    with HemeraClient("/tmp/demo") as h:
        h.create("notes", adapter="builtin:notes")
        h.send_batch("notes", [("add", {"text": "hello"})])
        print(h.run("notes")["reply"])
"""
from __future__ import annotations

import base64
import json
import os
import socket
import time

CHUNK_THRESHOLD = 262_144
CHUNK_RAW = 49_152


class HemeraError(RuntimeError):
    def __init__(self, code: str, message: str):
        super().__init__(f"[{code}] {message}")
        self.code = code
        self.message = message


class HemeraClient:
    def __init__(self, root: str | None = None, auth_token: str | None = None,
                 timeout: float = 60.0):
        self.root = root or os.environ.get("HEMERA_HOME") or os.path.join(
            os.path.expanduser("~"), ".hemera")
        self.timeout = timeout
        self.auth_token = auth_token or os.environ.get("HEMERA_AUTH_TOKEN") or ""
        self._id = 0

    # ---- transport -----------------------------------------------------
    def _auth(self) -> str:
        if self.auth_token:
            return self.auth_token
        p = os.path.join(self.root, "auth.token")
        try:
            with open(p, "r", encoding="utf-8") as f:
                return f.read().strip()
        except OSError:
            return ""

    def _connect(self):
        if os.name == "nt":
            with open(os.path.join(self.root, "hemerad.addr"), "r", encoding="utf-8") as f:
                addr = f.read().strip()
            port_s, token = addr.split(":", 1)
            sock = socket.create_connection(("127.0.0.1", int(port_s)), timeout=self.timeout)
            return sock, token
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        last = None
        for _ in range(150):
            try:
                sock.connect(os.path.join(self.root, "hemerad.sock"))
                return sock, ""
            except OSError as e:
                last = e
                time.sleep(0.02)
        raise ConnectionError(f"cannot connect to Hemera daemon at {self.root}: {last}")

    @staticmethod
    def _encode_request(wire: str) -> bytes:
        raw = wire.encode("utf-8")
        if len(raw) <= CHUNK_THRESHOLD:
            return raw
        chunks = [raw[i:i + CHUNK_RAW] for i in range(0, len(raw), CHUNK_RAW)]
        header = f"__HEMERA_CHUNKED__ {len(chunks)} {len(raw)}\n".encode("ascii")
        return header + b"".join(base64.b64encode(c) + b"\n" for c in chunks)

    @staticmethod
    def _decode_response(data: bytes) -> dict:
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError as e:
            raise HemeraError("E_TRANSPORT", "response is not UTF-8") from e
        if text.startswith("__HEMERA_CHUNKED__ "):
            first, _, rest = text.partition("\n")
            try:
                out = bytearray()
                for line in rest.splitlines():
                    if line.strip():
                        out += base64.b64decode(line.strip())
                return json.loads(out.decode("utf-8"))
            except Exception as e:
                raise HemeraError("E_TRANSPORT", f"malformed chunked response: {e}") from e
        try:
            return json.loads(text.splitlines()[0] if text.strip() else text)
        except Exception as e:
            raise HemeraError("E_TRANSPORT", f"malformed response: {e}") from e

    def call(self, method: str, name: str = "", payload: str = "", flag: str = "",
             kind: str = "", manifest: str = "") -> str:
        self._id += 1
        sock, transport_token = self._connect()
        try:
            req = {
                "id": self._id, "method": method, "name": name, "manifest": manifest,
                "kind": kind, "payload": payload, "flag": flag,
                "token": transport_token, "auth": self._auth(), "replica": "",
            }
            wire = json.dumps(req, separators=(",", ":")) + "\n"
            sock.sendall(self._encode_request(wire))
            buf = bytearray()
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                buf += chunk
        finally:
            try:
                sock.close()
            except OSError:
                pass
        if not buf:
            raise HemeraError("E_TRANSPORT", "daemon closed the connection without responding")
        resp = self._decode_response(bytes(buf))
        if not resp.get("ok"):
            raise HemeraError(resp.get("error", "E_UNKNOWN"), resp.get("message", "request failed"))
        return resp.get("result", "")

    def call_json(self, method: str, **kw):
        res = self.call(method, flag="json", **kw)
        return json.loads(res) if res else None

    # ---- lifecycle -----------------------------------------------------
    def ping(self) -> str:
        return self.call("ping")

    def doctor(self):
        return self.call_json("doctor")

    def metrics(self):
        return self.call_json("metrics")

    def create(self, name: str, adapter: str = "builtin:notes", command: str = "",
               fidelity: str | None = None, **extra) -> dict:
        manifest = {"name": name, "adapter": adapter}
        if command:
            manifest["command"] = command
        if fidelity:
            manifest["fidelity_require"] = fidelity
            manifest["fallback"] = fidelity
        manifest.update(extra)
        return self.call_json("actor.create", name=name, manifest=json.dumps(manifest, separators=(",", ":")))

    def inspect(self, name: str) -> dict:
        return self.call_json("actor.inspect", name=name)

    def list_actors(self) -> list:
        return self.call_json("actor.list")

    def send(self, name: str, kind: str, payload: str = "") -> dict:
        return self.call_json("actor.send", name=name, kind=kind, payload=payload)

    def send_batch(self, name: str, events, chunk_bytes: int = 1_500_000) -> dict:
        """Enqueue events: iterable of (kind, payload). Payload may be dict/list
        (JSON encoded) or str. Splits into durable RPC chunks automatically."""
        lines = []
        for kind, payload in events:
            if not isinstance(payload, str):
                payload = json.dumps(payload, separators=(",", ":"))
            lines.append(f"{kind}\t{payload}")
        total = 0
        chunks = 0
        buf = []
        size = 0
        def flush():
            nonlocal buf, size, chunks
            if not buf:
                return
            self.call("actor.send_batch", name=name, payload="\n".join(buf) + "\n")
            chunks += 1
            buf = []
            size = 0
        for line in lines:
            total += 1
            if size + len(line) + 2 > chunk_bytes and buf:
                flush()
            buf.append(line)
            size += len(line) + 2
        flush()
        return {"queued": total, "requests": chunks}

    def run(self, name: str) -> dict:
        return self.call_json("actor.run", name=name)

    def run_all(self) -> list:
        return self.call_json("actors.run_batch", name="*")

    def suspend(self, name: str) -> str:
        return self.call("actor.suspend", name=name)

    def delete(self, name: str) -> str:
        return self.call("actor.delete", name=name)

    def create_batch(self, prefix: str, count: int, adapter: str = "builtin:notes") -> dict:
        return self.call_json("actors.create_batch", name=prefix, kind=adapter, payload=str(count))

    def send_many(self, events, chunk_bytes: int = 1_500_000) -> dict:
        """events: iterable of (actor, kind, payload). One RPC per chunk."""
        lines = []
        for actor, kind, payload in events:
            if not isinstance(payload, str):
                payload = json.dumps(payload, separators=(",", ":"))
            lines.append(f"{actor}\t{kind}\t{payload}")
        total = 0
        chunks = 0
        buf = []
        size = 0
        def flush():
            nonlocal buf, size, chunks
            if buf:
                self.call("actors.send_batch", payload="\n".join(buf) + "\n")
                chunks += 1
                buf = []
                size = 0
        for line in lines:
            total += 1
            if size + len(line) + 2 > chunk_bytes and buf:
                flush()
            buf.append(line)
            size += len(line) + 2
        flush()
        return {"queued": total, "requests": chunks}

    # ---- timers / outbox / dlq / admin ---------------------------------
    def schedule(self, name: str, delay_ms: int, kind: str = "timer", payload: str = "{}") -> dict:
        return self.call_json("actor.timer.set", name=name, manifest=str(delay_ms), kind=kind, payload=payload)

    def timers(self, name: str) -> list:
        return self.call_json("actor.timer.list", name=name)

    def tick(self) -> dict:
        return self.call_json("actors.tick")

    def outbox(self, name: str) -> list:
        return self.call_json("actor.outbox", name=name)

    def ack_outbox(self, name: str, effect_id: int) -> dict:
        return self.call_json("actor.outbox.ack", name=name, payload=str(effect_id))

    def clear_outbox(self, name: str) -> str:
        return self.call("actor.outbox.clear", name=name)

    def dlq(self, name: str) -> list:
        return self.call_json("actor.dlq", name=name)

    def deadletter(self, name: str) -> dict:
        return self.call_json("actor.deadletter", name=name)

    def gc(self) -> dict:
        return self.call_json("admin.gc")

    def verify(self) -> dict:
        return self.call_json("admin.verify")

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

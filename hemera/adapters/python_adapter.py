#!/usr/bin/env python3
"""Hemera Actor Adapter Protocol (AAP v1) adapter: ``python-kv``.

Transport: newline-delimited JSON (one compact object per line) over
stdin/stdout, UTF-8. stdout carries protocol lines only; diagnostics go to
stderr. Events are processed one at a time, in order.

State (state_version 1): {"count": <non-negative int>, "kv": {<str>: <JSON>}}
Canonical state text: compact JSON, keys sorted recursively, raw UTF-8.

Message flow:
  adapter -> runtime  {"t":"ready","name":"python-kv","state_version":1}  (startup)
  runtime -> adapter  {"t":"hello",...}                                  (ignored)
  runtime -> adapter  {"t":"restore","state":"<json text or empty>"}
  adapter -> runtime  {"t":"restored"}
  runtime -> adapter  {"t":"deliver","event":{"event_id":N,"seq":N,"kind":"...","payload":"<json>"}}
  adapter -> runtime  {"t":"ack","event_id":N,"reply":"<json text>","state":"<canonical json>"}
  runtime -> adapter  {"t":"quiesce"}
  adapter -> runtime  {"t":"checkpoint","state":"<canonical json>","state_version":1}
  runtime -> adapter  {"t":"shutdown"}                                   (exit 0)
"""

from __future__ import annotations

import json
import math
import sys

NAME = "python-kv"
STATE_VERSION = 1
_INVALID = object()


def _compact(value) -> str:
    """Compact single-line JSON for protocol messages and event replies."""
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def _canonical(state: dict) -> str:
    """Canonical state text: compact, recursively sorted keys, raw UTF-8."""
    return json.dumps(state, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def _json_safe(value) -> bool:
    """True when value survives canonical JSON encoding and UTF-8 output."""
    try:
        text = _canonical(value)
        text.encode("utf-8")
        return True
    except Exception:
        return False


def _log(message: str) -> None:
    """Diagnostics go to stderr only, never stdout."""
    sys.stderr.write(f"{NAME}: {message}\n")
    sys.stderr.flush()


def _is_int(value) -> bool:
    """True for JSON integers only (in Python, bool is a subclass of int)."""
    return isinstance(value, int) and not isinstance(value, bool)


def _reject_constant(name: str):
    raise ValueError(f"non-standard JSON constant: {name}")


def _finite_float(text: str):
    value = float(text)
    if not math.isfinite(value):
        raise ValueError("non-finite JSON number")
    return value


def _loads(text: str):
    """Strict JSON parse: rejects NaN/Infinity and overflowing numbers."""
    return json.loads(text, parse_constant=_reject_constant, parse_float=_finite_float)


def _fresh_state() -> dict:
    return {"count": 0, "kv": {}}


def _validate_state(text):
    """Return a clean state dict from persisted JSON text, or None if invalid."""
    if not isinstance(text, str) or text.strip() == "":
        return None
    try:
        data = _loads(text)
    except Exception:
        return None
    if not isinstance(data, dict) or "count" not in data or "kv" not in data:
        return None
    count = data["count"]
    kv = data["kv"]
    if not _is_int(count) or count < 0:
        return None
    if not isinstance(kv, dict) or not all(isinstance(key, str) for key in kv):
        return None
    clean = {"count": count, "kv": kv}
    if not _json_safe(clean):
        return None
    return clean


def _parse_payload(payload):
    """Decode an event payload.

    Returns _INVALID for malformed input, None for absent/empty/whitespace/null
    payloads, or the decoded JSON value. Payloads are normally JSON strings; an
    already-decoded value (e.g. a dict) is accepted as well.
    """
    if payload is None:
        return None
    if isinstance(payload, str):
        if payload.strip() == "":
            return None
        try:
            return _loads(payload)
        except Exception:
            return _INVALID
    return payload


class PythonKvActor:
    """State machine behind the "python-kv" adapter."""

    def __init__(self) -> None:
        self.state = _fresh_state()

    # ---- output ---------------------------------------------------------
    def _emit(self, message: dict) -> None:
        sys.stdout.write(_compact(message) + "\n")
        sys.stdout.flush()

    def _canonical_state(self) -> str:
        return _canonical(self.state)

    # ---- state / restore ------------------------------------------------
    def _restore(self, text) -> None:
        if text is None or text == "":
            self.state = _fresh_state()
            return
        loaded = _validate_state(text)
        if loaded is None:
            _log("restore: invalid state text, falling back to fresh state")
            self.state = _fresh_state()
        else:
            self.state = loaded

    # ---- events ---------------------------------------------------------
    def _apply(self, kind: str, payload):
        """Apply one event and return the reply object.

        Validation happens before any mutation, so a failed event leaves the
        state untouched.
        """
        if kind not in ("inc", "put", "get"):
            return {"error": "unknown event kind"}

        decoded = _parse_payload(payload)
        if decoded is _INVALID:
            return {"error": "invalid payload"}

        if kind == "inc":
            by = 1
            if decoded is not None:
                if not isinstance(decoded, dict):
                    return {"error": "invalid payload"}
                if "by" in decoded:
                    by = decoded["by"]
                    if not _is_int(by) or by < 0:
                        return {"error": "invalid payload"}
            new_count = self.state["count"] + by
            if not _json_safe({"count": new_count}):
                return {"error": "invalid payload"}
            self.state["count"] = new_count
            return {"count": self.state["count"], "value": None}

        if kind == "put":
            if (
                not isinstance(decoded, dict)
                or not isinstance(decoded.get("key"), str)
                or "value" not in decoded
            ):
                return {"error": "invalid payload"}
            value = decoded["value"]
            key = decoded["key"]
            try:
                key.encode("utf-8")
            except Exception:
                return {"error": "invalid payload"}
            if not _json_safe(value) or not _json_safe(key):
                return {"error": "invalid payload"}
            self.state["kv"][key] = value
            return {"count": self.state["count"], "value": value}

        # kind == "get": read-only, never creates the key
        if not isinstance(decoded, dict) or not isinstance(decoded.get("key"), str):
            return {"error": "invalid payload"}
        return {"count": self.state["count"], "value": self.state["kv"].get(decoded["key"])}

    def _handle_deliver(self, msg: dict) -> None:
        event = msg.get("event")
        effects = []
        if not isinstance(event, dict):
            event_id = None
            reply = {"error": "invalid payload"}
        else:
            event_id = event.get("event_id")
            kind = event.get("kind")
            if not isinstance(kind, str) or kind == "":
                reply = {"error": "invalid payload"}
            elif kind == "emit":
                decoded = _parse_payload(event.get("payload"))
                if decoded is _INVALID:
                    reply = {"error": "invalid payload"}
                else:
                    effects.append(_compact(decoded))
                    reply = {"emitted": True}
            else:
                try:
                    reply = self._apply(kind, event.get("payload"))
                except Exception as exc:  # never crash on a bad event
                    _log(f"deliver: unexpected error: {exc!r}")
                    reply = {"error": "invalid payload"}
        out = {
            "t": "ack",
            "event_id": event_id,
            "reply": _compact(reply),
            "state": self._canonical_state(),
        }
        if effects:
            out["effects"] = effects
        self._emit(out)

    def _handle_deliver_batch(self, msg: dict) -> None:
        """Apply a whole batch of events in one frame (AAP batch extension).

        State is canonicalized once at the end instead of once per event, which
        removes the per-event pipe round-trip and full-state JSON encode.
        """
        events = msg.get("events")
        if not isinstance(events, list) or len(events) == 0:
            self._emit({"t": "ack_batch", "event_id": None, "reply": "", "state": self._canonical_state(), "state_version": STATE_VERSION, "error": "invalid batch"})
            return
        last_event_id = None
        last_reply = {"error": "invalid payload"}
        effects = []
        for event in events:
            if not isinstance(event, dict):
                last_reply = {"error": "invalid payload"}
                continue
            last_event_id = event.get("event_id")
            kind = event.get("kind")
            if not isinstance(kind, str) or kind == "":
                last_reply = {"error": "invalid payload"}
                continue
            if kind == "emit":
                decoded = _parse_payload(event.get("payload"))
                if decoded is _INVALID:
                    last_reply = {"error": "invalid payload"}
                else:
                    effects.append(_compact(decoded))
                    last_reply = {"emitted": True}
                continue
            try:
                last_reply = self._apply(kind, event.get("payload"))
            except Exception as exc:  # never crash on a bad event
                _log(f"deliver_batch: unexpected error: {exc!r}")
                last_reply = {"error": "invalid payload"}
        out = {
            "t": "ack_batch",
            "event_id": last_event_id,
            "reply": _compact(last_reply),
            "state": self._canonical_state(),
            "state_version": STATE_VERSION,
        }
        if effects:
            out["effects"] = effects
        self._emit(out)

    # ---- dispatch -------------------------------------------------------
    def handle(self, msg: dict) -> bool:
        """Handle one decoded message. Returns False when the adapter should stop."""
        kind = msg.get("t")
        if kind == "hello":
            if msg.get("batch") is True:
                self._emit({"t": "hello_ack", "batch": True})
            return True  # ready was already sent on startup
        if kind == "restore":
            self._restore(msg.get("state"))
            self._emit({"t": "restored"})
            return True
        if kind == "deliver":
            self._handle_deliver(msg)
            return True
        if kind == "deliver_batch":
            self._handle_deliver_batch(msg)
            return True
        if kind == "quiesce":
            self._emit(
                {
                    "t": "checkpoint",
                    "state": self._canonical_state(),
                    "state_version": STATE_VERSION,
                }
            )
            return True
        if kind == "shutdown":
            return False
        _log(f"ignoring unknown message type: {kind!r}")
        return True


def main() -> int:
    # Pin UTF-8 regardless of the process locale (e.g. LC_ALL=C in a cell).
    sys.stdin.reconfigure(encoding="utf-8", errors="replace")
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        sys.stderr.reconfigure(encoding="utf-8", errors="backslashreplace")
    except Exception:
        pass

    actor = PythonKvActor()
    actor._emit({"t": "ready", "name": NAME, "state_version": STATE_VERSION})

    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        try:
            msg = _loads(line)
        except Exception as exc:
            _log(f"ignoring malformed JSON line: {exc}")
            continue
        if not isinstance(msg, dict):
            _log("ignoring non-object message")
            continue
        if not actor.handle(msg):
            break
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (BrokenPipeError, KeyboardInterrupt):
        sys.exit(0)

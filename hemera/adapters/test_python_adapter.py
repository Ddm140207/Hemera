#!/usr/bin/env python3
"""Black-box tests for python_adapter.py (standard library only).

Run from anywhere:
    python3 test_python_adapter.py

Each test spawns real adapter subprocesses. Reads are guarded by a timeout
(reader thread + queue) so a hung adapter fails the test instead of blocking.
Exit code is 0 only when every test passes.
"""

from __future__ import annotations

import json
import os
import queue
import subprocess
import sys
import threading
import traceback
from contextlib import contextmanager

ADAPTER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "python_adapter.py")
TIMEOUT = 5.0
FRESH_STATE = '{"count":0,"kv":{}}'
READY = {"t": "ready", "name": "python-kv", "state_version": 1}

TESTS = []


def test(fn):
    TESTS.append(fn)
    return fn


def raw(obj) -> str:
    """Serialize a message/payload the way the runtime does (compact JSON)."""
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def assert_ack(ack, event_id):
    """Every ack has exactly t, event_id, reply (string), state (string)."""
    assert isinstance(ack, dict), ack
    assert set(ack.keys()) == {"t", "event_id", "reply", "state"}, ack
    assert ack["t"] == "ack", ack
    assert ack["event_id"] == event_id, (ack, event_id)
    assert isinstance(ack["reply"], str), ack
    assert isinstance(ack["state"], str), ack


def parse_reply(ack):
    return json.loads(ack["reply"])


def parse_state(ack):
    return json.loads(ack["state"])


class AdapterProcess:
    """An adapter subprocess with timeout-guarded line reads."""

    def __init__(self, env=None):
        self.proc = subprocess.Popen(
            [sys.executable, ADAPTER],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
            env=env,
        )
        self.lines = queue.Queue()
        self.stderr_lines = []
        self._out_thread = threading.Thread(target=self._pump_stdout, daemon=True)
        self._err_thread = threading.Thread(target=self._pump_stderr, daemon=True)
        self._out_thread.start()
        self._err_thread.start()

    def _pump_stdout(self):
        try:
            while True:
                line = self.proc.stdout.readline()
                if not line:
                    break
                self.lines.put(line)
        except (ValueError, OSError):
            pass
        finally:
            self.lines.put(None)  # EOF marker

    def _pump_stderr(self):
        try:
            for line in self.proc.stderr:
                self.stderr_lines.append(line)
        except (ValueError, OSError):
            pass

    # -- writing ----------------------------------------------------------
    def send_raw(self, text):
        self.proc.stdin.write(text + "\n")
        self.proc.stdin.flush()

    def send(self, obj):
        self.send_raw(raw(obj))

    # -- reading ----------------------------------------------------------
    def read_line(self, timeout=TIMEOUT):
        try:
            line = self.lines.get(timeout=timeout)
        except queue.Empty:
            raise AssertionError(f"timed out after {timeout}s waiting for adapter output")
        if line is None:
            raise AssertionError("adapter closed stdout unexpectedly")
        return line.rstrip("\r\n")

    def read_json(self, timeout=TIMEOUT):
        line = self.read_line(timeout=timeout)
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as exc:
            raise AssertionError(f"adapter emitted invalid JSON line: {line!r} ({exc})")
        if not isinstance(msg, dict):
            raise AssertionError(f"adapter emitted non-object JSON line: {line!r}")
        return msg

    def expect_silence(self, wait=0.25):
        """Assert the adapter writes nothing for `wait` seconds (EOF counts as silence)."""
        try:
            line = self.lines.get(timeout=wait)
        except queue.Empty:
            return
        if line is None:
            self.lines.put(None)  # keep EOF visible to any later read
            return
        raise AssertionError(f"unexpected adapter output: {line!r}")

    # -- protocol helpers -------------------------------------------------
    def handshake(self, state=""):
        """Read ready, send restore(state), assert the restored reply."""
        ready = self.read_json()
        assert ready == READY, ready
        self.send({"t": "restore", "state": state})
        restored = self.read_json()
        assert restored == {"t": "restored"}, restored
        return restored

    def deliver(self, event_id, kind, payload=...):
        """Send a deliver event and return its ack. Omit `payload` to leave it out."""
        event = {"event_id": event_id, "seq": event_id, "kind": kind}
        if payload is not ...:
            event["payload"] = payload
        self.send({"t": "deliver", "event": event})
        ack = self.read_json()
        assert_ack(ack, event_id)
        return ack

    def quiesce(self):
        self.send({"t": "quiesce"})
        return self.read_json()

    # -- lifecycle --------------------------------------------------------
    def shutdown(self, timeout=TIMEOUT):
        """Send shutdown, wait for exit, assert exit code 0."""
        if self.proc.poll() is None:
            self.send({"t": "shutdown"})
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.kill()
            raise AssertionError(f"adapter did not exit within {timeout}s of shutdown")
        assert rc == 0, f"expected exit code 0, got {rc}"
        return rc

    def kill(self):
        if self.proc.poll() is None:
            self.proc.kill()
        try:
            self.proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            pass
        try:
            self.proc.stdin.close()
        except Exception:
            pass


@contextmanager
def running_adapter(env=None):
    adapter = AdapterProcess(env=env)
    try:
        yield adapter
    finally:
        if adapter.proc.poll() is None:
            try:
                adapter.send({"t": "shutdown"})
                adapter.proc.wait(timeout=2)
            except Exception:
                pass
        adapter.kill()


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------


@test
def test_startup_ready_line():
    with running_adapter() as a:
        line = a.read_line()
        assert line == '{"t":"ready","name":"python-kv","state_version":1}', line
        assert json.loads(line) == READY
        a.expect_silence(0.3)  # nothing else is emitted until asked


@test
def test_hello_ignored_then_restore_empty():
    with running_adapter() as a:
        assert a.read_json() == READY
        a.send({"t": "hello", "protocol": 1, "actor_id": "py-kv-1", "state_version": 1})
        a.expect_silence(0.3)
        a.send({"t": "restore", "state": ""})
        assert a.read_json() == {"t": "restored"}
        a.expect_silence(0.2)
        # Missing / null state also mean fresh.
        a.send({"t": "restore"})
        assert a.read_json() == {"t": "restored"}
        a.send({"t": "restore", "state": None})
        assert a.read_json() == {"t": "restored"}
        cp = a.quiesce()
        assert cp == {"t": "checkpoint", "state": FRESH_STATE, "state_version": 1}, cp


@test
def test_inc_empty_payload():
    with running_adapter() as a:
        a.handshake()
        ack = a.deliver(1, "inc", "")
        assert parse_reply(ack) == {"count": 1, "value": None}, ack
        assert parse_state(ack) == {"count": 1, "kv": {}}, ack
        assert ack["state"] == '{"count":1,"kv":{}}'
        assert ack["reply"] == '{"count":1,"value":null}'


@test
def test_inc_by_put_get():
    with running_adapter() as a:
        a.handshake()
        assert parse_reply(a.deliver(1, "inc", "")) == {"count": 1, "value": None}

        ack = a.deliver(2, "inc", raw({"by": 5}))
        assert parse_reply(ack) == {"count": 6, "value": None}, ack
        assert ack["state"] == '{"count":6,"kv":{}}'

        ack = a.deliver(3, "put", raw({"key": "k", "value": "v"}))
        assert parse_reply(ack) == {"count": 6, "value": "v"}, ack
        assert ack["state"] == '{"count":6,"kv":{"k":"v"}}'

        ack = a.deliver(4, "get", raw({"key": "k"}))
        assert parse_reply(ack) == {"count": 6, "value": "v"}, ack
        assert ack["state"] == '{"count":6,"kv":{"k":"v"}}'

        ack = a.deliver(5, "get", raw({"key": "missing"}))
        assert parse_reply(ack) == {"count": 6, "value": None}, ack
        assert ack["state"] == '{"count":6,"kv":{"k":"v"}}'  # get does not create keys

        ack = a.deliver(6, "put", raw({"key": "k", "value": "v2"}))
        assert parse_reply(ack) == {"count": 6, "value": "v2"}, ack
        ack = a.deliver(7, "get", raw({"key": "k"}))
        assert parse_reply(ack) == {"count": 6, "value": "v2"}, ack


@test
def test_inc_payload_defaults_and_decoded_payload():
    with running_adapter() as a:
        a.handshake()
        cases = [
            ("", 1),
            ("   ", 1),
            ("{}", 1),
            ("null", 1),
            ('{"other":1}', 1),
            ('{"by":0}', 0),
            ('{"by":4,"extra":"ignored"}', 4),
        ]
        expected = 0
        eid = 0
        for payload, delta in cases:
            eid += 1
            ack = a.deliver(eid, "inc", payload)
            expected += delta
            assert parse_reply(ack) == {"count": expected, "value": None}, (payload, ack)

        # Missing payload field.
        eid += 1
        ack = a.deliver(eid, "inc")
        expected += 1
        assert parse_reply(ack) == {"count": expected, "value": None}, ack

        # Already-decoded payload object (robustness).
        eid += 1
        ack = a.deliver(eid, "inc", {"by": 2})
        expected += 2
        assert parse_reply(ack) == {"count": expected, "value": None}, ack
        assert parse_state(ack) == {"count": expected, "kv": {}}


@test
def test_put_unicode_roundtrip():
    with running_adapter() as a:
        a.handshake()
        key, value = "café 🥛", "leche 🥛 café"
        ack = a.deliver(1, "put", raw({"key": key, "value": value}))
        assert parse_reply(ack) == {"count": 0, "value": value}, ack
        # Raw UTF-8 on the wire (not \u escapes), in both reply and state.
        assert key in ack["state"] and value in ack["state"], ack["state"]
        assert value in ack["reply"], ack["reply"]
        assert "\\u" not in ack["state"] and "\\u" not in ack["reply"], ack

        ack = a.deliver(2, "get", raw({"key": key}))
        assert parse_reply(ack) == {"count": 0, "value": value}, ack
        cp = a.quiesce()
        assert cp["state"] == '{"count":0,"kv":{"café 🥛":"leche 🥛 café"}}', cp
        assert cp["state_version"] == 1


@test
def test_unicode_under_c_locale():
    env = dict(os.environ)
    env.update(
        {
            "LC_ALL": "C",
            "LANG": "C",
            "PYTHONCOERCECLOCALE": "0",
            "PYTHONUTF8": "0",
            "PYTHONIOENCODING": "ascii",
        }
    )
    with running_adapter(env=env) as a:
        a.handshake()
        key, value = "café 🥛", "niño 🥛"
        ack = a.deliver(1, "put", raw({"key": key, "value": value}))
        assert parse_reply(ack) == {"count": 0, "value": value}, ack
        assert key in ack["state"] and value in ack["state"], ack["state"]
        ack = a.deliver(2, "get", raw({"key": key}))
        assert parse_reply(ack) == {"count": 0, "value": value}, ack


@test
def test_put_value_types_roundtrip():
    values = {
        "str": "text",
        "int": 42,
        "zero": 0,
        "neg": -7,
        "float": 1.5,
        "bool_true": True,
        "bool_false": False,
        "nothing": None,
        "list": [1, "two", None, False, 2.5, {"k": "v"}],
        "dict": {"nested": [1, 2, {"x": True}], "b": 1, "a": 2},
        "empty_list": [],
        "empty_dict": {},
    }
    with running_adapter() as a:
        a.handshake()
        eid = 0
        for key, value in values.items():
            eid += 1
            ack = a.deliver(eid, "put", raw({"key": key, "value": value}))
            assert parse_reply(ack) == {"count": 0, "value": value}, (key, ack)
            got = parse_reply(ack)["value"]
            assert type(got) is type(value), (key, type(got), type(value))
            assert parse_state(ack)["kv"][key] == value, (key, ack["state"])
        for key, value in values.items():
            eid += 1
            ack = a.deliver(eid, "get", raw({"key": key}))
            got = parse_reply(ack)["value"]
            assert got == value and type(got) is type(value), (key, got, value)

        # Canonical state sorts keys recursively and stays compact.
        ack = a.deliver(eid + 1, "put", raw({"key": "z", "value": {"b": 1, "a": 2}}))
        state_text = ack["state"]
        assert "\n" not in state_text
        assert '"z":{"a":2,"b":1}' in state_text, state_text
        assert '"dict":{"a":2,"b":1,"nested":[1,2,{"x":true}]}' in state_text, state_text
        order = [
            "bool_false",
            "bool_true",
            "dict",
            "empty_dict",
            "empty_list",
            "float",
            "int",
            "list",
            "neg",
            "nothing",
            "str",
            "z",
            "zero",
        ]
        positions = [state_text.index(f'"{key}"') for key in order]
        assert positions == sorted(positions), state_text
        assert state_text == json.dumps(parse_state(ack), sort_keys=True, separators=(",", ":"), ensure_ascii=False)


@test
def test_invalid_payloads_leave_state_unchanged():
    with running_adapter() as a:
        a.handshake()
        a.deliver(1, "inc", raw({"by": 2}))
        seed = a.deliver(2, "put", raw({"key": "k", "value": "v"}))
        before = seed["state"]
        assert before == '{"count":2,"kv":{"k":"v"}}'

        bad = [
            ("inc", "not json"),
            ("inc", "{"),
            ("inc", "[]"),
            ("inc", "5"),
            ("inc", "true"),
            ("inc", raw({"by": -1})),
            ("inc", raw({"by": True})),
            ("inc", raw({"by": "3"})),
            ("inc", raw({"by": 1.5})),
            ("inc", raw({"by": None})),
            ("inc", raw({"by": [1]})),
            ("put", "{}"),
            ("put", "not json"),
            ("put", raw({"key": "x"})),  # missing value
            ("put", raw({"value": 1})),  # missing key
            ("put", raw({"key": 5, "value": 1})),  # non-string key
            ("put", raw({"key": None, "value": 1})),
            ("put", raw({"key": ["x"], "value": 1})),
            ("put", "null"),
            ("put", "[]"),
            ("put", "5"),
            ("get", "{}"),
            ("get", "not json"),
            ("get", "null"),
            ("get", "[]"),
            ("get", raw({"key": 5})),
            ("get", raw({"key": None})),
            ("get", raw({"key": ["k"]})),
        ]
        eid = 2
        for kind, payload in bad:
            eid += 1
            ack = a.deliver(eid, kind, payload)
            reply = parse_reply(ack)
            assert reply == {"error": "invalid payload"}, (kind, payload, ack)
            assert ack["reply"].startswith('{"error":'), ack["reply"]
            assert ack["state"] == before, (kind, payload, ack["state"], before)

        # Missing payload field entirely.
        for kind in ("put", "get"):
            eid += 1
            ack = a.deliver(eid, kind)
            assert parse_reply(ack) == {"error": "invalid payload"}, (kind, ack)
            assert ack["state"] == before

        # Already-decoded payload that is not an object.
        eid += 1
        ack = a.deliver(eid, "put", ["not", "an", "object"])
        assert parse_reply(ack) == {"error": "invalid payload"} and ack["state"] == before
        eid += 1
        ack = a.deliver(eid, "get", {"key": 7})
        assert parse_reply(ack) == {"error": "invalid payload"} and ack["state"] == before

        # Still healthy and state intact.
        cp = a.quiesce()
        assert cp["state"] == before
        ack = a.deliver(eid + 1, "inc", "")
        assert parse_reply(ack) == {"count": 3, "value": None}, ack


@test
def test_unknown_kind():
    with running_adapter() as a:
        a.handshake()
        seed = a.deliver(1, "put", raw({"key": "k", "value": 1}))
        before = seed["state"]
        for eid, kind, payload in (
            (2, "delete", raw({"key": "k"})),
            (3, "frobnicate", "{}"),
            (4, "INC", ""),
            (5, "bogus", "not json"),  # kind is checked before the payload
        ):
            ack = a.deliver(eid, kind, payload)
            assert parse_reply(ack) == {"error": "unknown event kind"}, (kind, ack)
            assert ack["reply"] == '{"error":"unknown event kind"}'
            assert ack["state"] == before, (kind, ack["state"])
        cp = a.quiesce()
        assert cp["state"] == before


@test
def test_malformed_event_does_not_crash():
    with running_adapter() as a:
        a.handshake()
        a.send({"t": "deliver"})
        ack = a.read_json()
        assert_ack(ack, None)
        assert parse_reply(ack) == {"error": "invalid payload"}
        assert ack["state"] == FRESH_STATE

        a.send({"t": "deliver", "event": "oops"})
        ack = a.read_json()
        assert_ack(ack, None)
        assert parse_reply(ack) == {"error": "invalid payload"}
        assert ack["state"] == FRESH_STATE

        # Event with an event_id but no kind: event_id is echoed.
        a.send({"t": "deliver", "event": {"event_id": 9, "seq": 9, "payload": "{}"}})
        ack = a.read_json()
        assert_ack(ack, 9)
        assert parse_reply(ack) == {"error": "invalid payload"}
        assert ack["state"] == FRESH_STATE

        # Non-string kind is a malformed event.
        ack = a.deliver(10, 123, "{}")
        assert parse_reply(ack) == {"error": "invalid payload"}

        ack = a.deliver(11, "inc", "")
        assert parse_reply(ack) == {"count": 1, "value": None}, ack


@test
def test_quiesce_checkpoint():
    with running_adapter() as a:
        a.handshake()
        a.deliver(1, "inc", raw({"by": 3}))
        ack = a.deliver(2, "put", raw({"key": "a", "value": [1, 2]}))
        assert ack["state"] == '{"count":3,"kv":{"a":[1,2]}}'
        cp = a.quiesce()
        assert cp == {"t": "checkpoint", "state": ack["state"], "state_version": 1}, cp
        assert isinstance(cp["state"], str)
        # quiesce is repeatable and idempotent
        assert a.quiesce() == cp


@test
def test_restart_roundtrip_via_restore():
    with running_adapter() as a:
        a.handshake()
        a.deliver(1, "inc", raw({"by": 2}))
        a.deliver(2, "put", raw({"key": "k", "value": "v"}))
        a.deliver(3, "put", raw({"key": "café 🥛", "value": {"n": [1, None, True]}}))
        ack = a.deliver(4, "inc", "")
        saved_state = ack["state"]
        assert parse_state(ack) == {
            "count": 3,
            "kv": {"k": "v", "café 🥛": {"n": [1, None, True]}},
        }, ack
        assert saved_state == '{"count":3,"kv":{"café 🥛":{"n":[1,null,true]},"k":"v"}}', saved_state
        cp = a.quiesce()
        assert cp == {"t": "checkpoint", "state": saved_state, "state_version": 1}, cp
        checkpoint_state = cp["state"]
        a.shutdown()

    with running_adapter() as b:
        assert b.read_json() == READY
        b.send({"t": "restore", "state": checkpoint_state})
        assert b.read_json() == {"t": "restored"}

        ack = b.deliver(5, "get", raw({"key": "k"}))
        assert parse_reply(ack) == {"count": 3, "value": "v"}, ack
        assert ack["state"] == checkpoint_state  # canonical text is a fixed point

        ack = b.deliver(6, "get", raw({"key": "café 🥛"}))
        assert parse_reply(ack) == {"count": 3, "value": {"n": [1, None, True]}}, ack

        ack = b.deliver(7, "get", raw({"key": "absent"}))
        assert parse_reply(ack) == {"count": 3, "value": None}, ack

        ack = b.deliver(8, "inc", raw({"by": 4}))
        assert parse_reply(ack) == {"count": 7, "value": None}, ack
        assert ack["state"] == '{"count":7,"kv":{"café 🥛":{"n":[1,null,true]},"k":"v"}}', ack
        cp = b.quiesce()
        assert cp == {"t": "checkpoint", "state": ack["state"], "state_version": 1}, cp
        b.shutdown()


@test
def test_restore_invalid_state_falls_back_to_fresh():
    garbage = [
        "not json",
        "[]",
        '{"count":-5,"kv":{}}',
        '{"count":true,"kv":{}}',
        '{"count":false,"kv":{}}',
        '{"count":1.5,"kv":{}}',
        '{"count":"3","kv":{}}',
        '{"count":null,"kv":{}}',
        '{"count":1}',
        '{"kv":{}}',
        '{"count":1,"kv":[]}',
        '{"count":1,"kv":null}',
        '{"count":1,"kv":"x"}',
        "null",
        '"hello"',
        "42",
        '{"count":1,"kv":{}} trailing',
        '{"count":NaN,"kv":{}}',
    ]
    with running_adapter() as a:
        a.handshake()
        for idx, bad in enumerate(garbage):
            # Seed non-fresh state so a missed reset would be visible.
            a.deliver(idx * 3 + 1, "inc", raw({"by": 3}))
            ack = a.deliver(idx * 3 + 2, "put", raw({"key": "probe", "value": "x"}))
            assert parse_state(ack) == {"count": 3, "kv": {"probe": "x"}}

            a.send({"t": "restore", "state": bad})
            assert a.read_json() == {"t": "restored"}, bad

            ack = a.deliver(idx * 3 + 3, "get", raw({"key": "probe"}))
            assert parse_reply(ack) == {"count": 0, "value": None}, (bad, ack)
            assert ack["state"] == FRESH_STATE, (bad, ack["state"])
            cp = a.quiesce()
            assert cp == {"t": "checkpoint", "state": FRESH_STATE, "state_version": 1}, (bad, cp)

        # Non-string, non-null state also falls back to fresh.
        a.deliver(1000, "inc", "")
        a.send({"t": "restore", "state": {"count": 9, "kv": {}}})
        assert a.read_json() == {"t": "restored"}
        ack = a.deliver(1001, "get", raw({"key": "probe"}))
        assert parse_reply(ack) == {"count": 0, "value": None}, ack
        assert ack["state"] == FRESH_STATE


@test
def test_malformed_lines_and_unknown_messages_ignored():
    with running_adapter() as a:
        assert a.read_json() == READY
        a.send_raw("not json")
        a.send_raw("")
        a.send_raw("   ")
        a.send_raw("[1,2,3]")
        a.send_raw('"just a string"')
        a.send_raw("{unterminated")
        a.send({"t": "bogus", "x": 1})
        a.send({"t": "hello", "protocol": 1})
        a.expect_silence(0.3)

        # Still healthy: a valid request is answered (fresh state, no restore needed).
        ack = a.deliver(1, "get", raw({"key": "k"}))
        assert parse_reply(ack) == {"count": 0, "value": None}, ack
        assert ack["state"] == FRESH_STATE
        ack = a.deliver(2, "inc", "")
        assert parse_reply(ack) == {"count": 1, "value": None}, ack
        # Diagnostics went to stderr, not stdout (stdout lines were all valid JSON).
        assert len(a.stderr_lines) > 0, "expected diagnostics on stderr"


@test
def test_shutdown_exits_zero():
    with running_adapter() as a:
        assert a.read_json() == READY
        a.send({"t": "shutdown"})
        try:
            rc = a.proc.wait(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            raise AssertionError("adapter did not exit after shutdown")
        assert rc == 0, f"exit code {rc}"
        a.expect_silence(0.2)  # shutdown produces no reply line
    with running_adapter() as b:
        b.handshake()
        b.deliver(1, "inc", raw({"by": 2}))
        assert b.shutdown() == 0


@test
def test_eof_on_stdin_exits_zero():
    with running_adapter() as a:
        assert a.read_json() == READY
        a.proc.stdin.close()
        try:
            rc = a.proc.wait(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            raise AssertionError("adapter did not exit on stdin EOF")
        assert rc == 0, f"exit code {rc}"


def main() -> int:
    passed = 0
    total = len(TESTS)
    for fn in TESTS:
        try:
            fn()
        except Exception:
            print(f"FAIL {fn.__name__}")
            traceback.print_exc()
        else:
            passed += 1
            print(f"PASS {fn.__name__}")
    print(f"RESULT: {passed}/{total} tests passed")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())

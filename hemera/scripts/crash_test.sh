#!/usr/bin/env bash
# Hemera QA Worker 2: crash/recovery, process adapter, exactly-once,
# and sandboxed-cell verification.
#
# Run from WSL (the trailing "." is accepted/ignored; paths derive from this file):
#   wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/scripts/crash_test.sh .
#
# Every run uses a fresh mktemp data root under /tmp, starts its own daemon on
# that root, and cleans both up in an EXIT trap. It is safe to re-run and never
# touches src/, c/, adapters/, docs/, or the ./hemera binary. LF line endings only.

set -u -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
HEMERA="$REPO/hemera"
ADAPTER="$REPO/adapters/python_adapter.py"
SANDBOX="$REPO/bin/hemesandbox"

PASS_COUNT=0
FAIL_COUNT=0
FAILED_CHECKS=()

flat() { printf '%s' "${1:-}" | tr '\n' '|' | tr -d '\r'; }

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  local name="$1" detail="${2:-}"
  FAIL_COUNT=$((FAIL_COUNT + 1))
  FAILED_CHECKS+=("$name")
  printf 'FAIL: %s\n' "$name"
  if [[ -n "$detail" ]]; then
    printf '      detail: %s\n' "$(flat "$detail")"
  fi
}

check_eq() { # name actual expected
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "expected [$3], got [$2]"; fi
}

check_ne() { # name actual forbidden
  if [[ "$2" != "$3" ]]; then pass "$1"; else fail "$1" "did not expect [$3]"; fi
}

check_contains() { # name haystack needle
  if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1" "expected to contain [$3], got [$(flat "$2")]"; fi
}

check_nonempty() { # name value
  if [[ -n "${2:-}" ]]; then pass "$1"; else fail "$1" "expected non-empty value, got empty"; fi
}

print_summary() {
  printf '\n==== crash_test.sh summary: %d passed, %d failed ====\n' "$PASS_COUNT" "$FAIL_COUNT"
  if [[ "$FAIL_COUNT" -gt 0 ]]; then
    printf 'Failed checks:\n'
    local n
    for n in "${FAILED_CHECKS[@]}"; do
      printf '  - %s\n' "$n"
    done
  fi
}

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------
if [[ -x "$HEMERA" ]]; then pass "prerequisite: ./hemera binary is executable"; else fail "prerequisite: ./hemera binary is executable" "missing or not executable: $HEMERA"; fi
if [[ -f "$ADAPTER" ]]; then pass "prerequisite: adapters/python_adapter.py exists"; else fail "prerequisite: adapters/python_adapter.py exists" "missing: $ADAPTER"; fi
if [[ -x "$SANDBOX" ]]; then pass "prerequisite: bin/hemesandbox is executable"; else fail "prerequisite: bin/hemesandbox is executable" "missing or not executable: $SANDBOX"; fi
if [[ "$FAIL_COUNT" -gt 0 ]]; then
  print_summary
  exit 1
fi

# ---------------------------------------------------------------------------
# Fresh temp root + daemon lifecycle helpers
# ---------------------------------------------------------------------------
ROOT="$(mktemp -d /tmp/hemera-crash.XXXXXX)" || { echo "FAIL: could not create temp root"; exit 1; }
DAEMON_PID=""
DAEMON_LOG="$ROOT/daemon.log"
PROBE_PY="$ROOT/probe_adapter.py"
PROBE_OUT="$ROOT/actors/probe/workspace/probe_out.json"  # inside the actor workspace: Landlock write-jail denies writes outside it

cleanup() {
  set +e
  if [[ -n "$DAEMON_PID" ]] && kill -0 "$DAEMON_PID" 2>/dev/null; then
    kill "$DAEMON_PID" 2>/dev/null
    local i
    for i in $(seq 1 40); do
      kill -0 "$DAEMON_PID" 2>/dev/null || break
      sleep 0.05
    done
    if kill -0 "$DAEMON_PID" 2>/dev/null; then
      kill -9 "$DAEMON_PID" 2>/dev/null
    fi
    wait "$DAEMON_PID" 2>/dev/null
  fi
  DAEMON_PID=""
  rm -rf "$ROOT"
}
trap cleanup EXIT

ping_ok() { "$HEMERA" --root "$ROOT" ping 2>/dev/null | grep -qx 'pong'; }

wait_ready() {
  local i
  for i in $(seq 1 60); do
    if ping_ok; then return 0; fi
    if [[ -n "$DAEMON_PID" ]] && ! kill -0 "$DAEMON_PID" 2>/dev/null; then return 1; fi
    sleep 0.05
  done
  return 1
}

start_daemon() {
  # Direct-spawn mode: this suite asserts zero adapter processes alive after
  # each run; warm-pool idle workers are covered by integration/benchmark checks.
  HEMERA_DISABLE_ADAPTER_POOL=1 "$HEMERA" --root "$ROOT" daemon >>"$DAEMON_LOG" 2>&1 &
  DAEMON_PID=$!
  wait_ready
}

kill_daemon_hard() {
  local p="$DAEMON_PID"
  if [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; then
    kill -9 "$p" 2>/dev/null
    wait "$p" 2>/dev/null
  fi
  DAEMON_PID=""
}

# ---------------------------------------------------------------------------
# CLI helpers
# ---------------------------------------------------------------------------
SEND_OUT=""
SEND_RC=0
send_ev() { # name kind [payload]
  local name="$1" kind="$2"
  if [[ $# -ge 3 ]]; then
    SEND_OUT="$("$HEMERA" --root "$ROOT" actor send "$name" --kind "$kind" --payload "$3" 2>&1)"
  else
    SEND_OUT="$("$HEMERA" --root "$ROOT" actor send "$name" --kind "$kind" 2>&1)"
  fi
  SEND_RC=$?
}

RUN_OUT=""
RUN_ERR=""
RUN_RC=0
run_actor() { # name
  RUN_OUT="$("$HEMERA" --root "$ROOT" actor run "$1" 2>"$ROOT/.last_run.err")"
  RUN_RC=$?
  RUN_ERR="$(cat "$ROOT/.last_run.err" 2>/dev/null || true)"
}

inspect_json() { "$HEMERA" --root "$ROOT" actor inspect "$1" --json 2>/dev/null; }

inspect_field() { # name field
  inspect_json "$1" | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin)[sys.argv[1]])
except Exception:
    print("")
' "$2" 2>/dev/null
}

meta_state() { # name
  python3 -c 'import json,sys
try:
    print(json.load(open(sys.argv[1], encoding="utf-8"))["state"])
except Exception:
    print("")
' "$ROOT/actors/$1/meta.json" 2>/dev/null
}

run_reply() { printf '%s\n' "$1" | sed -n 's/^reply: //p' | tail -n 1; }
run_field() { printf '%s\n' "$1" | sed -n "s/^$2: //p" | tail -n 1; }

# ---------------------------------------------------------------------------
# Process cleanup verification
#
# Other QA workers may run their own adapters concurrently on this host, so
# leftover detection is scoped to processes belonging to THIS test root:
#   - any python_adapter/probe_adapter/hemesandbox process whose cwd is inside
#     $ROOT (the sandbox chdirs the adapter into $ROOT/actors/<name>/workspace)
#   - or whose command line mentions $ROOT (e.g. hemesandbox --workspace ...,
#     or python3 $ROOT/probe_adapter.py).
# pgrep -af is still used to enumerate candidates; retries up to ~2 seconds.
# ---------------------------------------------------------------------------
leftover_procs_for_root() {
  local pid cwd cmd
  {
    pgrep -f '[p]ython_adapter\.py' 2>/dev/null || true
    pgrep -f '[p]robe_adapter\.py' 2>/dev/null || true
    pgrep -f '[h]emesandbox' 2>/dev/null || true
  } | sort -un | while IFS= read -r pid; do
    [[ -n "$pid" && -d "/proc/$pid" ]] || continue
    cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || true)"
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
    if [[ "$cwd" == "$ROOT" || "$cwd" == "$ROOT"/* || "$cmd" == *"$ROOT"* ]]; then
      printf '%s %s\n' "$pid" "$cmd"
    fi
  done
}

check_no_leftovers() { # label
  local label="$1" left="" deadline=$((SECONDS + 2))
  while :; do
    left="$(leftover_procs_for_root)"
    [[ -z "$left" ]] && break
    (( SECONDS >= deadline )) && break
    sleep 0.05
  done
  if [[ -z "$left" ]]; then
    pass "$label: no leftover adapter/hemesandbox processes for test root"
  else
    local global_adapters
    global_adapters="$(pgrep -af '[p]ython_adapter\.py' 2>/dev/null || true)"
    fail "$label: no leftover adapter/hemesandbox processes for test root" \
      "still alive: $left | pgrep -af python_adapter: ${global_adapters:-<none>}"
  fi
}

# ---------------------------------------------------------------------------
# Start daemon
# ---------------------------------------------------------------------------
printf '== crash_test.sh ==\nroot: %s\nrepo: %s\n\n' "$ROOT" "$REPO"

if start_daemon; then
  pass "daemon starts on --root and ping returns pong"
else
  fail "daemon starts on --root and ping returns pong" "daemon log: $(cat "$DAEMON_LOG" 2>/dev/null)"
  print_summary
  exit 1
fi

# ---------------------------------------------------------------------------
# 1. Fresh process-adapter (python-kv) actor: inc/put/get
# ---------------------------------------------------------------------------
CREATE_OUT="$("$HEMERA" --root "$ROOT" actor create pykv --adapter process \
  --command "python3 $ADAPTER" --fidelity logical 2>&1)"
CREATE_RC=$?
check_eq "create pykv exits 0" "$CREATE_RC" "0"
check_contains "create pykv output" "$CREATE_OUT" "created actor pykv"

send_ev pykv inc
check_eq "send inc (no payload, default +1) exits 0" "$SEND_RC" "0"
run_actor pykv
check_eq "run after fresh inc exits 0" "$RUN_RC" "0"
check_eq "fresh inc processed == 1" "$(run_field "$RUN_OUT" processed)" "1"
check_eq "fresh inc reply == {\"count\":1,\"value\":null}" "$(run_reply "$RUN_OUT")" '{"count":1,"value":null}'
check_no_leftovers "after fresh inc run"

send_ev pykv inc '{"by":5}'
check_eq "send inc {\"by\":5} exits 0" "$SEND_RC" "0"
run_actor pykv
check_eq "run after inc by 5 exits 0" "$RUN_RC" "0"
check_eq "inc by 5 processed == 1" "$(run_field "$RUN_OUT" processed)" "1"
check_eq "inc by 5 reply == {\"count\":6,\"value\":null}" "$(run_reply "$RUN_OUT")" '{"count":6,"value":null}'
check_no_leftovers "after inc by 5 run"

send_ev pykv put '{"key":"greeting","value":"hola"}'
check_eq "send put greeting exits 0" "$SEND_RC" "0"
run_actor pykv
check_eq "run after put exit 0" "$RUN_RC" "0"
check_eq "put processed == 1" "$(run_field "$RUN_OUT" processed)" "1"
check_eq "put reply == {\"count\":6,\"value\":\"hola\"}" "$(run_reply "$RUN_OUT")" '{"count":6,"value":"hola"}'
check_no_leftovers "after put run"

send_ev pykv get '{"key":"greeting"}'
check_eq "send get greeting exits 0" "$SEND_RC" "0"
run_actor pykv
check_eq "run after get exit 0" "$RUN_RC" "0"
check_eq "get processed == 1" "$(run_field "$RUN_OUT" processed)" "1"
check_eq "get reply == {\"count\":6,\"value\":\"hola\"}" "$(run_reply "$RUN_OUT")" '{"count":6,"value":"hola"}'
check_no_leftovers "after get run"

EXPECTED_STATE='{"count":6,"kv":{"greeting":"hola"}}'
STATE="$(meta_state pykv)"
check_eq "meta state after fresh events == {\"count\":6,\"kv\":{\"greeting\":\"hola\"}}" "$STATE" "$EXPECTED_STATE"
check_eq "inspect --json pending_events == 0" "$(inspect_field pykv pending_events)" "0"
check_eq "inspect --json status == SUSPENDED" "$(inspect_field pykv status)" "SUSPENDED"
check_eq "inspect --json events_processed == 4" "$(inspect_field pykv events_processed)" "4"
check_eq "inspect --json state_bytes matches meta state length" "$(inspect_field pykv state_bytes)" "${#STATE}"
WORKERS_OUT="$("$HEMERA" --root "$ROOT" workers list 2>&1)"
check_contains "workers list shows 0 active cells after runs" "$WORKERS_OUT" "0 active cells"

# ---------------------------------------------------------------------------
# 2. Persistence across kill -9 of daemon
# ---------------------------------------------------------------------------
kill_daemon_hard
if ping_ok; then
  fail "daemon is unreachable after kill -9" "ping still returned pong"
else
  pass "daemon is unreachable after kill -9"
fi

if start_daemon; then
  pass "daemon restarts on same root and ping returns pong"
else
  fail "daemon restarts on same root and ping returns pong" "daemon log: $(cat "$DAEMON_LOG" 2>/dev/null)"
  print_summary
  exit 1
fi

send_ev pykv get '{"key":"greeting"}'
check_eq "send get greeting after restart exits 0" "$SEND_RC" "0"
run_actor pykv
check_eq "run get after restart exits 0" "$RUN_RC" "0"
check_eq "run get after restart processed == 1" "$(run_field "$RUN_OUT" processed)" "1"
check_eq "reply after restart preserves count 6 and greeting hola" "$(run_reply "$RUN_OUT")" '{"count":6,"value":"hola"}'
check_no_leftovers "after restart recovery get run"
check_eq "meta state survives kill -9 + restart" "$(meta_state pykv)" "$EXPECTED_STATE"
check_eq "inspect --json events_processed persisted (5 after recovery get)" "$(inspect_field pykv events_processed)" "5"

# ---------------------------------------------------------------------------
# 3. Malformed payload to process adapter
# ---------------------------------------------------------------------------
send_ev pykv get 'not-json'
check_eq "send get with malformed payload exits 0" "$SEND_RC" "0"
run_actor pykv
check_eq "run with malformed payload exits 0" "$RUN_RC" "0"
REPLY="$(run_reply "$RUN_OUT")"
check_contains "malformed payload reply contains error" "$REPLY" '"error"'
check_contains "malformed payload reply contains invalid payload" "$REPLY" 'invalid payload'
check_no_leftovers "after malformed payload run"
check_eq "state unchanged after malformed payload" "$(meta_state pykv)" "$EXPECTED_STATE"

send_ev pykv get '{"key":"greeting"}'
run_actor pykv
check_eq "next get after malformed payload exits 0" "$RUN_RC" "0"
check_eq "next get after malformed payload returns same count/greeting" "$(run_reply "$RUN_OUT")" '{"count":6,"value":"hola"}'
check_no_leftovers "after post-malformed get run"

# ---------------------------------------------------------------------------
# 4. Unknown event kind to process adapter
# ---------------------------------------------------------------------------
send_ev pykv frobnicate '{}'
check_eq "send unknown kind exits 0" "$SEND_RC" "0"
run_actor pykv
check_eq "run with unknown kind exits 0" "$RUN_RC" "0"
REPLY="$(run_reply "$RUN_OUT")"
check_contains "unknown kind reply contains error" "$REPLY" '"error"'
check_contains "unknown kind reply contains unknown event kind" "$REPLY" 'unknown event kind'
check_no_leftovers "after unknown kind run"
check_eq "state unchanged after unknown kind" "$(meta_state pykv)" "$EXPECTED_STATE"

send_ev pykv get '{"key":"greeting"}'
run_actor pykv
check_eq "next get after unknown kind returns same count/greeting" "$(run_reply "$RUN_OUT")" '{"count":6,"value":"hola"}'
check_no_leftovers "after post-unknown-kind get run"

# ---------------------------------------------------------------------------
# 5. Exactly-once for queued events across kill -9
# ---------------------------------------------------------------------------
BEFORE_STATE="$(meta_state pykv)"
BEFORE_PROC="$(inspect_field pykv events_processed)"
check_eq "pre-crash baseline state has count 6" "$BEFORE_STATE" "$EXPECTED_STATE"

send_ev pykv inc '{"by":2}'
check_eq "send queued inc by 2 exits 0" "$SEND_RC" "0"
send_ev pykv put '{"key":"k","value":"v"}'
check_eq "send queued put k=v exits 0" "$SEND_RC" "0"
send_ev pykv inc '{"by":3}'
check_eq "send queued inc by 3 exits 0" "$SEND_RC" "0"

check_eq "inspect pending_events == 3 before crash" "$(inspect_field pykv pending_events)" "3"
check_eq "inspect events_processed unchanged by sends" "$(inspect_field pykv events_processed)" "$BEFORE_PROC"
check_eq "state unchanged before crash (events still pending)" "$(meta_state pykv)" "$BEFORE_STATE"

kill_daemon_hard
if ping_ok; then
  fail "daemon unreachable after kill -9 with 3 pending events" "ping still returned pong"
else
  pass "daemon unreachable after kill -9 with 3 pending events"
fi

if start_daemon; then
  pass "daemon restarts after crash with queued events and ping returns pong"
else
  fail "daemon restarts after crash with queued events and ping returns pong" "daemon log: $(cat "$DAEMON_LOG" 2>/dev/null)"
  print_summary
  exit 1
fi

check_eq "pending_events == 3 after restart" "$(inspect_field pykv pending_events)" "3"
check_eq "events_processed unchanged after restart" "$(inspect_field pykv events_processed)" "$BEFORE_PROC"
check_eq "state unchanged after restart (pending not applied early)" "$(meta_state pykv)" "$BEFORE_STATE"

run_actor pykv
check_eq "run after restart with queued events exits 0" "$RUN_RC" "0"
check_eq "run after restart processed == 3" "$(run_field "$RUN_OUT" processed)" "3"
EXPECTED_AFTER_CRASH='{"count":11,"kv":{"greeting":"hola","k":"v"}}'
check_eq "state after replay == count 11 with k=v (exactly once)" "$(meta_state pykv)" "$EXPECTED_AFTER_CRASH"
check_eq "pending_events == 0 after replay" "$(inspect_field pykv pending_events)" "0"
check_eq "events_processed == baseline + 3 after replay" "$(inspect_field pykv events_processed)" "$((BEFORE_PROC + 3))"
check_no_leftovers "after crash-recovery replay run"

run_actor pykv
check_eq "second run with no pending events exits 0" "$RUN_RC" "0"
check_eq "second run processed == 0" "$(run_field "$RUN_OUT" processed)" "0"
check_eq "state unchanged by second run (no duplicate application)" "$(meta_state pykv)" "$EXPECTED_AFTER_CRASH"
check_eq "pending_events remains 0 after second run" "$(inspect_field pykv pending_events)" "0"
check_eq "events_processed unchanged by second run" "$(inspect_field pykv events_processed)" "$((BEFORE_PROC + 3))"
check_no_leftovers "after no-op second run"

send_ev pykv get '{"key":"k"}'
run_actor pykv
check_eq "get k after replay exits 0" "$RUN_RC" "0"
check_eq "get k reply == {\"count\":11,\"value\":\"v\"}" "$(run_reply "$RUN_OUT")" '{"count":11,"value":"v"}'
check_no_leftovers "after get k run"
send_ev pykv get '{"key":"greeting"}'
run_actor pykv
check_eq "get greeting after replay exits 0" "$RUN_RC" "0"
check_eq "get greeting reply == {\"count\":11,\"value\":\"hola\"}" "$(run_reply "$RUN_OUT")" '{"count":11,"value":"hola"}'
check_no_leftovers "after get greeting run"

# ---------------------------------------------------------------------------
# 6. Failure path: bogus adapter command
# ---------------------------------------------------------------------------
BADP_CREATE_OUT="$("$HEMERA" --root "$ROOT" actor create badp --adapter process \
  --command '/no/such/binary --x' --fidelity logical 2>&1)"
BADP_CREATE_RC=$?
check_eq "create badp exits 0" "$BADP_CREATE_RC" "0"
check_contains "create badp output" "$BADP_CREATE_OUT" "created actor badp"

send_ev badp get '{}'
check_eq "send get {} to badp exits 0" "$SEND_RC" "0"
run_actor badp
check_ne "run badp exits non-zero" "$RUN_RC" "0"
BADP_COMBINED="$RUN_OUT"$'\n'"$RUN_ERR"
check_contains "badp run output (stderr+stdout) contains E_ADAPTER" "$BADP_COMBINED" "E_ADAPTER"
if ping_ok; then
  pass "daemon still answers pong after badp adapter failure"
else
  fail "daemon still answers pong after badp adapter failure" "ping failed; daemon log: $(cat "$DAEMON_LOG" 2>/dev/null)"
fi
BADP_ERR="$(inspect_field badp last_error)"
check_nonempty "inspect badp last_error is non-empty" "$BADP_ERR"
check_eq "inspect badp status == SUSPENDED" "$(inspect_field badp status)" "SUSPENDED"
check_eq "inspect badp pending_events == 1" "$(inspect_field badp pending_events)" "1"
check_eq "inspect badp generation == 1" "$(inspect_field badp generation)" "1"
check_no_leftovers "after badp failed run"

DEL_OUT="$("$HEMERA" --root "$ROOT" actor delete badp 2>&1)"
DEL_RC=$?
check_eq "delete badp exits 0" "$DEL_RC" "0"
check_contains "delete badp output" "$DEL_OUT" "deleted badp"
AFTER_DEL_OUT="$("$HEMERA" --root "$ROOT" actor inspect badp 2>&1)"
AFTER_DEL_RC=$?
check_ne "inspect deleted badp exits non-zero" "$AFTER_DEL_RC" "0"
check_contains "inspect deleted badp reports E_NOT_FOUND" "$AFTER_DEL_OUT" "E_NOT_FOUND"

# ---------------------------------------------------------------------------
# 7. Sandboxed-cell verification via probe adapter
# ---------------------------------------------------------------------------
cat >"$PROBE_PY" <<'PYEOF'
#!/usr/bin/env python3
import json
import os
import socket
import sys

PROBE_FILE = "__PROBE_FILE__"


def emit(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def write_probe():
    status = {}
    lines = []
    with open("/proc/self/status", "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            key = line.split(":", 1)[0]
            if key in ("CapEff", "NoNewPrivs", "Seccomp"):
                status[key] = line.split(":", 1)[1].strip()
                lines.append(line.rstrip("\n"))
    data = {
        "hostname": socket.gethostname(),
        "pid": os.getpid(),
        "CapEff": status.get("CapEff", ""),
        "NoNewPrivs": status.get("NoNewPrivs", ""),
        "Seccomp": status.get("Seccomp", ""),
        "status_lines": lines,
    }
    tmp = PROBE_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(data, sort_keys=True) + "\n")
    os.replace(tmp, PROBE_FILE)


def main():
    write_probe()
    emit({"t": "ready", "name": "probe", "state_version": 1})
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            continue
        kind = msg.get("t")
        if kind == "restore":
            emit({"t": "restored"})
        elif kind == "deliver":
            ev = msg.get("event") or {}
            emit({"t": "ack", "event_id": ev.get("event_id"), "reply": "{}", "state": "{}"})
        elif kind == "quiesce":
            emit({"t": "checkpoint", "state": "{}", "state_version": 1})
        elif kind == "shutdown":
            break
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
python3 - "$PROBE_PY" "$PROBE_OUT" <<'PYEOF'
import sys
path, probe_out = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8").read().replace("__PROBE_FILE__", probe_out)
open(path, "w", encoding="utf-8", newline="\n").write(text)
PYEOF
PROBE_SRC_OK=0
if [[ -s "$PROBE_PY" ]] && grep -q "$PROBE_OUT" "$PROBE_PY"; then PROBE_SRC_OK=1; fi
check_eq "probe adapter written into temp root" "$PROBE_SRC_OK" "1"

PROBE_CREATE_OUT="$("$HEMERA" --root "$ROOT" actor create probe --adapter process \
  --command "python3 $PROBE_PY" --fidelity workspace 2>&1)"
PROBE_CREATE_RC=$?
check_eq "create probe actor exits 0" "$PROBE_CREATE_RC" "0"
send_ev probe get '{}'
check_eq "send get {} to probe exits 0" "$SEND_RC" "0"
run_actor probe
check_eq "run probe exits 0" "$RUN_RC" "0"
check_eq "probe processed == 1" "$(run_field "$RUN_OUT" processed)" "1"
check_eq "probe reply == {}" "$(run_reply "$RUN_OUT")" '{}'
check_no_leftovers "after probe run"

probe_val() { # field
  python3 -c 'import json,sys
try:
    print(json.load(open(sys.argv[1], encoding="utf-8"))[sys.argv[2]])
except Exception:
    print("")
' "$PROBE_OUT" "$1" 2>/dev/null
}

check_probe_field() { # name field expected
  local name="$1" field="$2" expected="$3" actual raw
  actual="$(probe_val "$field")"
  raw="$(cat "$PROBE_OUT" 2>/dev/null || true)"
  if [[ -n "$raw" && "$actual" == "$expected" ]]; then
    pass "$name"
  else
    fail "$name" "expected [$expected], got [$actual]; raw probe content [$(flat "${raw:-<missing>}")]"
  fi
}

check_probe_field "probe hostname == hemera-cell" "hostname" "hemera-cell"
check_probe_field "probe pid == 1 (PID namespace init)" "pid" "1"
check_probe_field "probe CapEff == 0000000000000000" "CapEff" "0000000000000000"
check_probe_field "probe NoNewPrivs == 1" "NoNewPrivs" "1"
check_probe_field "probe Seccomp == 2 (filter mode)" "Seccomp" "2"

# ---------------------------------------------------------------------------
# 8. hemesandbox direct return semantics (optional sanity)
# ---------------------------------------------------------------------------
timeout 10 "$SANDBOX" --seccomp basic -- /bin/sh -c 'exit 7' >/dev/null 2>&1
SB_RC=$?
check_eq "hemesandbox direct: child exit code 7 propagated" "$SB_RC" "7"
timeout 10 "$SANDBOX" --seccomp basic -- /no/such/program-hemera-qa >/dev/null 2>&1
SB_MISSING_RC=$?
check_eq "hemesandbox direct: missing program returns 127" "$SB_MISSING_RC" "127"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
print_summary
if [[ "$FAIL_COUNT" -gt 0 ]]; then
  exit 1
fi
exit 0

#!/usr/bin/env bash
# =============================================================================
# Project Hemera - benchmark harness
#
# Measures:
#   1) sequential create latency for 1000 actors
#   2) 200-event notes batch (send/run) + reply/list verification
#   3) 20 rounds x 10 events on the same notes actor (wake/checkpoint stats)
#   4) 20 sequential Python adapter invocations + final state count check
#   5) daemon RSS after all work (1000+ idle actors)
#   6) binary sizes and total wall time
#
# Usage (from Windows):
#   wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/scripts/bench.sh
#
# Writes tests/bench-results.json (validated with python3 -m json.tool).
# =============================================================================
set -uo pipefail
export LC_ALL=C

SCRIPT_START_NS=$(date +%s%N)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO" || { echo "FAIL  repo_cd: cannot cd to $REPO"; exit 1; }
RESULTS_FILE="$REPO/tests/bench-results.json"

ROOT=""
DAEMON_PID=""
PASS_COUNT=0
FAIL_COUNT=0

pass_check() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS  %s: %s\n' "$1" "${2:-}"
}

fail_check() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'FAIL  %s: %s\n' "$1" "${2:-}"
}

check_eq() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    pass_check "$name" "expected=$expected actual=$actual"
  else
    fail_check "$name" "expected=$expected actual=$actual"
  fi
}

check_rc() {
  local name="$1" rc="$2"
  if [ "$rc" -eq 0 ]; then
    pass_check "$name" "rc=0"
  else
    fail_check "$name" "rc=$rc stderr=$(trim_err)"
  fi
}

check_uint() {
  local name="$1" value="$2"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    pass_check "$name" "value=$value"
  else
    fail_check "$name" "expected unsigned integer, got '$value'"
  fi
}

check_positive() {
  local name="$1" value="$2"
  if awk -v v="$value" 'BEGIN { exit !(v ~ /^[0-9]+([.][0-9]+)?$/ && v + 0 > 0) }'; then
    pass_check "$name" "value=$value"
  else
    fail_check "$name" "expected positive number, got '$value'"
  fi
}

now_ns() {
  date +%s%N
}

ns_to_ms() {
  awk -v s="$1" -v e="$2" 'BEGIN { printf "%.3f", (e - s) / 1000000.0 }'
}

trim_err() {
  if [ -f "$ERR_FILE" ]; then
    tr '\r\n\t' '   ' < "$ERR_FILE" | head -c 300
  fi
}

# Reads a JSON run result and emits unit-separator-delimited:
# processed, wake_us, checkpoint_us, error, reply
# (unit separator is non-whitespace, so bash read preserves empty fields)
parse_run_fields() {
  python3 - "$1" <<'PY'
import json
import sys

SEP = "\x1f"
path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError("top-level JSON is not an object")
except Exception as exc:
    msg = str(exc).replace("\t", " ").replace("\r", " ").replace("\n", " ").replace(SEP, " ")
    print(SEP.join(["INVALID", "INVALID", "INVALID", f"JSON_ERROR: {msg}", ""]))
    raise SystemExit(0)

def clean(value):
    if value is None:
        return ""
    return str(value).replace("\t", " ").replace("\r", " ").replace("\n", " ").replace(SEP, " ")

fields = [clean(data.get(k, "")) for k in ("processed", "wake_us", "checkpoint_us", "error", "reply")]
print(SEP.join(fields))
PY
}

cleanup() {
  local rc=$?
  trap - EXIT
  if [ -n "${DAEMON_PID:-}" ] && kill -0 "$DAEMON_PID" 2>/dev/null; then
    kill "$DAEMON_PID" 2>/dev/null || true
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  if [ -n "${ROOT:-}" ] && [ -d "$ROOT" ]; then
    rm -rf "$ROOT"
  fi
  exit "$rc"
}
trap cleanup EXIT

ROOT="$(mktemp -d /tmp/hemera-bench.XXXXXX)" || { echo "FAIL  mktemp: could not create temp root"; exit 1; }
RUNS="$ROOT/run-json"
mkdir -p "$RUNS"
ERR_FILE="$ROOT/last.err"
: > "$ERR_FILE"

RESULTS_FILE="$RESULTS_FILE"
NOTES_ROUNDS_TSV="$ROOT/notes-rounds.tsv"
PY_INVOCATIONS_TSV="$ROOT/py-invocations.tsv"
: > "$NOTES_ROUNDS_TSV"
: > "$PY_INVOCATIONS_TSV"

# Capture environment metadata.
ENV_TIMESTAMP_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ENV_KERNEL="$(uname -r 2>/dev/null || echo unknown)"
ENV_NPROC="$(nproc 2>/dev/null || echo unknown)"
ENV_DISTRO="$( ( . /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}" ) )"
ENV_PYTHON_VERSION="$(python3 --version 2>&1 | head -n1)"
ENV_HEMERA_VERSION="$(./hemera version 2>&1 | head -n1)"
ENV_CPU_MODEL="$(awk -F: '/^model name/{sub(/^[ \t]+/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
BLOOD_BIN="$(command -v blood 2>/dev/null || true)"
[ -n "$BLOOD_BIN" ] || { [ -x "$HOME/blood/blood" ] && BLOOD_BIN="$HOME/blood/blood"; }
if [ -n "$BLOOD_BIN" ]; then
  ENV_BLOOD_VERSION="$("$BLOOD_BIN" --version 2>&1 | head -n1)"
else
  # Fall back to the Blood version embedded in the Hemera binary banner.
  ENV_BLOOD_VERSION="$(printf '%s' "$ENV_HEMERA_VERSION" | sed -n 's/.*Blood \([0-9][0-9.]*\).*/\1/p')"
  [ -n "$ENV_BLOOD_VERSION" ] || ENV_BLOOD_VERSION="unknown"
fi
[ -n "$ENV_CPU_MODEL" ] || ENV_CPU_MODEL="unknown"

# -----------------------------------------------------------------------------
# Start daemon and wait for readiness (max ~3s).
# -----------------------------------------------------------------------------
./hemera --root "$ROOT" daemon >"$ROOT/daemon.out" 2>"$ROOT/daemon.err" &
DAEMON_PID=$!

READY=0
for _ in $(seq 1 60); do
  if ./hemera --root "$ROOT" ping >/dev/null 2>&1; then
    READY=1
    break
  fi
  if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    break
  fi
  sleep 0.05
done

if [ "$READY" -eq 1 ]; then
  pass_check "daemon_ready" "ping pong on root $ROOT"
else
  fail_check "daemon_ready" "daemon did not answer ping; stderr=$(tr '\r\n' '  ' < "$ROOT/daemon.err" 2>/dev/null | head -c 500)"
  echo "=== Summary ==="
  echo "PASS: $PASS_COUNT"
  echo "FAIL: $FAIL_COUNT"
  exit 1
fi

# -----------------------------------------------------------------------------
# 1) Create 1000 actors (a0001..a1000, builtin:counter)
# -----------------------------------------------------------------------------
CREATE_REQUESTED=1000
CREATE_ERRORS=0
FIRST_CREATE_ERROR=""
t0=$(now_ns)
for i in $(seq 1 "$CREATE_REQUESTED"); do
  actor_name=$(printf 'a%04d' "$i")
  if ! ./hemera --root "$ROOT" actor create "$actor_name" --adapter builtin:counter >/dev/null 2>"$ERR_FILE"; then
    CREATE_ERRORS=$((CREATE_ERRORS + 1))
    if [ -z "$FIRST_CREATE_ERROR" ]; then
      FIRST_CREATE_ERROR="$actor_name: $(trim_err)"
    fi
  fi
done
t1=$(now_ns)
CREATE_TOTAL_MS=$(ns_to_ms "$t0" "$t1")
CREATE_SUCCESS_COUNT=$((CREATE_REQUESTED - CREATE_ERRORS))

check_eq "create_1000_command_errors" 0 "$CREATE_ERRORS"
if [ -n "$FIRST_CREATE_ERROR" ]; then
  echo "      first create error: $FIRST_CREATE_ERROR"
fi
check_eq "create_1000_created_count" 1000 "$CREATE_SUCCESS_COUNT"
check_positive "create_1000_total_ms_positive" "$CREATE_TOTAL_MS"

# Verify count via actor list --json; list time is measured separately.
LIST_JSON="$ROOT/actor-list.json"
t0=$(now_ns)
./hemera --root "$ROOT" --json actor list >"$LIST_JSON" 2>"$ERR_FILE"
list_rc=$?
t1=$(now_ns)
CREATE_LIST_MS=$(ns_to_ms "$t0" "$t1")
check_rc "actor_list_json_rc" "$list_rc"

LIST_COUNT="$(python3 - "$LIST_JSON" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, list):
        print(len(data))
    else:
        print("INVALID")
except Exception:
    print("INVALID")
PY
)"
check_eq "actor_list_json_len" 1000 "$LIST_COUNT"
check_positive "actor_list_json_time_ms_positive" "$CREATE_LIST_MS"

# -----------------------------------------------------------------------------
# 2) Notes actor: 200-event batch + verification
# -----------------------------------------------------------------------------
./hemera --root "$ROOT" actor create bench_notes --adapter builtin:notes >/dev/null 2>"$ERR_FILE"
notes_create_rc=$?
check_rc "notes_create_rc" "$notes_create_rc"

NOTES_SEND_ERRORS=0
FIRST_NOTES_SEND_ERROR=""
t0=$(now_ns)
for i in $(seq 1 200); do
  printf -v payload '{"text":"batch-%04d"}' "$i"
  if ! ./hemera --root "$ROOT" actor send bench_notes --kind add --payload "$payload" >/dev/null 2>"$ERR_FILE"; then
    NOTES_SEND_ERRORS=$((NOTES_SEND_ERRORS + 1))
    if [ -z "$FIRST_NOTES_SEND_ERROR" ]; then
      FIRST_NOTES_SEND_ERROR="event $i: $(trim_err)"
    fi
  fi
done
t1=$(now_ns)
NOTES_SEND_MS=$(ns_to_ms "$t0" "$t1")
check_eq "notes_batch_200_send_errors" 0 "$NOTES_SEND_ERRORS"
if [ -n "$FIRST_NOTES_SEND_ERROR" ]; then
  echo "      first send error: $FIRST_NOTES_SEND_ERROR"
fi
check_positive "notes_batch_send_ms_positive" "$NOTES_SEND_MS"

NOTES_BATCH_JSON="$RUNS/notes-batch-run.json"
t0=$(now_ns)
./hemera --root "$ROOT" --json actor run bench_notes >"$NOTES_BATCH_JSON" 2>"$ERR_FILE"
notes_run_rc=$?
t1=$(now_ns)
NOTES_RUN_MS=$(ns_to_ms "$t0" "$t1")
check_rc "notes_batch_run_rc" "$notes_run_rc"
check_positive "notes_batch_run_ms_positive" "$NOTES_RUN_MS"

NOTES_PARSE=$(parse_run_fields "$NOTES_BATCH_JSON")
IFS=$'\x1f' read -r NOTES_PROCESSED NOTES_WAKE_US NOTES_CHECKPOINT_US NOTES_RUN_ERROR NOTES_REPLY_RAW <<< "$NOTES_PARSE"
check_eq "notes_batch_processed" 200 "${NOTES_PROCESSED:-}"
check_uint "notes_batch_wake_us_numeric" "${NOTES_WAKE_US:-}"
check_uint "notes_batch_checkpoint_us_numeric" "${NOTES_CHECKPOINT_US:-}"
if [ -z "${NOTES_RUN_ERROR:-}" ]; then
  pass_check "notes_batch_run_error_empty" 'error=""'
else
  fail_check "notes_batch_run_error_empty" "error=$NOTES_RUN_ERROR"
fi

REPLY_FIELDS=$(python3 - "${NOTES_REPLY_RAW:-}" <<'PY'
import json
import sys
try:
    reply = json.loads(sys.argv[1])
    if not isinstance(reply, dict):
        raise ValueError("reply is not an object")
    print(f"{reply.get('added', '')}\x1f{reply.get('count', '')}")
except Exception:
    print("INVALID\x1fINVALID")
PY
)
IFS=$'\x1f' read -r NOTES_REPLY_ADDED NOTES_REPLY_COUNT <<< "$REPLY_FIELDS"
check_eq "notes_batch_reply_added" "batch-0200" "${NOTES_REPLY_ADDED:-}"
check_eq "notes_batch_reply_count" 200 "${NOTES_REPLY_COUNT:-}"

# Verify the notes list (one extra send/run, outside the batch metrics).
./hemera --root "$ROOT" actor send bench_notes --kind list >/dev/null 2>"$ERR_FILE"
notes_list_send_rc=$?
check_rc "notes_list_send_rc" "$notes_list_send_rc"
NOTES_LIST_JSON="$RUNS/notes-list-run.json"
./hemera --root "$ROOT" --json actor run bench_notes >"$NOTES_LIST_JSON" 2>"$ERR_FILE"
notes_list_run_rc=$?
check_rc "notes_list_run_rc" "$notes_list_run_rc"

NOTES_LIST_COUNT=$(python3 - "$NOTES_LIST_JSON" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f)
    if data.get("processed") != 1:
        raise ValueError("processed != 1")
    reply = data.get("reply", "{}")
    if isinstance(reply, str):
        reply = json.loads(reply)
    notes = reply.get("notes")
    if not isinstance(notes, list):
        raise ValueError("reply.notes is not a list")
    if len(set(notes)) != len(notes):
        raise ValueError("duplicate notes in list")
    print(len(notes))
except Exception:
    print("INVALID")
PY
)
check_eq "notes_list_count_after_batch" 200 "$NOTES_LIST_COUNT"

# -----------------------------------------------------------------------------
# 3) 20 rounds x 10 events on the same notes actor (wake/checkpoint stats)
# -----------------------------------------------------------------------------
ROUND_SEND_ERRORS=0
FIRST_ROUND_SEND_ERROR=""
ROUND_RUN_ERRORS=0
FIRST_ROUND_RUN_ERROR=""
ROUND_PROCESSED_OK=0
ROUND_ERROR_FIELDS=0
ROUND_VALUE_ERRORS=0
FIRST_ROUND_VALUE_ERROR=""

for r in $(seq 1 20); do
  for j in $(seq 1 10); do
    printf -v payload '{"text":"round-%02d-%02d"}' "$r" "$j"
    if ! ./hemera --root "$ROOT" actor send bench_notes --kind add --payload "$payload" >/dev/null 2>"$ERR_FILE"; then
      if [ "$ROUND_SEND_ERRORS" -eq 0 ]; then
        FIRST_ROUND_SEND_ERROR="round $r event $j: $(trim_err)"
      fi
      ROUND_SEND_ERRORS=$((ROUND_SEND_ERRORS + 1))
    fi
  done

  ROUND_JSON="$RUNS/$(printf 'notes-round-%02d.json' "$r")"
  ./hemera --root "$ROOT" --json actor run bench_notes >"$ROUND_JSON" 2>"$ERR_FILE"
  round_run_rc=$?
  if [ "$round_run_rc" -ne 0 ]; then
    if [ "$ROUND_RUN_ERRORS" -eq 0 ]; then
      FIRST_ROUND_RUN_ERROR="round $r: $(trim_err)"
    fi
    ROUND_RUN_ERRORS=$((ROUND_RUN_ERRORS + 1))
  fi

  ROUND_PARSE=$(parse_run_fields "$ROUND_JSON")
  IFS=$'\x1f' read -r r_processed r_wake r_checkpoint r_error r_reply <<< "$ROUND_PARSE"
  if [ "${r_processed:-}" = "10" ]; then
    ROUND_PROCESSED_OK=$((ROUND_PROCESSED_OK + 1))
  fi
  if [ -n "${r_error:-}" ]; then
    ROUND_ERROR_FIELDS=$((ROUND_ERROR_FIELDS + 1))
  fi
  if [[ "${r_wake:-}" =~ ^[0-9]+$ ]] && [[ "${r_checkpoint:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\t%s\t%s\t%s\n' "$r" "${r_processed:-INVALID}" "$r_wake" "$r_checkpoint" >> "$NOTES_ROUNDS_TSV"
  else
    if [ "$ROUND_VALUE_ERRORS" -eq 0 ]; then
      FIRST_ROUND_VALUE_ERROR="round $r: processed=$r_processed wake_us=$r_wake checkpoint_us=$r_checkpoint"
    fi
    ROUND_VALUE_ERRORS=$((ROUND_VALUE_ERRORS + 1))
  fi
done

NOTES_ROUND_SAMPLES=$(wc -l < "$NOTES_ROUNDS_TSV" | tr -d '[:space:]')
check_eq "notes_rounds_sends_rc" 0 "$ROUND_SEND_ERRORS"
if [ -n "$FIRST_ROUND_SEND_ERROR" ]; then
  echo "      first round send error: $FIRST_ROUND_SEND_ERROR"
fi
check_eq "notes_rounds_runs_rc" 0 "$ROUND_RUN_ERRORS"
if [ -n "$FIRST_ROUND_RUN_ERROR" ]; then
  echo "      first round run error: $FIRST_ROUND_RUN_ERROR"
fi
check_eq "notes_rounds_processed_10_each" 20 "$ROUND_PROCESSED_OK"
check_eq "notes_rounds_errors_empty" 0 "$ROUND_ERROR_FIELDS"
check_eq "notes_rounds_numeric_values" 0 "$ROUND_VALUE_ERRORS"
if [ -n "$FIRST_ROUND_VALUE_ERROR" ]; then
  echo "      first round value error: $FIRST_ROUND_VALUE_ERROR"
fi
check_eq "notes_rounds_samples_collected" 20 "$NOTES_ROUND_SAMPLES"

# -----------------------------------------------------------------------------
# 4) Python adapter: warmup + 20 sequential invocations + final count check
# -----------------------------------------------------------------------------
PY_CMD="python3 $REPO/adapters/python_adapter.py"
./hemera --root "$ROOT" actor create bench_py --adapter process --command "$PY_CMD" --fidelity logical >/dev/null 2>"$ERR_FILE"
py_create_rc=$?
check_rc "python_create_rc" "$py_create_rc"

# Warmup uses read-only get so the final count after 20 inc events is 20.
./hemera --root "$ROOT" actor send bench_py --kind get --payload '{"key":"warmup"}' >/dev/null 2>"$ERR_FILE"
py_warm_send_rc=$?
check_rc "python_warmup_send_rc" "$py_warm_send_rc"
PY_WARMUP_JSON="$RUNS/python-warmup.json"
./hemera --root "$ROOT" --json actor run bench_py >"$PY_WARMUP_JSON" 2>"$ERR_FILE"
py_warm_run_rc=$?
check_rc "python_warmup_run_rc" "$py_warm_run_rc"

WARM_PARSE=$(parse_run_fields "$PY_WARMUP_JSON")
IFS=$'\x1f' read -r PY_WARMUP_PROCESSED PY_WARMUP_WAKE_US PY_WARMUP_CHECKPOINT_US w_error w_reply <<< "$WARM_PARSE"
check_eq "python_warmup_processed" 1 "${PY_WARMUP_PROCESSED:-}"
check_uint "python_warmup_wake_us_numeric" "${PY_WARMUP_WAKE_US:-}"
check_uint "python_warmup_checkpoint_us_numeric" "${PY_WARMUP_CHECKPOINT_US:-}"

PY_SEND_ERRORS=0
FIRST_PY_SEND_ERROR=""
PY_RUN_ERRORS=0
FIRST_PY_RUN_ERROR=""
PY_PROCESSED_OK=0
PY_ERROR_FIELDS=0
PY_VALUE_ERRORS=0
FIRST_PY_VALUE_ERROR=""

for r in $(seq 1 20); do
  if ! ./hemera --root "$ROOT" actor send bench_py --kind inc --payload '{"by":1}' >/dev/null 2>"$ERR_FILE"; then
    if [ "$PY_SEND_ERRORS" -eq 0 ]; then
      FIRST_PY_SEND_ERROR="invocation $r: $(trim_err)"
    fi
    PY_SEND_ERRORS=$((PY_SEND_ERRORS + 1))
  fi

  PY_JSON="$RUNS/$(printf 'python-invocation-%02d.json' "$r")"
  ./hemera --root "$ROOT" --json actor run bench_py >"$PY_JSON" 2>"$ERR_FILE"
  py_run_rc=$?
  if [ "$py_run_rc" -ne 0 ]; then
    if [ "$PY_RUN_ERRORS" -eq 0 ]; then
      FIRST_PY_RUN_ERROR="invocation $r: $(trim_err)"
    fi
    PY_RUN_ERRORS=$((PY_RUN_ERRORS + 1))
  fi

  PY_PARSE=$(parse_run_fields "$PY_JSON")
  IFS=$'\x1f' read -r p_processed p_wake p_checkpoint p_error p_reply <<< "$PY_PARSE"
  if [ "${p_processed:-}" = "1" ]; then
    PY_PROCESSED_OK=$((PY_PROCESSED_OK + 1))
  fi
  if [ -n "${p_error:-}" ]; then
    PY_ERROR_FIELDS=$((PY_ERROR_FIELDS + 1))
  fi
  if [[ "${p_wake:-}" =~ ^[0-9]+$ ]] && [[ "${p_checkpoint:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\t%s\t%s\t%s\n' "$r" "${p_processed:-INVALID}" "$p_wake" "$p_checkpoint" >> "$PY_INVOCATIONS_TSV"
  else
    if [ "$PY_VALUE_ERRORS" -eq 0 ]; then
      FIRST_PY_VALUE_ERROR="invocation $r: processed=$p_processed wake_us=$p_wake checkpoint_us=$p_checkpoint"
    fi
    PY_VALUE_ERRORS=$((PY_VALUE_ERRORS + 1))
  fi
done

PY_SAMPLES=$(wc -l < "$PY_INVOCATIONS_TSV" | tr -d '[:space:]')
check_eq "python_20_send_errors" 0 "$PY_SEND_ERRORS"
if [ -n "$FIRST_PY_SEND_ERROR" ]; then
  echo "      first python send error: $FIRST_PY_SEND_ERROR"
fi
check_eq "python_20_run_rc_errors" 0 "$PY_RUN_ERRORS"
if [ -n "$FIRST_PY_RUN_ERROR" ]; then
  echo "      first python run error: $FIRST_PY_RUN_ERROR"
fi
check_eq "python_20_processed_1_each" 20 "$PY_PROCESSED_OK"
check_eq "python_20_errors_empty" 0 "$PY_ERROR_FIELDS"
check_eq "python_20_numeric_values" 0 "$PY_VALUE_ERRORS"
if [ -n "$FIRST_PY_VALUE_ERROR" ]; then
  echo "      first python value error: $FIRST_PY_VALUE_ERROR"
fi
check_eq "python_20_samples_collected" 20 "$PY_SAMPLES"

# Final state check via a read-only get event (not included in timing stats).
./hemera --root "$ROOT" actor send bench_py --kind get --payload '{"key":"warmup"}' >/dev/null 2>"$ERR_FILE"
py_final_send_rc=$?
check_rc "python_final_get_send_rc" "$py_final_send_rc"
PY_FINAL_JSON="$RUNS/python-final-get.json"
./hemera --root "$ROOT" --json actor run bench_py >"$PY_FINAL_JSON" 2>"$ERR_FILE"
py_final_run_rc=$?
check_rc "python_final_get_run_rc" "$py_final_run_rc"
FINAL_PARSE=$(parse_run_fields "$PY_FINAL_JSON")
IFS=$'\x1f' read -r PY_FINAL_PROCESSED f_wake f_checkpoint f_error f_reply <<< "$FINAL_PARSE"
check_eq "python_final_get_processed" 1 "${PY_FINAL_PROCESSED:-}"
PY_FINAL_COUNT=$(python3 - "$PY_FINAL_JSON" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f)
    reply = data.get("reply")
    if isinstance(reply, str):
        reply = json.loads(reply)
    if not isinstance(reply, dict):
        raise ValueError("reply is not an object")
    count = reply.get("count")
    if not isinstance(count, int) or isinstance(count, bool):
        raise ValueError("reply.count is not an int")
    print(count)
except Exception:
    print("INVALID")
PY
)
check_eq "python_final_state_count" 20 "$PY_FINAL_COUNT"

# -----------------------------------------------------------------------------
# 5) Daemon RSS after all work (1000+ idle actors)
# -----------------------------------------------------------------------------
if kill -0 "$DAEMON_PID" 2>/dev/null; then
  daemon_alive=1
else
  daemon_alive=0
fi
check_eq "daemon_alive_after_benchmarks" 1 "$daemon_alive"

DAEMON_RSS_KB=$(ps -o rss= -p "$DAEMON_PID" 2>/dev/null | tr -dc '0-9')
DAEMON_VMRSS_KB=$(awk '/^VmRSS:/{print $2; exit}' "/proc/$DAEMON_PID/status" 2>/dev/null || true)
check_positive "daemon_rss_kb_numeric" "${DAEMON_RSS_KB:-}"
check_positive "daemon_vmrss_kb_numeric" "${DAEMON_VMRSS_KB:-}"

# -----------------------------------------------------------------------------
# 6) Binary sizes + total wall time
# -----------------------------------------------------------------------------
BINARY_SIZE_BYTES=$(stat -c %s "$REPO/hemera" 2>/dev/null || true)
SANDBOX_BINARY_SIZE_BYTES=$(stat -c %s "$REPO/bin/hemesandbox" 2>/dev/null || true)
check_positive "hemera_binary_size_bytes_positive" "${BINARY_SIZE_BYTES:-}"
check_positive "hemesandbox_binary_size_bytes_positive" "${SANDBOX_BINARY_SIZE_BYTES:-}"

TOTAL_WALL_MS=$(ns_to_ms "$SCRIPT_START_NS" "$(now_ns)")

# Export everything needed by the JSON writer.
export RESULTS_FILE
export ENV_TIMESTAMP_UTC ENV_KERNEL ENV_NPROC ENV_DISTRO ENV_PYTHON_VERSION
export ENV_HEMERA_VERSION ENV_BLOOD_VERSION ENV_CPU_MODEL
export CREATE_REQUESTED CREATE_SUCCESS_COUNT CREATE_ERRORS CREATE_TOTAL_MS CREATE_LIST_MS LIST_COUNT
export NOTES_SEND_MS NOTES_RUN_MS NOTES_PROCESSED NOTES_WAKE_US NOTES_CHECKPOINT_US
export NOTES_REPLY_ADDED NOTES_REPLY_COUNT NOTES_LIST_COUNT NOTES_ROUNDS_TSV
export PY_CMD PY_WARMUP_WAKE_US PY_WARMUP_CHECKPOINT_US PY_WARMUP_PROCESSED
export PY_INVOCATIONS_TSV PY_FINAL_COUNT
export DAEMON_RSS_KB DAEMON_VMRSS_KB BINARY_SIZE_BYTES SANDBOX_BINARY_SIZE_BYTES TOTAL_WALL_MS

python3 - "$RESULTS_FILE" <<'PY'
import json
import math
import os
import sys

out_path = sys.argv[1]


def getenv(key, default=""):
    return os.environ.get(key, default)


def to_int(value, default=None):
    if value is None:
        return default
    s = str(value).strip()
    if s == "":
        return default
    try:
        return int(s)
    except Exception:
        return default


def to_float(value, default=0.0):
    try:
        return float(str(value).strip())
    except Exception:
        return default


def round_or_none(value, digits=3):
    return None if value is None else round(value, digits)


def read_tsv(path):
    rows = []
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\r\n")
                if line:
                    rows.append(line.split("\t"))
    except FileNotFoundError:
        pass
    return rows


PERCENTILE_METHOD = "linear interpolation on sorted sample: index=(n-1)*p (NumPy/R type 7)"


def percentile(sorted_values, p):
    n = len(sorted_values)
    if n == 0:
        return None
    pos = (n - 1) * p
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return float(sorted_values[lo])
    return sorted_values[lo] + (sorted_values[hi] - sorted_values[lo]) * (pos - lo)


def stats(values):
    if not values:
        return {"min": None, "median": None, "p50": None, "p95": None, "max": None}
    ordered = sorted(values)
    med = percentile(ordered, 0.5)
    return {
        "min": ordered[0],
        "median": round(med, 3),
        "p50": round(med, 3),
        "p95": round(percentile(ordered, 0.95), 3),
        "max": ordered[-1],
    }


# --- environment -------------------------------------------------------------
env_block = {
    "timestamp_utc": getenv("ENV_TIMESTAMP_UTC"),
    "kernel": getenv("ENV_KERNEL"),
    "nproc": to_int(getenv("ENV_NPROC")),
    "distro": getenv("ENV_DISTRO"),
    "python_version": getenv("ENV_PYTHON_VERSION"),
    "hemera_version": getenv("ENV_HEMERA_VERSION"),
    "blood_version": getenv("ENV_BLOOD_VERSION"),
    "cpu_model": getenv("ENV_CPU_MODEL"),
}

# --- 1) create 1000 ----------------------------------------------------------
create_requested = to_int(getenv("CREATE_REQUESTED"), 1000)
create_count = to_int(getenv("CREATE_SUCCESS_COUNT"), 0) or 0
create_total_ms = to_float(getenv("CREATE_TOTAL_MS"), 0.0)
create_list_ms = to_float(getenv("CREATE_LIST_MS"), 0.0)
list_count_raw = getenv("LIST_COUNT")
list_count = to_int(list_count_raw)
create_block = {
    "count": create_count,
    "requested": create_requested,
    "adapter": "builtin:counter",
    "total_ms": round_or_none(create_total_ms, 3),
    "avg_ms_per_actor": round(create_total_ms / create_count, 4) if create_count > 0 else None,
    "actors_per_sec": round((create_count * 1000.0) / create_total_ms, 2) if create_total_ms > 0 else None,
    "create_errors": to_int(getenv("CREATE_ERRORS"), 0),
    "list_verified_count": list_count if list_count is not None else list_count_raw,
    "list_time_ms": round_or_none(create_list_ms, 3),
}

# --- 2) notes 200 batch ------------------------------------------------------
notes_send_ms = to_float(getenv("NOTES_SEND_MS"), 0.0)
notes_run_ms = to_float(getenv("NOTES_RUN_MS"), 0.0)
notes_processed_raw = getenv("NOTES_PROCESSED")
notes_processed = to_int(notes_processed_raw)
notes_list_count_raw = getenv("NOTES_LIST_COUNT")
notes_list_count = to_int(notes_list_count_raw)
notes_batch = {
    "events": 200,
    "send_ms": round_or_none(notes_send_ms, 3),
    "run_ms": round_or_none(notes_run_ms, 3),
    "batch_events_per_sec_run": round(200.0 / (notes_run_ms / 1000.0), 2) if notes_run_ms > 0 else None,
    "batch_events_per_sec_end_to_end": round(200.0 / ((notes_send_ms + notes_run_ms) / 1000.0), 2)
    if (notes_send_ms + notes_run_ms) > 0
    else None,
    "wake_us": to_int(getenv("NOTES_WAKE_US")),
    "checkpoint_us": to_int(getenv("NOTES_CHECKPOINT_US")),
    "processed": notes_processed if notes_processed is not None else notes_processed_raw,
    "reply_added": getenv("NOTES_REPLY_ADDED"),
    "reply_count": to_int(getenv("NOTES_REPLY_COUNT")),
    "list_count": notes_list_count if notes_list_count is not None else notes_list_count_raw,
    "list_verified": notes_list_count == 200,
}

# --- 3) notes 20 rounds x 10 events -----------------------------------------
notes_round_rows = read_tsv(getenv("NOTES_ROUNDS_TSV"))
notes_per_round = []
notes_wake_values = []
notes_checkpoint_values = []
for parts in notes_round_rows:
    if len(parts) < 4:
        continue
    try:
        round_no = int(parts[0])
        processed = int(parts[1])
        wake_us = int(parts[2])
        checkpoint_us = int(parts[3])
    except ValueError:
        continue
    notes_per_round.append(
        {
            "round": round_no,
            "processed": processed,
            "wake_us": wake_us,
            "checkpoint_us": checkpoint_us,
        }
    )
    notes_wake_values.append(wake_us)
    notes_checkpoint_values.append(checkpoint_us)

notes_rounds = {
    "rounds": 20,
    "events_per_round": 10,
    "samples": len(notes_per_round),
    "percentile_method": PERCENTILE_METHOD,
    "wake_us": stats(notes_wake_values),
    "checkpoint_us": stats(notes_checkpoint_values),
    "wake_us_values": notes_wake_values,
    "checkpoint_us_values": notes_checkpoint_values,
    "per_round": notes_per_round,
}

# --- 4) python adapter 20 invocations ---------------------------------------
py_rows = read_tsv(getenv("PY_INVOCATIONS_TSV"))
py_per_invocation = []
py_wake_values = []
py_checkpoint_values = []
for parts in py_rows:
    if len(parts) < 4:
        continue
    try:
        invocation = int(parts[0])
        processed = int(parts[1])
        wake_us = int(parts[2])
        checkpoint_us = int(parts[3])
    except ValueError:
        continue
    py_per_invocation.append(
        {
            "invocation": invocation,
            "processed": processed,
            "wake_us": wake_us,
            "checkpoint_us": checkpoint_us,
        }
    )
    py_wake_values.append(wake_us)
    py_checkpoint_values.append(checkpoint_us)

python_block = {
    "invocations": 20,
    "samples": len(py_per_invocation),
    "adapter": "process",
    "command": getenv("PY_CMD"),
    "fidelity": "logical",
    "warmup_event": 'get {"key":"warmup"}',
    "warmup_processed": to_int(getenv("PY_WARMUP_PROCESSED")),
    "warmup_wake_us": to_int(getenv("PY_WARMUP_WAKE_US")),
    "warmup_checkpoint_us": to_int(getenv("PY_WARMUP_CHECKPOINT_US")),
    "percentile_method": PERCENTILE_METHOD,
    "wake_us": stats(py_wake_values),
    "checkpoint_us": stats(py_checkpoint_values),
    "wake_us_values": py_wake_values,
    "checkpoint_us_values": py_checkpoint_values,
    "per_invocation": py_per_invocation,
    "final_count": to_int(getenv("PY_FINAL_COUNT")),
    "final_count_method": "get event reply.count (read-only warmup get + 20 inc)",
}

# --- 5/6) RSS, sizes, total wall --------------------------------------------
result = {
    "env": env_block,
    "create_1000": create_block,
    "notes_200_batch": notes_batch,
    "notes_10_event_rounds": notes_rounds,
    "python_adapter_20": python_block,
    "daemon_rss_kb": to_int(getenv("DAEMON_RSS_KB")),
    "daemon_vmrss_kb": to_int(getenv("DAEMON_VMRSS_KB")),
    "binary_size_bytes": to_int(getenv("BINARY_SIZE_BYTES")),
    "sandbox_binary_size_bytes": to_int(getenv("SANDBOX_BINARY_SIZE_BYTES")),
    "total_wall_ms": round(to_float(getenv("TOTAL_WALL_MS"), 0.0), 3),
}

with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    json.dump(result, f, indent=2, ensure_ascii=False)
    f.write("\n")


# --- table -------------------------------------------------------------------
def fmt(value, digits=3):
    if value is None:
        return "null"
    if isinstance(value, float):
        return f"{value:.{digits}f}"
    return str(value)


def stat_row(label, st):
    return [
        (f"{label}.min", fmt(st["min"])),
        (f"{label}.median", fmt(st["median"])),
        (f"{label}.p50", fmt(st["p50"])),
        (f"{label}.p95", fmt(st["p95"])),
        (f"{label}.max", fmt(st["max"])),
    ]


table = [
    ("env.kernel", env_block["kernel"]),
    ("env.nproc", fmt(env_block["nproc"])),
    ("create_1000.count", fmt(create_block["count"])),
    ("create_1000.total_ms", fmt(create_block["total_ms"])),
    ("create_1000.avg_ms_per_actor", fmt(create_block["avg_ms_per_actor"], 4)),
    ("create_1000.actors_per_sec", fmt(create_block["actors_per_sec"], 2)),
    ("create_1000.list_verified_count", fmt(create_block["list_verified_count"])),
    ("create_1000.list_time_ms", fmt(create_block["list_time_ms"])),
    ("notes_200_batch.events", fmt(notes_batch["events"])),
    ("notes_200_batch.send_ms", fmt(notes_batch["send_ms"])),
    ("notes_200_batch.run_ms", fmt(notes_batch["run_ms"])),
    ("notes_200_batch.events_per_sec_run", fmt(notes_batch["batch_events_per_sec_run"], 2)),
    ("notes_200_batch.events_per_sec_end_to_end", fmt(notes_batch["batch_events_per_sec_end_to_end"], 2)),
    ("notes_200_batch.wake_us", fmt(notes_batch["wake_us"])),
    ("notes_200_batch.checkpoint_us", fmt(notes_batch["checkpoint_us"])),
    ("notes_200_batch.processed", fmt(notes_batch["processed"])),
    ("notes_200_batch.reply_count", fmt(notes_batch["reply_count"])),
    ("notes_200_batch.list_count", fmt(notes_batch["list_count"])),
    ("notes_10_event_rounds.samples", fmt(notes_rounds["samples"])),
]
table.extend(stat_row("notes_10_event_rounds.wake_us", notes_rounds["wake_us"]))
table.extend(stat_row("notes_10_event_rounds.checkpoint_us", notes_rounds["checkpoint_us"]))
table.extend(
    [
        ("python_adapter_20.samples", fmt(python_block["samples"])),
        ("python_adapter_20.warmup_wake_us", fmt(python_block["warmup_wake_us"])),
    ]
)
table.extend(stat_row("python_adapter_20.wake_us", python_block["wake_us"]))
table.extend(stat_row("python_adapter_20.checkpoint_us", python_block["checkpoint_us"]))
table.extend(
    [
        ("python_adapter_20.final_count", fmt(python_block["final_count"])),
        ("daemon_rss_kb", fmt(result["daemon_rss_kb"])),
        ("daemon_vmrss_kb", fmt(result["daemon_vmrss_kb"])),
        ("binary_size_bytes", fmt(result["binary_size_bytes"])),
        ("sandbox_binary_size_bytes", fmt(result["sandbox_binary_size_bytes"])),
        ("total_wall_ms", fmt(result["total_wall_ms"])),
    ]
)

print()
print("=== Hemera Benchmark Results ===")
print(f"{'Metric':<48} {'Value':>18}")
print("-" * 68)
for label, value in table:
    print(f"{label:<48} {value:>18}")
print()
print("notes_10_event_rounds.wake_us values: " + " ".join(str(v) for v in notes_wake_values))
print("notes_10_event_rounds.checkpoint_us values: " + " ".join(str(v) for v in notes_checkpoint_values))
print("python_adapter_20.wake_us values: " + " ".join(str(v) for v in py_wake_values))
print("python_adapter_20.checkpoint_us values: " + " ".join(str(v) for v in py_checkpoint_values))
PY

JSON_VALID=0
if python3 -m json.tool "$RESULTS_FILE" >/dev/null 2>"$ERR_FILE"; then
  JSON_VALID=1
fi
if [ "$JSON_VALID" -eq 1 ]; then
  pass_check "bench_results_json_valid" "python3 -m json.tool $RESULTS_FILE"
else
  fail_check "bench_results_json_valid" "python3 -m json.tool failed: $(trim_err)"
fi

echo
echo "=== Summary ==="
echo "PASS: $PASS_COUNT"
echo "FAIL: $FAIL_COUNT"
echo "results: $RESULTS_FILE"

if [ "$FAIL_COUNT" -ne 0 ]; then
  exit 1
fi
exit 0

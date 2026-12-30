#!/usr/bin/env bash
# Hemera integration test: built-in actors, CLI/JSON, workspace persistence,
# error paths, daemon restart, and sandbox isolation.
# Re-runnable: uses a fresh temp root under /tmp and cleans up on exit.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO" || { echo "cannot cd to repo $REPO"; exit 1; }

HEMERA="./hemera"
SANDBOX="./bin/hemesandbox"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$1"; }
fail() {
  FAIL=$((FAIL + 1))
  if [ -n "${2:-}" ]; then
    printf 'FAIL: %s -- %s\n' "$1" "$2"
  else
    printf 'FAIL: %s\n' "$1"
  fi
}

flat() { printf '%s' "$1" | tr '\n' '|'; }

check_rc0() { # name rc detail
  if [ "$2" -eq 0 ]; then pass "$1"; else fail "$1" "${3:-rc=$2}"; fi
}

check_eq() { # name actual expected
  if [ "$2" = "$3" ]; then
    pass "$1"
  else
    fail "$1" "expected [$3] got [$2]"
  fi
}

check_contains() { # name haystack needle
  if [[ "$2" == *"$3"* ]]; then
    pass "$1"
  else
    fail "$1" "expected to contain [$3]; got [$(flat "$2")]"
  fi
}

check_not_contains() { # name haystack needle
  if [[ "$2" != *"$3"* ]]; then
    pass "$1"
  else
    fail "$1" "expected NOT to contain [$3]; got [$(flat "$2")]"
  fi
}

check_line() { # name text exact-line
  if printf '%s\n' "$2" | grep -Fxq -- "$3"; then
    pass "$1"
  else
    fail "$1" "missing line [$3]; got [$(flat "$2")]"
  fi
}

check_match() { # name text egrep-regex
  if printf '%s\n' "$2" | grep -Eq -- "$3"; then
    pass "$1"
  else
    fail "$1" "no line matching /$3/; got [$(flat "$2")]"
  fi
}

TEMP_ROOT="$(mktemp -d /tmp/hemera-it.XXXXXX)"
ROOT="$TEMP_ROOT/root"
DAEMON_LOG="$TEMP_ROOT/daemon.log"
ERR_FILE="$TEMP_ROOT/stderr.txt"
DAEMON_PID=""

cleanup() {
  if [ -n "${DAEMON_PID:-}" ] && kill -0 "$DAEMON_PID" 2>/dev/null; then
    kill -TERM "$DAEMON_PID" 2>/dev/null || true
    for _ in $(seq 1 40); do
      kill -0 "$DAEMON_PID" 2>/dev/null || break
      sleep 0.05
    done
    if kill -0 "$DAEMON_PID" 2>/dev/null; then
      kill -KILL "$DAEMON_PID" 2>/dev/null || true
    fi
    wait "$DAEMON_PID" 2>/dev/null || true
  fi
  DAEMON_PID=""
  if [ -n "${TEMP_ROOT:-}" ] && [ -e "$TEMP_ROOT" ]; then
    rm -rf "$TEMP_ROOT"
  fi
}
trap cleanup EXIT

start_daemon() {
  "$HEMERA" --root "$ROOT" daemon >>"$DAEMON_LOG" 2>&1 &
  DAEMON_PID=$!
  local i out
  for i in $(seq 1 60); do
    if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
      return 1
    fi
    out="$("$HEMERA" --root "$ROOT" ping 2>/dev/null || true)"
    if [ "$out" = "pong" ]; then
      return 0
    fi
    sleep 0.05
  done
  return 1
}

stop_daemon() {
  local pid="$1"
  kill -TERM "$pid" 2>/dev/null || return 1
  for _ in $(seq 1 60); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
}

# cli ARGS... -> sets OUT, ERR, RC
OUT=""
ERR=""
RC=0
cli() {
  OUT="$("$HEMERA" "$@" 2>"$ERR_FILE")"
  RC=$?
  ERR="$(cat "$ERR_FILE" 2>/dev/null || true)"
}

json_field() { # json python-expr-using-d
  printf '%s' "$1" | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(0 if ($2) else 1)" 2>/dev/null
}

echo "=== Hemera integration test ==="
echo "repo: $REPO"
echo "temp root: $ROOT"

# ---------------------------------------------------------------------------
# 1. version / init / daemon / ping
# ---------------------------------------------------------------------------
cli version
check_rc0 "version exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_eq "version string" "$OUT" "hemera 0.1.0 (prototype; Blood 0.0.27)"

cli --root "$ROOT" init
check_rc0 "init exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_contains "init reports data root" "$OUT" "initialised Hemera data root at $ROOT"
if [ -d "$ROOT/meta" ] && [ -d "$ROOT/actors" ]; then
  pass "init creates meta/ and actors/ directories"
else
  fail "init creates meta/ and actors/ directories" "missing under $ROOT"
fi

if start_daemon; then
  pass "daemon starts and ping returns pong"
else
  fail "daemon starts and ping returns pong" "log: $(flat "$(cat "$DAEMON_LOG" 2>/dev/null || true)")"
fi
cli --root "$ROOT" ping
check_rc0 "ping exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_eq "ping outputs pong" "$OUT" "pong"

# ---------------------------------------------------------------------------
# 2. doctor
# ---------------------------------------------------------------------------
cli --root "$ROOT" doctor
check_rc0 "doctor exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "doctor root field" "$OUT" "root: $ROOT"
check_line "doctor initialized field" "$OUT" "initialized: true"
check_line "doctor socket_present field" "$OUT" "socket_present: true"
check_match "doctor cgroup_v2 field present" "$OUT" '^cgroup_v2: (true|false)$'
check_match "doctor user_namespaces field present" "$OUT" '^user_namespaces: (true|false)$'
check_match "doctor hemesandbox_present field present" "$OUT" '^hemesandbox_present: (true|false)$'
check_contains "doctor security_profile field present" "$OUT" "security_profile:"

# ---------------------------------------------------------------------------
# 3. actor creation (builtins + manifest + invalid manifest)
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor create notes --adapter builtin:notes
check_rc0 "create notes exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_match "create notes output" "$OUT" '^created actor notes \(id act-[^)]+, status SUSPENDED\)$'

cli --root "$ROOT" actor create counter --adapter builtin:counter
check_rc0 "create counter exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_match "create counter output" "$OUT" '^created actor counter \(id act-[^)]+, status SUSPENDED\)$'

cli --root "$ROOT" actor create echo --adapter builtin:echo
check_rc0 "create echo exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_match "create echo output" "$OUT" '^created actor echo \(id act-[^)]+, status SUSPENDED\)$'

MANIFEST="$TEMP_ROOT/mnotes.manifest.json"
cat >"$MANIFEST" <<'EOF'
{
  "schema": 1,
  "name": "mnotes",
  "adapter": "builtin:notes",
  "command": "",
  "fidelity_require": "workspace",
  "fidelity_prefer": "workspace",
  "fallback": "workspace",
  "on_degrade": "notify",
  "idle_timeout_s": 0,
  "memory_mb": 256,
  "pids_max": 64,
  "workspace": true
}
EOF
cli --root "$ROOT" actor create mnotes -f "$MANIFEST"
check_rc0 "create actor via -f manifest exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_match "create actor via -f manifest output" "$OUT" '^created actor mnotes \(id act-[^)]+, status SUSPENDED\)$'

BAD_MANIFEST="$TEMP_ROOT/bad.manifest.json"
printf '%s\n' '{ "schema": 1, "name": "bad", ' >"$BAD_MANIFEST"
cli --root "$ROOT" actor create bad -f "$BAD_MANIFEST"
if [ "$RC" -ne 0 ] && { [[ "$ERR" == *E_MANIFEST* ]] || [[ "$OUT" == *E_MANIFEST* ]]; }; then
  pass "malformed manifest rejected with E_MANIFEST and non-zero exit"
else
  fail "malformed manifest rejected with E_MANIFEST and non-zero exit" "rc=$RC out=$(flat "$OUT") err=$(flat "$ERR")"
fi
cli --root "$ROOT" actor inspect bad
if [ "$RC" -ne 0 ] && [[ "$ERR" == *E_NOT_FOUND* ]]; then
  pass "malformed manifest did not create actor"
else
  fail "malformed manifest did not create actor" "rc=$RC out=$(flat "$OUT") err=$(flat "$ERR")"
fi

# ---------------------------------------------------------------------------
# 4. notes lifecycle (add x, add y, list, count, clear) + workspace + inspect
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor send notes --kind add --payload '{"text":"x"}'
check_rc0 "send notes add x exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_eq "send notes add x queued message" "$OUT" "queued event seq=1 kind=add"

cli --root "$ROOT" actor send notes --kind add --payload '{"text":"y"}'
check_rc0 "send notes add y exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_eq "send notes add y queued message" "$OUT" "queued event seq=2 kind=add"

cli --root "$ROOT" actor inspect notes
check_line "notes pending_events 2 before run" "$OUT" "pending_events: 2"

cli --root "$ROOT" actor run notes
check_rc0 "run notes exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "run notes actor line" "$OUT" "actor: notes"
check_line "run notes processed 2" "$OUT" "processed: 2"
check_line "run notes status SUSPENDED" "$OUT" "status: SUSPENDED"
check_line "run notes reply add y" "$OUT" 'reply: {"added":"y","count":2}'
check_match "run notes generation > 0" "$OUT" '^generation: [1-9][0-9]*$'

WS_NOTES="$ROOT/actors/notes/workspace/notes.json"
if [ -f "$WS_NOTES" ]; then
  pass "notes workspace notes.json exists"
else
  fail "notes workspace notes.json exists" "missing $WS_NOTES"
fi
if python3 - "$WS_NOTES" "$ROOT/actors/notes/meta.json" <<'PY'
import json, sys
ws_raw = open(sys.argv[1], "r", encoding="utf-8").read()
meta = json.load(open(sys.argv[2], "r", encoding="utf-8"))
ws = json.loads(ws_raw)
assert ws == {"notes": ["x", "y"]}, ws
assert json.loads(meta["state"]) == ws, (meta["state"], ws)
assert ws_raw == meta["state"]
PY
then
  pass "notes workspace content matches state {\"notes\":[\"x\",\"y\"]}"
else
  fail "notes workspace content matches state {\"notes\":[\"x\",\"y\"]}" "ws=$(cat "$WS_NOTES" 2>/dev/null || true)"
fi

cli --root "$ROOT" actor send notes --kind list
check_eq "send notes list queued seq=3" "$OUT" "queued event seq=3 kind=list"
cli --root "$ROOT" actor run notes
check_rc0 "run notes list exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "notes list reply" "$OUT" 'reply: {"notes":["x","y"]}'

cli --root "$ROOT" actor send notes --kind count
check_eq "send notes count queued seq=4" "$OUT" "queued event seq=4 kind=count"
cli --root "$ROOT" actor run notes
check_rc0 "run notes count exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "notes count reply" "$OUT" 'reply: {"count":2}'

# inspect text
cli --root "$ROOT" actor inspect notes
check_rc0 "inspect notes exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "inspect text name" "$OUT" "name: notes"
check_match "inspect text id" "$OUT" '^id: act-.+'
check_line "inspect text adapter" "$OUT" "adapter: builtin:notes"
check_line "inspect text status SUSPENDED" "$OUT" "status: SUSPENDED"
check_line "inspect text events_processed 4" "$OUT" "events_processed: 4"
check_line "inspect text pending_events 0" "$OUT" "pending_events: 0"
check_match "inspect text generation > 0" "$OUT" '^generation: [1-9][0-9]*$'
check_match "inspect text state_bytes > 0" "$OUT" '^state_bytes: [1-9][0-9]*$'
check_line "inspect text last_reply" "$OUT" 'last_reply: {"count":2}'
check_line "inspect text fidelity_required" "$OUT" "fidelity_required: workspace"
check_line "inspect text fidelity_actual" "$OUT" "fidelity_actual: workspace"
check_line "inspect text degraded_count 0" "$OUT" "degraded_count: 0"
check_match "inspect text last_wake_us numeric" "$OUT" '^last_wake_us: [0-9]+$'
check_match "inspect text last_checkpoint_us numeric" "$OUT" '^last_checkpoint_us: [0-9]+$'
check_line "inspect text last_error empty" "$OUT" "last_error: "

# inspect --json
cli --root "$ROOT" actor inspect notes --json
check_rc0 "inspect --json exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
if json_field "$OUT" 'd["name"]=="notes" and d["adapter"]=="builtin:notes" and d["status"]=="SUSPENDED" and d["events_processed"]==4 and d["pending_events"]==0 and d["generation"]>0 and d["state_bytes"]>0 and d["last_reply"]=="{\"count\":2}" and d["fidelity_required"]=="workspace" and d["fidelity_actual"]=="workspace" and d["degraded_count"]==0 and d["id"].startswith("act-") and d["last_error"]==""'; then
  pass "inspect --json valid JSON with expected fields"
else
  fail "inspect --json valid JSON with expected fields" "out=$(flat "$OUT")"
fi

# clear empties workspace
cli --root "$ROOT" actor send notes --kind clear
check_eq "send notes clear queued seq=5" "$OUT" "queued event seq=5 kind=clear"
cli --root "$ROOT" actor run notes
check_rc0 "run notes clear exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "notes clear reply" "$OUT" 'reply: {"notes":[]}'
if [ -f "$WS_NOTES" ] && python3 - "$WS_NOTES" "$ROOT/actors/notes/meta.json" <<'PY'
import json, sys
ws_raw = open(sys.argv[1], "r", encoding="utf-8").read()
meta = json.load(open(sys.argv[2], "r", encoding="utf-8"))
assert json.loads(ws_raw) == {"notes": []}
assert json.loads(meta["state"]) == {"notes": []}
PY
then
  pass "clear empties notes.json and state"
else
  fail "clear empties notes.json and state" "ws=$(cat "$WS_NOTES" 2>/dev/null || true)"
fi

# ---------------------------------------------------------------------------
# 5. counter lifecycle
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor send counter --kind inc
check_rc0 "send counter inc exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_eq "send counter inc queued seq=1" "$OUT" "queued event seq=1 kind=inc"
cli --root "$ROOT" actor run counter
check_rc0 "counter inc default exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "counter inc default reply count 1" "$OUT" 'reply: {"count":1}'

cli --root "$ROOT" actor send counter --kind inc --payload '{"by":7}'
cli --root "$ROOT" actor run counter
check_rc0 "counter inc by 7 exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "counter inc by 7 reply count 8" "$OUT" 'reply: {"count":8}'

cli --root "$ROOT" actor send counter --kind get
cli --root "$ROOT" actor run counter
check_rc0 "counter get exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "counter get reply count 8" "$OUT" 'reply: {"count":8}'

cli --root "$ROOT" actor send counter --kind reset
cli --root "$ROOT" actor run counter
check_rc0 "counter reset exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "counter reset reply count 0" "$OUT" 'reply: {"count":0}'

# ---------------------------------------------------------------------------
# 6. echo actor
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor send echo --kind arbitrary_kind --payload '{"hello":"world"}'
check_rc0 "send echo exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_eq "send echo queued seq=1" "$OUT" "queued event seq=1 kind=arbitrary_kind"
cli --root "$ROOT" actor run echo
check_rc0 "run echo exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "echo reply equals payload verbatim" "$OUT" 'reply: {"hello":"world"}'
cli --root "$ROOT" actor inspect echo --json
if json_field "$OUT" 'd["last_reply"]=="{\"hello\":\"world\"}" and d["state_bytes"]==0 and d["status"]=="SUSPENDED" and d["events_processed"]==1'; then
  pass "echo inspect --json last_reply verbatim"
else
  fail "echo inspect --json last_reply verbatim" "out=$(flat "$OUT")"
fi

# ---------------------------------------------------------------------------
# 7. manifest-created actor + --json send/run
# ---------------------------------------------------------------------------
cli --root "$ROOT" --json actor send mnotes --kind add --payload '{"text":"m1"}'
check_rc0 "--json actor send exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
if json_field "$OUT" 'd["seq"]==1 and d["kind"]=="add" and d["payload"]=="{\"text\":\"m1\"}"'; then
  pass "--json actor send prints valid event JSON"
else
  fail "--json actor send prints valid event JSON" "out=$(flat "$OUT")"
fi
cli --root "$ROOT" --json actor run mnotes
check_rc0 "--json actor run exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
if json_field "$OUT" 'd["name"]=="mnotes" and d["processed"]==1 and d["status"]=="SUSPENDED" and d["error"]=="" and d["reply"]=="{\"added\":\"m1\",\"count\":1}" and d["processed_bytes"]>0 and isinstance(d["generation"],int) and isinstance(d["wake_us"],int) and isinstance(d["checkpoint_us"],int)'; then
  pass "--json actor run prints valid RunResult JSON"
else
  fail "--json actor run prints valid RunResult JSON" "out=$(flat "$OUT")"
fi

# ---------------------------------------------------------------------------
# 8. metrics (Prometheus text)
# ---------------------------------------------------------------------------
cli --root "$ROOT" metrics
check_rc0 "metrics exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_match "metrics has # HELP lines" "$OUT" '^# HELP '
check_match "metrics has # TYPE lines" "$OUT" '^# TYPE '
if printf '%s\n' "$OUT" | awk '$0 !~ /^#/ && $0 !~ /^[a-zA-Z_][a-zA-Z0-9_]* [0-9]+$/ {bad=1} END{exit bad}'; then
  pass "metrics non-comment lines are metric name + integer"
else
  fail "metrics non-comment lines are metric name + integer" "out=$(flat "$OUT")"
fi
ACTORS_M="$(printf '%s\n' "$OUT" | awk '$1=="hemera_actors"{print $2}')"
if [ -n "$ACTORS_M" ] && [ "$ACTORS_M" -ge 1 ]; then
  pass "metrics hemera_actors >= 1 (value=$ACTORS_M)"
else
  fail "metrics hemera_actors >= 1" "value=[$ACTORS_M] out=$(flat "$OUT")"
fi
EVT_M="$(printf '%s\n' "$OUT" | awk '$1=="hemera_events_processed_total"{print $2}')"
if [ -n "$EVT_M" ] && [ "$EVT_M" -ge 10 ]; then
  pass "metrics hemera_events_processed_total >= 10 (value=$EVT_M)"
else
  fail "metrics hemera_events_processed_total >= 10" "value=[$EVT_M] out=$(flat "$OUT")"
fi

# ---------------------------------------------------------------------------
# 9. suspend idempotent, resume behaves like run
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor suspend notes
check_rc0 "suspend notes first call exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_contains "suspend notes first call reports SUSPENDED" "$OUT" "SUSPENDED"
cli --root "$ROOT" actor suspend notes
check_rc0 "suspend notes second call exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_contains "suspend notes second call reports SUSPENDED" "$OUT" "SUSPENDED"
cli --root "$ROOT" actor inspect notes --json
if json_field "$OUT" 'd["status"]=="SUSPENDED"'; then
  pass "suspend leaves notes status SUSPENDED"
else
  fail "suspend leaves notes status SUSPENDED" "out=$(flat "$OUT")"
fi

cli --root "$ROOT" actor send notes --kind add --payload '{"text":"z"}'
check_eq "send notes add z queued seq=6" "$OUT" "queued event seq=6 kind=add"
cli --root "$ROOT" actor resume notes
check_rc0 "resume notes exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "resume notes processed 1" "$OUT" "processed: 1"
check_line "resume notes status SUSPENDED" "$OUT" "status: SUSPENDED"
check_line "resume notes reply add z" "$OUT" 'reply: {"added":"z","count":1}'
if [ -f "$WS_NOTES" ] && python3 - "$WS_NOTES" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], "r", encoding="utf-8")) == {"notes": ["z"]}
PY
then
  pass "resume processed queued event into workspace notes.json"
else
  fail "resume processed queued event into workspace notes.json" "ws=$(cat "$WS_NOTES" 2>/dev/null || true)"
fi
cli --root "$ROOT" actor inspect notes --json
if json_field "$OUT" 'd["events_processed"]==6 and d["pending_events"]==0 and d["status"]=="SUSPENDED"'; then
  pass "resume notes inspect events_processed 6"
else
  fail "resume notes inspect events_processed 6" "out=$(flat "$OUT")"
fi

# ---------------------------------------------------------------------------
# 10. graceful daemon restart persists state and workspace
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor inspect notes --json
BEFORE_JSON="$OUT"
WS_BEFORE="$(cat "$WS_NOTES" 2>/dev/null || true)"
OLD_PID="$DAEMON_PID"
stop_daemon "$OLD_PID"
if kill -0 "$OLD_PID" 2>/dev/null; then
  fail "daemon exits on SIGTERM" "pid $OLD_PID still alive"
else
  pass "daemon exits on SIGTERM"
fi
if start_daemon; then
  pass "daemon restarts on same root and ping returns pong"
else
  fail "daemon restarts on same root and ping returns pong" "log: $(flat "$(cat "$DAEMON_LOG" 2>/dev/null || true)")"
fi
cli --root "$ROOT" actor inspect notes
check_rc0 "inspect notes after restart exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "notes status SUSPENDED after restart" "$OUT" "status: SUSPENDED"
cli --root "$ROOT" actor inspect notes --json
AFTER_JSON="$OUT"
if python3 - "$BEFORE_JSON" "$AFTER_JSON" <<'PY'
import json, sys
b = json.loads(sys.argv[1])
a = json.loads(sys.argv[2])
for k in ("name", "id", "adapter", "status", "generation", "events_processed", "pending_events", "state_bytes", "last_reply", "fidelity_required", "fidelity_actual", "degraded_count", "last_error"):
    assert a[k] == b[k], (k, b[k], a[k])
assert a["events_processed"] == 6
PY
then
  pass "restart preserves notes state and counters"
else
  fail "restart preserves notes state and counters" "before=$(flat "$BEFORE_JSON") after=$(flat "$AFTER_JSON")"
fi
WS_AFTER="$(cat "$WS_NOTES" 2>/dev/null || true)"
check_eq "restart preserves notes workspace notes.json" "$WS_AFTER" "$WS_BEFORE"
if [ "$WS_AFTER" = '{"notes":["z"]}' ]; then
  pass "notes workspace after restart still holds z"
else
  fail "notes workspace after restart still holds z" "ws=$(flat "$WS_AFTER")"
fi

# ---------------------------------------------------------------------------
# 11. run with no pending events -> processed 0, SUSPENDED, generation unchanged
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor inspect counter --json
GEN_BEFORE="$(printf '%s' "$OUT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["generation"])' 2>/dev/null || true)"
cli --root "$ROOT" actor run counter
check_rc0 "run counter with no pending exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "run with no pending processed 0" "$OUT" "processed: 0"
check_line "run with no pending status SUSPENDED" "$OUT" "status: SUSPENDED"
cli --root "$ROOT" actor inspect counter --json
GEN_AFTER="$(printf '%s' "$OUT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["generation"])' 2>/dev/null || true)"
check_eq "run with no pending leaves generation unchanged" "$GEN_AFTER" "$GEN_BEFORE"

# ---------------------------------------------------------------------------
# 12. error paths
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor create notes --adapter builtin:notes
if [ "$RC" -ne 0 ] && [[ "$ERR" == *E_EXISTS* ]]; then
  pass "duplicate actor create fails with E_EXISTS"
else
  fail "duplicate actor create fails with E_EXISTS" "rc=$RC out=$(flat "$OUT") err=$(flat "$ERR")"
fi

cli --root "$ROOT" actor inspect no-such-actor
if [ "$RC" -ne 0 ] && [[ "$ERR" == *E_NOT_FOUND* ]]; then
  pass "inspect unknown actor fails with E_NOT_FOUND"
else
  fail "inspect unknown actor fails with E_NOT_FOUND" "rc=$RC out=$(flat "$OUT") err=$(flat "$ERR")"
fi

cli --root "$ROOT" actor send no-such-actor --kind add --payload '{"text":"x"}'
if [ "$RC" -ne 0 ] && [[ "$ERR" == *E_NOT_FOUND* ]]; then
  pass "send to unknown actor fails with E_NOT_FOUND"
else
  fail "send to unknown actor fails with E_NOT_FOUND" "rc=$RC out=$(flat "$OUT") err=$(flat "$ERR")"
fi

cli --root "$ROOT" actor run no-such-actor
if [ "$RC" -ne 0 ] && [[ "$ERR" == *E_NOT_FOUND* ]]; then
  pass "run unknown actor fails with E_NOT_FOUND"
else
  fail "run unknown actor fails with E_NOT_FOUND" "rc=$RC out=$(flat "$OUT") err=$(flat "$ERR")"
fi

# delete removes actor and workspace
cli --root "$ROOT" actor create delme --adapter builtin:notes
check_rc0 "create delme exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
cli --root "$ROOT" actor send delme --kind add --payload '{"text":"gone"}'
cli --root "$ROOT" actor run delme
check_rc0 "run delme exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
if [ -d "$ROOT/actors/delme/workspace" ]; then
  pass "delme actor directory exists before delete"
else
  fail "delme actor directory exists before delete" "missing $ROOT/actors/delme/workspace"
fi
cli --root "$ROOT" actor delete delme
check_rc0 "actor delete delme exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_eq "actor delete delme output" "$OUT" "deleted delme"
cli --root "$ROOT" actor inspect delme
if [ "$RC" -ne 0 ] && [[ "$ERR" == *E_NOT_FOUND* ]]; then
  pass "deleted actor inspect fails with E_NOT_FOUND"
else
  fail "deleted actor inspect fails with E_NOT_FOUND" "rc=$RC out=$(flat "$OUT") err=$(flat "$ERR")"
fi
if [ ! -e "$ROOT/actors/delme" ]; then
  pass "deleted actor directory removed"
else
  fail "deleted actor directory removed" "still exists: $ROOT/actors/delme"
fi

# ---------------------------------------------------------------------------
# 13. actor list (text + --json) and workers list (text + --json)
# ---------------------------------------------------------------------------
cli --root "$ROOT" actor list
check_rc0 "actor list exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_line "actor list header" "$OUT" "$(printf 'NAME\tADAPTER\tSTATUS\tGEN\tPENDING\tEVENTS\tBYTES')"
for nm in notes counter echo mnotes; do
  check_match "actor list contains $nm row" "$OUT" "^${nm}[[:space:]]"
done
check_not_contains "actor list omits deleted delme" "$OUT" "delme"

cli --root "$ROOT" actor list --json
check_rc0 "actor list --json exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
if json_field "$OUT" 'isinstance(d,list) and len(d)==4 and {x["name"] for x in d}=={"notes","counter","echo","mnotes"} and all(x["status"]=="SUSPENDED" and "adapter" in x and "events_processed" in x for x in d)'; then
  pass "actor list --json valid JSON array with 4 actors"
else
  fail "actor list --json valid JSON array with 4 actors" "out=$(flat "$OUT")"
fi

cli --root "$ROOT" workers list
check_rc0 "workers list exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
check_contains "workers list text idle summary" "$OUT" "workers: 0 active cells (actors registered: 4; all idle)"

cli --root "$ROOT" workers list --json
check_rc0 "workers list --json exits 0" "$RC" "rc=$RC err=$(flat "$ERR")"
if json_field "$OUT" 'isinstance(d,dict) and d.get("registered_actors")==4 and d.get("active_cells")==[]'; then
  pass "workers list --json valid JSON"
else
  fail "workers list --json valid JSON" "out=$(flat "$OUT")"
fi

# ---------------------------------------------------------------------------
# 14. sandbox isolation check
# ---------------------------------------------------------------------------
HOST_BEFORE="$(hostname)"
SB_OUT="$(cd "$REPO" && "$SANDBOX" --workspace /tmp -- /bin/sh -c 'hostname; echo $$; grep -E "^(CapEff|NoNewPrivs|Seccomp):" /proc/self/status' 2>"$ERR_FILE")"
SB_RC=$?
SB_ERR="$(cat "$ERR_FILE" 2>/dev/null || true)"
SB_LINE1="$(printf '%s\n' "$SB_OUT" | sed -n '1p')"
SB_LINE2="$(printf '%s\n' "$SB_OUT" | sed -n '2p')"
check_rc0 "hemesandbox exits 0" "$SB_RC" "rc=$SB_RC err=$(flat "$SB_ERR") out=$(flat "$SB_OUT")"
check_eq "hemesandbox hostname is hemera-cell" "$SB_LINE1" "hemera-cell"
check_eq "hemesandbox pid is 1 in new pid namespace" "$SB_LINE2" "1"
check_match "hemesandbox CapEff is all zero" "$SB_OUT" '^CapEff:[[:space:]]+0000000000000000$'
check_match "hemesandbox NoNewPrivs is 1" "$SB_OUT" '^NoNewPrivs:[[:space:]]+1$'
check_match "hemesandbox Seccomp is 2" "$SB_OUT" '^Seccomp:[[:space:]]+2$'
HOST_AFTER="$(hostname)"
check_eq "host hostname unchanged after sandbox run" "$HOST_AFTER" "$HOST_BEFORE"

# ---------------------------------------------------------------------------
# 15. cleanup verification
# ---------------------------------------------------------------------------
CLEAN_PID="$DAEMON_PID"
CLEAN_ROOT="$TEMP_ROOT"
cleanup
if [ -n "$CLEAN_PID" ] && ! kill -0 "$CLEAN_PID" 2>/dev/null; then
  pass "cleanup stops daemon"
else
  fail "cleanup stops daemon" "pid $CLEAN_PID still alive"
fi
if [ ! -e "$CLEAN_ROOT" ]; then
  pass "cleanup removes temp root"
else
  fail "cleanup removes temp root" "still exists: $CLEAN_ROOT"
fi
LEFTOVER="$(ps -eo pid=,args= 2>/dev/null | grep -F -- "$CLEAN_ROOT" | grep -v grep || true)"
if [ -z "$LEFTOVER" ]; then
  pass "no leftover processes referencing temp root"
else
  fail "no leftover processes referencing temp root" "$(flat "$LEFTOVER")"
fi

echo
echo "=== Summary: $PASS passed, $FAIL failed ==="
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0

#!/usr/bin/env bash
# Hemera - macOS compatibility test suite (POSIX, no WSL dependencies).
# Usage: bash scripts/test_macos.sh
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
EXE="$REPO/hemera"
[ -x "$EXE" ] || { echo "hemera binary not found; run scripts/build_macos.sh first" >&2; exit 1; }
PY="$(command -v python3 || true)"
R="$(mktemp -d "${TMPDIR:-/tmp}/hemera-mac-test.XXXXXX")"
DPID=""
PASS=0; FAIL=0
check() { if eval "$2"; then PASS=$((PASS+1)); echo "PASS: $1"; else FAIL=$((FAIL+1)); echo "FAIL: $1"; fi; }
cleanup() { [ -n "$DPID" ] && kill -9 "$DPID" 2>/dev/null; rm -rf "$R"; }
trap cleanup EXIT
start_daemon() {
  "$EXE" --root "$R" daemon >"$R/daemon.log" 2>&1 &
  DPID=$!
  for i in $(seq 1 100); do "$EXE" --root "$R" ping >/dev/null 2>&1 && return 0; sleep 0.05; done
  cat "$R/daemon.log" >&2; return 1
}
"$EXE" --root "$R" version | grep -q "hemera 0.1.0"; check "version works" "[ $? -eq 0 ]"
"$EXE" --root "$R" init >/dev/null; check "init works" "[ $? -eq 0 ]"
start_daemon; check "daemon starts and ping works over UDS" "[ $? -eq 0 ]"
"$EXE" --root "$R" doctor | grep -q "platform: macos/other"; check "doctor reports macOS compatibility mode" "[ $? -eq 0 ]"
"$EXE" --root "$R" doctor | grep -q "NO kernel sandbox"; check "doctor states compatibility mode" "[ $? -eq 0 ]"
"$EXE" --root "$R" actor create notes >/dev/null; check "create notes actor" "[ $? -eq 0 ]"
"$EXE" --root "$R" actor send notes --kind add --payload '{"text":"hola mac"}' >/dev/null
OUT="$("$EXE" --root "$R" actor run notes)"; echo "$OUT" | grep -q '"count":1'; check "notes add/run works" "[ $? -eq 0 ]"
grep -q 'hola mac' "$R/actors/notes/workspace/notes.json" 2>/dev/null; check "workspace notes.json persisted" "[ $? -eq 0 ]"
"$EXE" --root "$R" actor inspect notes --json | python3 -c 'import sys,json; d=json.load(sys.stdin); assert d["name"]=="notes" and d["events_processed"]==1'; check "inspect --json parses" "[ $? -eq 0 ]"
"$EXE" --root "$R" actor send notes --kind count >/dev/null
kill -9 "$DPID" 2>/dev/null; sleep 0.3; start_daemon
OUT="$("$EXE" --root "$R" actor run notes)"; echo "$OUT" | grep -q '"count":1'; check "queued event survives kill -9 and is processed once" "[ $? -eq 0 ]"
OUT="$("$EXE" --root "$R" actor run notes)"; echo "$OUT" | grep -q 'processed: 0'; check "second run processes nothing (dedupe)" "[ $? -eq 0 ]"
if [ -n "$PY" ]; then
  "$EXE" --root "$R" actor create pykv --adapter process --command "$PY $REPO/adapters/python_adapter.py" --fidelity logical >/dev/null
  check "create python adapter actor" "[ $? -eq 0 ]"
  "$EXE" --root "$R" actor send pykv --kind inc --payload '{"by":7}' >/dev/null
  "$EXE" --root "$R" actor send pykv --kind put --payload '{"key":"k","value":"v"}' >/dev/null
  OUT="$("$EXE" --root "$R" actor run pykv)"; echo "$OUT" | grep -q '"count":7'; check "python adapter inc+put works" "[ $? -eq 0 ]"
  kill -9 "$DPID" 2>/dev/null; sleep 0.3; start_daemon
  "$EXE" --root "$R" actor send pykv --kind get --payload '{"key":"k"}' >/dev/null
  OUT="$("$EXE" --root "$R" actor run pykv)"; echo "$OUT" | grep -q '"value":"v"'; check "python adapter state restored after restart" "[ $? -eq 0 ]"
else
  echo "SKIP: python3 not found; skipping adapter checks"
fi
"$EXE" --root "$R" actor create strict --fidelity memory --on-degrade fail >/dev/null
"$EXE" --root "$R" actor send strict --kind inc >/dev/null
"$EXE" --root "$R" actor run strict >/dev/null 2>&1; check "memory fidelity fail is refused" "[ $? -ne 0 ]"
"$EXE" --root "$R" actor delete "../actors/notes" >/dev/null 2>&1; check "path traversal rejected" "[ $? -ne 0 ]"
echo ""
echo "=== macOS suite summary: passed=$PASS failed=$FAIL ==="
[ "$FAIL" -eq 0 ]

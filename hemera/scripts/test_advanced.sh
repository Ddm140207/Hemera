#!/usr/bin/env bash
# Advanced runtime verification: background timers, cooperative F2 fidelity,
# content-addressed state dedupe, chunked reply streaming, static/OIDC EdDSA auth,
# primary->standby replication + manual failover, read-jail.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
EXE="$REPO/hemera"
cd "$REPO"
PASS=0; FAIL=0
ok() { echo "PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected [$3] got [$2])"; fi; }
TMP="$(mktemp -d /tmp/hemera-adv.XXXXXX)"
PIDS=""
cleanup() {
  for p in $PIDS; do kill -9 "$p" 2>/dev/null || true; done
  sleep 0.2
  rm -rf "$TMP"
}
trap cleanup EXIT

# ---------- 1. background timer (idle daemon, no RPC during sleep) ----------
R="$TMP/timers"; mkdir -p "$R"
"$EXE" --root "$R" init >/dev/null
"$EXE" --root "$R" daemon >/dev/null 2>&1 & PIDS="$PIDS $!"; sleep 0.7
"$EXE" --root "$R" actor create t1 --adapter builtin:echo >/dev/null
"$EXE" --root "$R" actor schedule t1 --delay-ms 250 --kind tick --payload '{"bg":true}' >/dev/null
sleep 0.9
TXT="$(cat "$R/actors/t1/mailbox.log" 2>/dev/null || true)"
case "$TXT" in *'"kind":"tick"'*) ok "background timer fired while daemon idle" ;; *) bad "background timer did not fire" ;; esac
check "background timer removed from timers.json" "$(cat "$R/actors/t1/timers.json" 2>/dev/null)" "[]"
"$EXE" --root "$R" run-all --json > "$TMP/timer_run.json"
python3 - "$TMP/timer_run.json" <<'PY' && ok "timer event processed by actor" || bad "timer event not processed"
import json,sys
d=json.load(open(sys.argv[1]))
assert d[0]["processed"]==1 and d[0]["reply"]=='{"bg":true}'
PY

# ---------- 2. F2 cooperative process fidelity; F3 memory unavailable ----------
R="$TMP/fid"; mkdir -p "$R"
"$EXE" --root "$R" init >/dev/null
"$EXE" --root "$R" daemon >/dev/null 2>&1 & DP=$!; PIDS="$PIDS $DP"; sleep 0.7
"$EXE" --root "$R" actor create f2 --adapter builtin:counter --fidelity process --fallback process --on-degrade fail >/dev/null
printf 'inc\t{"by":41}\n' > "$TMP/f2.tsv"
"$EXE" --root "$R" actor send-batch f2 --file "$TMP/f2.tsv" >/dev/null
"$EXE" --root "$R" actor run f2 --json >/dev/null
ACT=$("$EXE" --root "$R" actor inspect f2 --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['fidelity_actual'], d['degraded_count'])")
check "F2 process fidelity active without degrade" "$ACT" "process 0"
"$EXE" --root "$R" actor create f3 --adapter builtin:counter --fidelity memory --on-degrade fail >/dev/null
"$EXE" --root "$R" actor send-batch f3 --file "$TMP/f2.tsv" >/dev/null
if "$EXE" --root "$R" actor run f3 2>&1 | grep -q "fidelity memory unavailable"; then ok "F3 memory fidelity refused explicitly"; else bad "F3 memory should be refused"; fi
# cooperative F2 process adapter across kill -9 + restart
"$EXE" --root "$R" actor create p2 --adapter process --command "python3 $REPO/adapters/python_adapter.py" --fidelity process --fallback process --on-degrade fail >/dev/null
printf 'inc\t{"by":3}\nput\t{"key":"k","value":"v"}\n' > "$TMP/p2.tsv"
"$EXE" --root "$R" actor send-batch p2 --file "$TMP/p2.tsv" >/dev/null
"$EXE" --root "$R" actor run p2 --json >/dev/null
kill -9 "$DP" 2>/dev/null; wait "$DP" 2>/dev/null; sleep 0.4
"$EXE" --root "$R" daemon >/dev/null 2>&1 & DP=$!; PIDS="$PIDS $DP"; sleep 0.7
printf 'get\t{"key":"k"}\n' > "$TMP/p2b.tsv"
"$EXE" --root "$R" actor send-batch p2 --file "$TMP/p2b.tsv" >/dev/null
REP=$("$EXE" --root "$R" actor run p2 --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['reply'])")
check "F2 cooperative process adapter resumes after kill -9" "$REP" '{"count":3,"value":"v"}'
kill -9 "$DP" 2>/dev/null; wait "$DP" 2>/dev/null

# ---------- 3. content-addressed dedupe ----------
R="$TMP/dedupe"; mkdir -p "$R"
"$EXE" --root "$R" init >/dev/null
"$EXE" --root "$R" daemon >/dev/null 2>&1 & PIDS="$PIDS $!"; sleep 0.7
"$EXE" --root "$R" actor create a1 --adapter builtin:notes >/dev/null
"$EXE" --root "$R" actor create a2 --adapter builtin:notes >/dev/null
python3 - "$TMP/big.tsv" <<'PY'
import sys
open(sys.argv[1],'w').write('add\t{"text":"' + 'x'*5000 + '"}\n')
PY
"$EXE" --root "$R" actor send-batch a1 --file "$TMP/big.tsv" >/dev/null
"$EXE" --root "$R" actor send-batch a2 --file "$TMP/big.tsv" >/dev/null
"$EXE" --root "$R" run-all >/dev/null
NBL=$(ls "$R/blobs" 2>/dev/null | wc -l)
check "two identical large states share one blob" "$NBL" "1"
META=$("$EXE" --root "$R" actor inspect a1 --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['state_bytes']>4000)")
check "blob state resolves on inspect" "$META" "True"
python3 - "$R/actors/a1/meta.json" <<'PY' && ok "meta.json references blob instead of inline state" || bad "meta blob ref missing"
import json,sys
m=json.load(open(sys.argv[1]))
assert m.get("state_blob") and m.get("state","")==""
PY

# ---------- 4. chunked reply streaming (>256 KiB response) ----------
R="$TMP/stream"; mkdir -p "$R"
"$EXE" --root "$R" init >/dev/null
"$EXE" --root "$R" daemon >/dev/null 2>&1 & PIDS="$PIDS $!"; sleep 0.7
"$EXE" --root "$R" actor create n1 --adapter builtin:notes >/dev/null
python3 - "$TMP/stream.tsv" <<'PY'
import sys
open(sys.argv[1],'w').write('add\t{"text":"' + 'A'*300000 + '"}\n')
PY
"$EXE" --root "$R" actor send-batch n1 --file "$TMP/stream.tsv" >/dev/null
"$EXE" --root "$R" actor run n1 --json > "$TMP/stream_out.json"
python3 - "$TMP/stream_out.json" <<'PY' && ok "chunked 300 KB reply reassembled intact" || bad "chunked reply mismatch"
import json,sys
d=json.loads(open(sys.argv[1],'rb').read())
rep=json.loads(d["reply"])
assert rep["added"]=="A"*300000 and rep["count"]==1
PY

# ---------- 5. auth: static token + OIDC EdDSA JWT ----------
R="$TMP/auth"; mkdir -p "$R"
"$EXE" --root "$R" init >/dev/null
"$EXE" --root "$R" daemon >/dev/null 2>&1 & PIDS="$PIDS $!"; sleep 0.7
echo "s3cret" > "$R/auth.token"
check "static auth: CLI auto-token works" "$(HEMERA_AUTH_TOKEN=s3cret "$EXE" --root "$R" ping 2>/dev/null)" "pong"
if HEMERA_AUTH_TOKEN=wrong "$EXE" --root "$R" ping 2>&1 | grep -q E_AUTH; then ok "static auth: wrong token rejected"; else bad "wrong token accepted"; fi
python3 - "$R" <<'PY' && ok "static auth: raw request without token rejected" || bad "raw unauthenticated request accepted"
import socket,json,sys
s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); s.connect(sys.argv[1]+"/hemerad.sock")
req={"id":1,"method":"ping","name":"","manifest":"","kind":"","payload":"","flag":"","token":"","auth":""}
s.sendall((json.dumps(req)+"\n").encode()); r=json.loads(s.recv(4096).decode())
assert r["ok"] is False and r["error"]=="E_AUTH"
PY
# EdDSA OIDC JWT
cd "$TMP/auth"
openssl genpkey -algorithm ED25519 -out priv.pem 2>/dev/null
PUB=$(openssl pkey -in priv.pem -pubout -outform DER 2>/dev/null | tail -c 32 | xxd -p -c 64 | tr -d '\n')
printf '{"iss":"hemera-test","aud":"hemera-api","public_key_hex":"%s"}' "$PUB" > auth.oidc.json
rm -f auth.token
b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }
make_jwt() {
  local H P S SIG
  H=$(printf '{"alg":"EdDSA","typ":"JWT"}' | b64url)
  P=$(printf '{"iss":"hemera-test","aud":"%s","exp":%d,"sub":"tester"}' "$1" "$(( $(date +%s) + $2 ))" | b64url)
  S="$H.$P"
  printf '%s' "$S" > msg.bin
  openssl pkeyutl -sign -inkey priv.pem -rawin -in msg.bin -out sig.bin 2>/dev/null
  SIG=$(base64 -w0 sig.bin | tr '+/' '-_' | tr -d '=')
  printf '%s.%s' "$S" "$SIG"
}
GOOD=$(make_jwt hemera-api 3600)
BAD=$(make_jwt wrong-aud 3600)
EXP=$(make_jwt hemera-api -10)
cd "$REPO"
check "OIDC EdDSA valid JWT accepted" "$(HEMERA_AUTH_TOKEN="$GOOD" "$EXE" --root "$R" ping 2>/dev/null)" "pong"
for name in BAD EXP; do
  tok="${!name}"
  if HEMERA_AUTH_TOKEN="$tok" "$EXE" --root "$R" ping 2>&1 | grep -q E_AUTH; then ok "OIDC rejects $name token (aud/exp)"; else bad "OIDC accepted $name token"; fi
done
AUTHED=$(HEMERA_AUTH_TOKEN="$GOOD" "$EXE" --root "$R" actor create authed --adapter builtin:counter 2>&1)
case "$AUTHED" in *"created actor authed"*) ok "OIDC authorizes mutating RPC" ;; *) bad "OIDC authorized create failed: $AUTHED" ;; esac

# ---------- 6. primary -> standby replication + manual failover ----------
A="$TMP/nodeA"; B="$TMP/nodeB"; mkdir -p "$A" "$B"
"$EXE" --root "$A" init >/dev/null; "$EXE" --root "$B" init >/dev/null
echo "$B" > "$A/replica.addr"
"$EXE" --root "$B" daemon >/dev/null 2>&1 & PB=$!; PIDS="$PIDS $PB"; sleep 0.7
"$EXE" --root "$A" daemon >/dev/null 2>&1 & PA=$!; PIDS="$PIDS $PA"; sleep 0.7
"$EXE" --root "$A" actor create orders --adapter builtin:notes >/dev/null
printf 'add\t{"text":"alpha"}\nadd\t{"text":"beta"}\n' > "$TMP/repl.tsv"
"$EXE" --root "$A" actor send-batch orders --file "$TMP/repl.tsv" >/dev/null
"$EXE" --root "$A" actor run orders --json >/dev/null
printf 'add\t{"text":"gamma"}\n' > "$TMP/repl2.tsv"
"$EXE" --root "$A" actor send-batch orders --file "$TMP/repl2.tsv" >/dev/null
"$EXE" --root "$A" actor run orders --json >/dev/null
sleep 1.0
ST=$("$EXE" --root "$A" replica status --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['enabled'], d['pending_bytes'])")
check "replication caught up (pending 0)" "$ST" "True 0"
REP=$("$EXE" --root "$B" actor inspect orders --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['events_processed'], d['last_reply'])")
check "standby replicated state/reply" "$REP" '3 {"added":"gamma","count":3}'
kill -9 "$PA" 2>/dev/null; wait "$PA" 2>/dev/null; sleep 0.4
printf 'add\t{"text":"delta"}\n' > "$TMP/repl3.tsv"
"$EXE" --root "$B" actor send-batch orders --file "$TMP/repl3.tsv" >/dev/null
REP2=$("$EXE" --root "$B" actor run orders --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['reply'])")
check "manual failover: standby accepts writes" "$REP2" '{"added":"delta","count":4}'
kill -9 "$PB" 2>/dev/null; wait "$PB" 2>/dev/null

# ---------- 7. blob GC ----------
R="$TMP/gc"; mkdir -p "$R"
"$EXE" --root "$R" init >/dev/null
"$EXE" --root "$R" daemon >/dev/null 2>&1 & PIDS="$PIDS $!"; sleep 0.7
"$EXE" --root "$R" actor create gc1 --adapter builtin:notes >/dev/null
python3 - "$TMP/gc1.tsv" "$TMP/gc2.tsv" <<'PY'
import sys
open(sys.argv[1],'w').write('add\t{"text":"' + 'A'*80000 + '"}\n')
open(sys.argv[2],'w').write('add\t{"text":"' + 'B'*80000 + '"}\n')
PY
"$EXE" --root "$R" actor send-batch gc1 --file "$TMP/gc1.tsv" >/dev/null
"$EXE" --root "$R" actor run gc1 >/dev/null
"$EXE" --root "$R" actor send-batch gc1 --file "$TMP/gc2.tsv" >/dev/null
"$EXE" --root "$R" actor run gc1 >/dev/null
BEFORE=$(ls "$R/blobs" 2>/dev/null | wc -l)
GC=$("$EXE" --root "$R" gc --json)
AFTER=$(ls "$R/blobs" 2>/dev/null | wc -l)
REMOVED=$(echo "$GC" | python3 -c "import json,sys; print(json.load(sys.stdin)['removed'])")
if [ "$BEFORE" -ge 2 ] && [ "$AFTER" -eq 1 ] && [ "$REMOVED" -ge 1 ]; then ok "blob GC removes unreferenced old state blobs ($BEFORE -> $AFTER)"; else bad "blob GC failed (before=$BEFORE after=$AFTER gc=$GC)"; fi
SZ=$("$EXE" --root "$R" actor inspect gc1 --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['state_bytes']>160000)")
check "actor state readable after blob GC" "$SZ" "True"

# ---------- 8. HA leader lease + fencing ----------
H1="$TMP/ha1"; H2="$TMP/ha2"; mkdir -p "$H1" "$H2"
"$EXE" --root "$H1" init >/dev/null; "$EXE" --root "$H2" init >/dev/null
LEASE="$TMP/ha.lease"
printf '{"lease_path":"%s"}' "$LEASE" > "$H1/ha.json"
printf '{"lease_path":"%s"}' "$LEASE" > "$H2/ha.json"
echo "$H2" > "$H1/replica.addr"
"$EXE" --root "$H1" daemon >/dev/null 2>&1 & PH1=$!; PIDS="$PIDS $PH1"; sleep 0.8
for i in $(seq 1 40); do [ -f "$H1/leader.active" ] && break; sleep 0.1; done
[ -f "$H1/leader.active" ] && ok "HA primary acquires leader lease" || bad "HA primary failed to acquire lease"
"$EXE" --root "$H2" daemon >/dev/null 2>&1 & PH2=$!; PIDS="$PIDS $PH2"; sleep 1.0
[ ! -f "$H2/leader.active" ] && ok "HA standby does not hold leader lease" || bad "HA standby unexpectedly leader"
if "$EXE" --root "$H2" actor create nope --adapter builtin:counter 2>&1 | grep -q E_NOT_LEADER; then ok "HA standby rejects mutations (E_NOT_LEADER)"; else bad "HA standby accepted mutation"; fi
"$EXE" --root "$H1" actor create hact --adapter builtin:counter >/dev/null
printf 'inc\t{"by":7}\n' > "$TMP/ha.tsv"
"$EXE" --root "$H1" actor send-batch hact --file "$TMP/ha.tsv" >/dev/null
"$EXE" --root "$H1" actor run hact --json >/dev/null
sleep 1.0
REP=$("$EXE" --root "$H2" actor inspect hact --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['events_processed'], d['last_reply'])")
check "HA standby applies replicated mutations while standby" "$REP" '1 {"count":7}'
kill -9 "$PH1" 2>/dev/null; wait "$PH1" 2>/dev/null
for i in $(seq 1 50); do [ -f "$H2/leader.active" ] && break; sleep 0.1; done
if [ -f "$H2/leader.active" ]; then ok "HA standby auto-promotes after primary death"; else bad "HA standby did not promote"; fi
printf 'inc\t{"by":1}\n' > "$TMP/ha2.tsv"
"$EXE" --root "$H2" actor send-batch hact --file "$TMP/ha2.tsv" >/dev/null
REP2=$("$EXE" --root "$H2" actor run hact --json | python3 -c "import json,sys; print(json.load(sys.stdin)['reply'])")
check "HA promoted leader accepts writes" "$REP2" '{"count":8}'
# fencing: old primary restarts but must not become leader while new leader holds lock
"$EXE" --root "$H1" daemon >/dev/null 2>&1 & PH1B=$!; PIDS="$PIDS $PH1B"; sleep 1.0
if [ ! -f "$H1/leader.active" ] && "$EXE" --root "$H1" actor create fenced --adapter builtin:counter 2>&1 | grep -q E_NOT_LEADER; then ok "HA fenced old primary rejects mutations on restart"; else bad "HA fencing failed"; fi
TERM=$(cat "$LEASE.term" 2>/dev/null || echo 0)
[ "${TERM:-0}" -ge 2 ] && ok "HA fencing term advanced ($TERM)" || bad "HA fencing term not advanced ($TERM)"
kill -9 "$PH2" 2>/dev/null; wait "$PH2" 2>/dev/null; kill -9 "$PH1B" 2>/dev/null; wait "$PH1B" 2>/dev/null

# ---------- 9. Idempotent outbox ack + integrity verify ----------
R="$TMP/verify"; mkdir -p "$R"
"$EXE" --root "$R" init >/dev/null
"$EXE" --root "$R" daemon >/dev/null 2>&1 & PIDS="$PIDS $!"; sleep 0.7
"$EXE" --root "$R" actor create ob1 --adapter builtin:counter >/dev/null
printf 'inc\t{"by":1}\nemit\t{"event":"pay","amount":10}\n' > "$TMP/ob1.tsv"
"$EXE" --root "$R" actor send-batch ob1 --file "$TMP/ob1.tsv" >/dev/null
"$EXE" --root "$R" actor run ob1 >/dev/null
python3 - "$R" <<'PY'
import sys
p = sys.argv[1] + "/actors/ob1/outbox.log"
line = open(p).read().splitlines()[0]
open(p, "a").write(line + "\n")  # simulate replay duplicate
PY
OBJ=$("$EXE" --root "$R" actor outbox ob1 --json)
KEY=$(echo "$OBJ" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d), d[0]['idempotency_key'], d[0]['status'])")
check "outbox dedupes replay by deterministic idempotency key" "$KEY" "1 ob1:2:0 pending"
EID=$(echo "$OBJ" | python3 -c "import json,sys; print(json.load(sys.stdin)[0]['id'])")
"$EXE" --root "$R" actor outbox ob1 --ack "$EID" >/dev/null
ST=$("$EXE" --root "$R" actor outbox ob1 --json | python3 -c "import json,sys; print(json.load(sys.stdin)[0]['status'])")
check "outbox ack marks effect done" "$ST" "done"
V=$("$EXE" --root "$R" verify --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['ok'], d['errors'])")
check "verify clean root passes" "$V" "True 0"
# backpressure: max_pending=2 rejects overflow until the actor runs
"$EXE" --root "$R" actor create bp1 --adapter builtin:counter --max-pending 2 >/dev/null
printf 'inc\t{"by":1}\ninc\t{"by":1}\n' > "$TMP/bp.tsv"
"$EXE" --root "$R" actor send-batch bp1 --file "$TMP/bp.tsv" >/dev/null
if "$EXE" --root "$R" actor send bp1 --kind inc --payload '{}' 2>&1 | grep -q E_BACKPRESSURE; then ok "backpressure rejects mailbox overflow"; else bad "backpressure did not reject overflow"; fi
"$EXE" --root "$R" actor run bp1 >/dev/null
if "$EXE" --root "$R" actor send bp1 --kind inc --payload '{}' >/dev/null 2>&1; then ok "backpressure clears after run"; else bad "backpressure did not clear after run"; fi
# safe journal compaction after snapshot
"$EXE" --root "$R" actor run bp1 >/dev/null
BEFORE_J=$(stat -c %s "$R/actors/bp1/journal.log" 2>/dev/null || echo 0)
C=$("$EXE" --root "$R" compact --json)
AFTER_J=$(stat -c %s "$R/actors/bp1/journal.log" 2>/dev/null || echo 0)
TR=$(echo "$C" | python3 -c "import json,sys; print(json.load(sys.stdin)['truncated'])")
if [ "$TR" -ge 1 ] && [ "$AFTER_J" -lt "$BEFORE_J" ]; then ok "compact truncates snapshot-covered journals ($BEFORE_J -> $AFTER_J)"; else bad "compact failed ($C before=$BEFORE_J after=$AFTER_J)"; fi
V3=$("$EXE" --root "$R" actor inspect bp1 --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(json.loads(d['last_reply'])['count'])")
check "actor state intact after compact" "$V3" "3"
python3 - "$R" <<'PY'
import sys
open(sys.argv[1] + "/big.tsv", "w").write('add\t{"text":"' + "Z" * 10000 + '"}\n')
PY
"$EXE" --root "$R" actor create big1 --adapter builtin:notes >/dev/null
"$EXE" --root "$R" actor send-batch big1 --file "$R/big.tsv" >/dev/null
"$EXE" --root "$R" actor run big1 >/dev/null
BLOB=$(ls "$R/blobs" | head -n 1)
printf 'CORRUPT' > "$R/blobs/$BLOB"
V2=$("$EXE" --root "$R" verify --json | python3 -c "import json,sys; d=json.load(sys.stdin); print(d['ok'], d['errors'] > 0, 'corrupted' in ' '.join(d['messages']))")
check "verify detects corrupted state blob" "$V2" "False True True"

# ---------- 10. Linux read-jail test suite ----------
if bash "$REPO/c/test_read_jail.sh" > "$TMP/rj.log" 2>&1; then
  ok "read-jail suite 8/8"
else
  bad "read-jail suite failed"; tail -n 5 "$TMP/rj.log"
fi

echo "ADVANCED SUMMARY: passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]

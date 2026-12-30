#!/usr/bin/env bash
cd /mnt/c/Users/pator/Desktop/HEMERA/hemera
R=/tmp/htest_retry_secret
rm -rf "$R"; mkdir -p "$R"
cat > "$R/fail_adapter.py" <<'PY'
import sys, json
print(json.dumps({"t":"ready","name":"fail","state_version":1}), flush=True)
for line in sys.stdin:
    m = json.loads(line)
    t = m.get("t")
    if t == "restore": print(json.dumps({"t":"restored"}), flush=True)
    elif t == "deliver":
        ev = m["event"]
        print(json.dumps({"t":"ack","event_id":ev["event_id"],"error":"boom"}), flush=True)
    elif t == "quiesce": print(json.dumps({"t":"checkpoint","state":""}), flush=True)
    elif t == "shutdown": break
PY
./hemera --root "$R" init >/dev/null
./hemera --root "$R" daemon >/tmp/rs_daemon.log 2>&1 & DPID=$!
sleep 0.8
echo "== retry/backoff/circuit =="
./hemera --root "$R" actor create f1 --adapter process --command "python3 $R/fail_adapter.py" --max-attempts 3 --retry-backoff-ms 150 >/dev/null
./hemera --root "$R" actor send f1 --kind fail --payload '{}' >/dev/null
echo "run1:"; ./hemera --root "$R" actor run f1 2>&1; echo "rc=$?"
echo "inspect1:"; ./hemera --root "$R" actor inspect f1 --json | python3 -c "import json,sys; d=json.load(sys.stdin); print('attempts',d['attempts'],'kind',d['last_error_kind'],'circuit',d['circuit_open'],'next_retry',d['next_retry_ns']>0)"
echo "run2 immediate (expect E_BACKOFF):"; ./hemera --root "$R" actor run f1 2>&1; echo "rc=$?"
sleep 0.2
echo "run3 (attempt 2):"; ./hemera --root "$R" actor run f1 2>&1 | head -n 1
sleep 0.4
echo "run4 (attempt 3 -> circuit):"; ./hemera --root "$R" actor run f1 2>&1 | head -n 1
echo "run5 (expect E_CIRCUIT_OPEN):"; ./hemera --root "$R" actor run f1 2>&1; echo "rc=$?"
./hemera --root "$R" actor retry f1 --json
echo "run6 after retry (attempt 1):"; ./hemera --root "$R" actor run f1 2>&1 | head -n 1
echo "== secrets =="
./hemera --root "$R" secret set API_KEY sk-super-secret --json 2>/dev/null || ./hemera --root "$R" secret set API_KEY sk-super-secret
./hemera --root "$R" secret list
WS="$R/actors/s1/workspace"
./hemera --root "$R" actor create s1 --adapter process --command "python3 $WS/probe.py" --secrets API_KEY >/dev/null
cat > "$WS/probe.py" <<'PY'
import os
print('{"t":"ready","name":"probe","state_version":1}', flush=True)
state = ""
for line in __import__('sys').stdin:
    import json
    m = json.loads(line)
    t = m.get("t")
    if t == "restore": print('{"t":"restored"}', flush=True)
    elif t == "deliver":
        ev = m["event"]
        val = os.environ.get("API_KEY", "MISSING")
        open(os.path.join(os.path.dirname(__file__), "secret_out.txt"), "w").write(val)
        print(json.dumps({"t":"ack","event_id":ev["event_id"],"reply":"ok","state":state}), flush=True)
    elif t == "quiesce": print(json.dumps({"t":"checkpoint","state":state}), flush=True)
    elif t == "shutdown": break
PY
./hemera --root "$R" actor send s1 --kind go --payload '{}' >/dev/null
./hemera --root "$R" actor run s1 --json
echo "probe wrote: $(cat "$WS/secret_out.txt" 2>/dev/null)"
echo "meta contains secret value? $(grep -c 'sk-super-secret' "$R/actors/s1/meta.json")"
echo "== capabilities =="
./hemera --root "$R" capabilities --json
echo '[{"name":"demo","version":"1.0.0"}]' > "$R/plugins.json"
./hemera --root "$R" capabilities --json
kill $DPID 2>/dev/null; sleep 0.3
rm -rf "$R"

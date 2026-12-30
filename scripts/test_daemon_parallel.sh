#!/usr/bin/env bash
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/../hemera" && pwd)"
R=/tmp/htest_daemon_parallel
rm -rf "$R"; mkdir -p "$R"
cat > "$R/sleep_adapter.py" <<'PY'
import sys, json, time
delay = float(sys.argv[1]) if len(sys.argv) > 1 else 0.4
print(json.dumps({"t":"ready","name":"sleep","state_version":1}), flush=True)
for line in sys.stdin:
    m = json.loads(line)
    t = m.get("t")
    if t == "restore": print(json.dumps({"t":"restored"}), flush=True)
    elif t == "hello": print(json.dumps({"t":"hello_ack","batch":True}), flush=True)
    elif t == "deliver":
        ev = m["event"]; time.sleep(delay)
        print(json.dumps({"t":"ack","event_id":ev["event_id"],"reply":"slept","state":""}), flush=True)
    elif t == "deliver_batch":
        time.sleep(delay); evs = m.get("events", []); last = evs[-1]["event_id"] if evs else 0
        print(json.dumps({"t":"ack_batch","event_id":last,"reply":"slept","state":"","state_version":1}), flush=True)
    elif t == "quiesce": print(json.dumps({"t":"checkpoint","state":""}), flush=True)
    elif t == "shutdown": break
PY
./hemera --root "$R" init >/dev/null
HEMERA_MAX_CONCURRENCY=4 ./hemera --root "$R" daemon >/tmp/dpar_daemon.log 2>&1 & DPID=$!
sleep 0.8
for i in 1 2 3 4 5 6 7 8; do
  ./hemera --root "$R" actor create s$i --adapter process --command "python3 $R/sleep_adapter.py 0.4" >/dev/null
  ./hemera --root "$R" actor send s$i --kind go --payload '{}' >/dev/null
done
T0=$(date +%s%3N)
./hemera --root "$R" run-all --json > "$R/out.json"
T1=$(date +%s%3N)
echo "daemon_run_all_ms=$((T1-T0))"
python3 - "$R/out.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
print('actors', len(d), 'processed', sum(x['processed'] for x in d), 'errors', sum(1 for x in d if x['status']=='ERROR'))
assert len(d)==8 and sum(x['processed'] for x in d)==8
PY
kill $DPID 2>/dev/null; sleep 0.3
rm -rf "$R"

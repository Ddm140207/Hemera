#!/usr/bin/env bash
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
R=/tmp/htest_parallel
rm -rf "$R"; mkdir -p "$R"
cat > "$R/sleep_adapter.py" <<'PY'
import sys, json, time
delay = float(sys.argv[1]) if len(sys.argv) > 1 else 0.4
print(json.dumps({"t":"ready","name":"sleep","state_version":1}), flush=True)
for line in sys.stdin:
    m = json.loads(line)
    t = m.get("t")
    if t == "restore": print(json.dumps({"t":"restored"}), flush=True)
    elif t == "hello":
        print(json.dumps({"t":"hello_ack","batch":True}), flush=True)
    elif t == "deliver":
        ev = m["event"]
        time.sleep(delay)
        print(json.dumps({"t":"ack","event_id":ev["event_id"],"reply":"slept","state":""}), flush=True)
    elif t == "deliver_batch":
        time.sleep(delay)
        evs = m.get("events", [])
        last = evs[-1]["event_id"] if evs else 0
        print(json.dumps({"t":"ack_batch","event_id":last,"reply":"slept","state":"","state_version":1}), flush=True)
    elif t == "quiesce": print(json.dumps({"t":"checkpoint","state":""}), flush=True)
    elif t == "shutdown": break
PY
./hemera/hemera --root "$R" init >/dev/null
./hemera/hemera --root "$R" daemon >/tmp/par_daemon.log 2>&1 & DPID=$!
sleep 0.8
for i in 1 2 3 4 5 6 7 8; do
  ./hemera/hemera --root "$R" actor create s$i --adapter process --command "python3 $R/sleep_adapter.py 0.4" >/dev/null
  ./hemera/hemera --root "$R" actor send s$i --kind go --payload '{}' >/dev/null
done
T0=$(date +%s%3N)
OUT=$(python3 scripts/parallel_scheduler.py "$R" --workers 4)
T1=$(date +%s%3N)
ELAPSED=$((T1-T0))
echo "elapsed_ms=$ELAPSED"
echo "$OUT" | python3 -c "import json,sys; d=json.load(sys.stdin); print('scheduled', d['scheduled'], 'processed', sum(r.get('processed',0) for r in d['results']), 'errors', sum(1 for r in d['results'] if r.get('status')=='ERROR'))"
python3 -c "import json,sys; assert json.loads(sys.argv[1])['scheduled']==8; assert int(sys.argv[2]) < 2200; print('PARALLEL OK')" "$OUT" "$ELAPSED"
kill $DPID 2>/dev/null; sleep 0.3
rm -rf "$R"

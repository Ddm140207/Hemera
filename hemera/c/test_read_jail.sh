#!/usr/bin/env bash
# Read-jail verification for hemesandbox --read-jail (Landlock read allowlist).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB="$HERE/../bin/hemesandbox"
TMP="$(mktemp -d /tmp/hemera-readjail.XXXXXX)"
WS="$TMP/ws"; OUT="$TMP/outside"
mkdir -p "$WS" "$OUT"
echo "outside-secret" > "$OUT/secret.txt"
SYSARGS=(--read-allow /usr --read-allow /lib --read-allow /lib64 --read-allow /bin --read-allow /etc --read-allow /proc --read-allow /sys --read-allow /dev)
pass=0; fail=0
check() { # name expected_rc actual_rc
  if [ "$2" = "$3" ]; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1 (expected rc=$2 got rc=$3)"; fail=$((fail+1)); fi
}
# 1. Reading outside workspace is denied with --read-jail (no --read-allow for OUT)
"$SB" --read-jail "${SYSARGS[@]}" --workspace "$WS" --no-cgroup -- python3 -c "open('$OUT/secret.txt').read()" >/dev/null 2>&1
check "read outside denied without allow" 1 $?
# 2. Allowing OUT via --read-allow makes the same read succeed
"$SB" --read-jail "${SYSARGS[@]}" --read-allow "$OUT" --workspace "$WS" --no-cgroup -- python3 -c "open('$OUT/secret.txt').read()" >/dev/null 2>&1
check "read outside allowed with --read-allow" 0 $?
# 3. Workspace write still allowed
"$SB" --read-jail "${SYSARGS[@]}" --workspace "$WS" --no-cgroup -- python3 -c "open('$WS/out.txt','w').write('ok')" >/dev/null 2>&1
check "workspace write allowed" 0 $?
[ "$(cat "$WS/out.txt" 2>/dev/null)" = "ok" ] && { echo "PASS: workspace file content"; pass=$((pass+1)); } || { echo "FAIL: workspace file content"; fail=$((fail+1)); }
# 4. Write outside workspace still denied even when read is allowed
"$SB" --read-jail "${SYSARGS[@]}" --read-allow "$OUT" --workspace "$WS" --no-cgroup -- python3 -c "open('$OUT/new.txt','w').write('bad')" >/dev/null 2>&1
check "write outside denied" 1 $?
[ ! -e "$OUT/new.txt" ] && { echo "PASS: no outside file created"; pass=$((pass+1)); } || { echo "FAIL: outside file created"; fail=$((fail+1)); }
# 5. Without --read-jail host-wide read still works (backward compatible)
"$SB" --workspace "$WS" --no-cgroup -- python3 -c "open('$OUT/secret.txt').read()" >/dev/null 2>&1
check "default mode still reads host-wide" 0 $?
# 6. /dev/null remains writable under read-jail
"$SB" --read-jail "${SYSARGS[@]}" --workspace "$WS" --no-cgroup -- sh -c 'echo ok > /dev/null' >/dev/null 2>&1
check "/dev/null writable under read-jail" 0 $?
# 7. --volume RW allows writing outside workspace; without it the same write is denied
VOL="$TMP/vol"; mkdir -p "$VOL"; echo "vol-data" > "$VOL/data.txt"
"$SB" --read-jail "${SYSARGS[@]}" --read-allow "$VOL" --workspace "$WS" --no-cgroup -- python3 -c "open('$VOL/out.txt','w').write('v')" >/dev/null 2>&1
check "read-allow alone denies write to volume" 1 $?
"$SB" --read-jail "${SYSARGS[@]}" --volume "$VOL" --workspace "$WS" --no-cgroup -- python3 -c "open('$VOL/out.txt','w').write('v')" >/dev/null 2>&1
check "--volume RW allows write to volume" 0 $?
[ "$(cat "$VOL/out.txt" 2>/dev/null)" = "v" ] && { echo "PASS: volume file content"; pass=$((pass+1)); } || { echo "FAIL: volume file content"; fail=$((fail+1)); }
# 8. --volume-ro allows read but denies write
rm -f "$VOL/out.txt"
"$SB" --read-jail "${SYSARGS[@]}" --volume-ro "$VOL" --workspace "$WS" --no-cgroup -- python3 -c "open('$VOL/data.txt').read()" >/dev/null 2>&1
check "--volume-ro allows read" 0 $?
"$SB" --read-jail "${SYSARGS[@]}" --volume-ro "$VOL" --workspace "$WS" --no-cgroup -- python3 -c "open('$VOL/out.txt','w').write('bad')" >/dev/null 2>&1
check "--volume-ro denies write" 1 $?
[ ! -e "$VOL/out.txt" ] && { echo "PASS: read-only volume unchanged"; pass=$((pass+1)); } || { echo "FAIL: read-only volume modified"; fail=$((fail+1)); }
echo "READ-JAIL SUMMARY: total=$((pass+fail)) passed=$pass failed=$fail"
rm -rf "$TMP"
[ "$fail" -eq 0 ]

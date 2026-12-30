#!/usr/bin/env bash
# =============================================================================
# Project Hemera - hemesandbox CLI test harness
#
# Exercises the sandbox wrapper binary (default: hemera/bin/hemesandbox) as a
# non-root user (diego, uid 1000) inside WSL Ubuntu-24.04.
#
# Usage:
#   bash c/test_sandbox.sh
#
# Environment overrides:
#   HEMESANDBOX   path to the hemesandbox binary
#   SB_TIMEOUT    per-invocation timeout in seconds (default: 30)
#
# The harness never aborts on the first failure: every check prints an explicit
# PASS or FAIL, captured output is shown for failures, and a final summary is
# printed. Exit status is 0 only if every check passed.
# =============================================================================

set -u
set -o pipefail
export LC_ALL=C

# Make sure standard sbin dirs are reachable even when launched with a minimal
# PATH (e.g. `wsl -- bash /path/to/test_sandbox.sh`); `ip` lives in /usr/sbin.
case ":${PATH:-}:" in
    *:/usr/sbin:*) : ;;
    *) PATH="${PATH:-/usr/bin:/bin}:/usr/sbin" ;;
esac
case ":${PATH:-}:" in
    *:/sbin:*) : ;;
    *) PATH="${PATH:-/usr/bin:/bin}:/sbin" ;;
esac
export PATH

# Trace must never be inherited from the caller's environment: core checks
# expect clean stderr unless the harness itself enables trace for the soft test.
unset HEMERA_SANDBOX_TRACE

# ---------------------------------------------------------------------------
# cgroup v2 delegation context.
#
# A delegated user cgroup base (e.g. .../user@1000.service) is writable for
# mkdir and limit files, but cgroup v2 migration requires write access at the
# common ancestor of the source and destination cgroups.  When this harness is
# launched from WSL's /init.scope, unprivileged migration into the delegated
# user subtree is denied by the kernel.  Re-exec the harness once inside a
# transient `systemd-run --user --scope` so cgroup enforcement can be tested
# for real.  Set HEMERA_TEST_NO_SCOPE=1 to disable this re-exec.
# ---------------------------------------------------------------------------
find_test_cgroup_base() {
    local cand uid
    uid="$(id -u)"
    for cand in "${HEMERA_CGROUP_BASE:-}" \
                "/sys/fs/cgroup/user.slice/user-${uid}.slice/user@${uid}.service" \
                "/sys/fs/cgroup/user.slice/user-${uid}.slice/user@${uid}.service/app.slice" \
                "/sys/fs/cgroup/user.slice/user-${uid}.slice"; do
        [ -n "$cand" ] || continue
        if [ -d "$cand" ] && [ -w "$cand" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

if [ -z "${HEMERA_TEST_IN_SCOPE:-}" ] && [ -z "${HEMERA_TEST_NO_SCOPE:-}" ] \
   && [ -n "$(find_test_cgroup_base 2>/dev/null || true)" ] \
   && command -v systemd-run >/dev/null 2>&1; then
    if systemd-run --user --scope --quiet true >/dev/null 2>&1; then
        SCOPE_WRAPPER="$(mktemp "${TMPDIR:-/tmp}/hemera-sandbox-scope-wrap.XXXXXX")" || exit 1
        SCOPE_RCFILE="$(mktemp "${TMPDIR:-/tmp}/hemera-sandbox-scope-rc.XXXXXX")" || {
            rm -f "$SCOPE_WRAPPER"
            exit 1
        }
        cat >"$SCOPE_WRAPPER" <<'WRAP'
#!/bin/bash
bash "$1"
rc=$?
printf '%s\n' "$rc" > "$2"
exit 0
WRAP
        chmod +x "$SCOPE_WRAPPER"
        HEMERA_TEST_IN_SCOPE=1 systemd-run --user --scope --quiet \
            bash "$SCOPE_WRAPPER" "$0" "$SCOPE_RCFILE"
        SCOPE_RC="$(cat "$SCOPE_RCFILE" 2>/dev/null || true)"
        rm -f "$SCOPE_WRAPPER" "$SCOPE_RCFILE"
        case "$SCOPE_RC" in
            ''|*[!0-9]*) exit 1 ;;
            *) exit "$SCOPE_RC" ;;
        esac
    fi
fi

CGROUP_BASE="$(find_test_cgroup_base 2>/dev/null || true)"

SANDBOX_BIN="${HEMESANDBOX:-/mnt/c/Users/pator/Desktop/HEMERA/hemera/bin/hemesandbox}"
SB_TIMEOUT="${SB_TIMEOUT:-30}"

PASS_COUNT=0
FAIL_COUNT=0
FAILED_NAMES=()
RC=0
LAST_ID=""
TMP=""
BG_PIDS=()
DIE_TOKENS=()

cleanup() {
    local p tok
    for p in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do
        kill -KILL "$p" 2>/dev/null || true
    done
    if command -v pkill >/dev/null 2>&1; then
        for tok in ${DIE_TOKENS[@]+"${DIE_TOKENS[@]}"}; do
            pkill -KILL -f "$tok" 2>/dev/null || true
        done
    fi
    if [ -n "$TMP" ] && [ -d "$TMP" ]; then
        rm -rf -- "$TMP"
    fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
if [ ! -e "$SANDBOX_BIN" ]; then
    echo "FATAL: hemesandbox binary not found: $SANDBOX_BIN" >&2
    echo "       Build it first or set HEMESANDBOX=/path/to/hemesandbox" >&2
    exit 1
fi
if [ ! -x "$SANDBOX_BIN" ]; then
    echo "FATAL: hemesandbox binary is not executable: $SANDBOX_BIN" >&2
    exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/hemera-sandbox-test.XXXXXX")" || {
    echo "FATAL: could not create temp directory with mktemp" >&2
    exit 1
}

echo "== HEMERA hemesandbox test harness =="
echo "binary:        $SANDBOX_BIN"
echo "temp dir:      $TMP"
echo "user:          $(id -un) (uid=$(id -u), euid=$(id -u -r 2>/dev/null || id -u))"
echo "host hostname: $(hostname)"
echo "timeout:       ${SB_TIMEOUT}s per invocation"

# ---------------------------------------------------------------------------
# Reporting helpers
# ---------------------------------------------------------------------------
section() {
    printf '\n--- %s ---\n' "$1"
}

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS: %s\n' "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAILED_NAMES+=("$1")
    printf 'FAIL: %s\n' "$1"
    if [ "$#" -ge 2 ] && [ -n "$2" ]; then
        printf '      reason: %s\n' "$2"
    fi
}

# Show captured stdout/stderr for an invocation id (only on failure).
dump_run() {
    local id="$1"
    local out="$TMP/$id.out"
    local err="$TMP/$id.err"
    printf '      rc=%s\n' "$RC"
    printf '      --- stdout ---\n'
    if [ -s "$out" ]; then
        head -c 4096 "$out" | sed 's/^/      | /'
        printf '\n'
    else
        printf '      | (empty)\n'
    fi
    printf '      --- stderr ---\n'
    if [ -s "$err" ]; then
        head -c 4096 "$err" | sed 's/^/      | /'
        printf '\n'
    else
        printf '      | (empty)\n'
    fi
}

# ---------------------------------------------------------------------------
# Invocation helpers
# ---------------------------------------------------------------------------
# run_sb <id> [sandbox args...]
# Captures stdout -> $TMP/<id>.out, stderr -> $TMP/<id>.err, rc -> $RC.
run_sb() {
    local id="$1"
    shift
    LAST_ID="$id"
    timeout -k 2 "$SB_TIMEOUT" "$SANDBOX_BIN" "$@" >"$TMP/$id.out" 2>"$TMP/$id.err"
    RC=$?
}

# run_sb_stdin <id> <input-file> [sandbox args...]
run_sb_stdin() {
    local id="$1"
    local infile="$2"
    shift 2
    LAST_ID="$id"
    timeout -k 2 "$SB_TIMEOUT" "$SANDBOX_BIN" "$@" <"$infile" >"$TMP/$id.out" 2>"$TMP/$id.err"
    RC=$?
}

# ---------------------------------------------------------------------------
# Check helpers (all take an invocation id whose .out/.err live in $TMP)
# ---------------------------------------------------------------------------
check_rc() { # <id> <expected_rc> <label>
    local id="$1" expected="$2" label="$3"
    if [ "$RC" -eq "$expected" ]; then
        pass "$id: $label (rc=$RC)"
    else
        local detail="expected rc=$expected, got rc=$RC"
        if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
            detail="$detail (TIMEOUT after ${SB_TIMEOUT}s)"
        fi
        fail "$id: $label" "$detail"
        dump_run "$id"
    fi
}

check_rc_nonzero() { # <id> <label>
    local id="$1" label="$2"
    if [ "$RC" -ne 0 ] && [ "$RC" -ne 124 ] && [ "$RC" -ne 137 ]; then
        pass "$id: $label (rc=$RC)"
    else
        local detail="expected nonzero non-timeout rc, got rc=$RC"
        if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
            detail="$detail (TIMEOUT after ${SB_TIMEOUT}s)"
        fi
        fail "$id: $label" "$detail"
        dump_run "$id"
    fi
}

check_out_eq() { # <id> <expected> <label>
    local id="$1" expected="$2" label="$3"
    local actual
    actual="$(cat "$TMP/$id.out" 2>/dev/null || true)"
    if [ "$actual" = "$expected" ]; then
        pass "$id: $label"
    else
        fail "$id: $label" "expected [$(printf '%q' "$expected")], got [$(printf '%q' "$actual")]"
        dump_run "$id"
    fi
}

check_err_eq() { # <id> <expected> <label>
    local id="$1" expected="$2" label="$3"
    local actual
    actual="$(cat "$TMP/$id.err" 2>/dev/null || true)"
    if [ "$actual" = "$expected" ]; then
        pass "$id: $label"
    else
        fail "$id: $label" "expected [$(printf '%q' "$expected")], got [$(printf '%q' "$actual")]"
        dump_run "$id"
    fi
}

check_out_contains() { # <id> <fixed-needle> <label>
    local id="$1" needle="$2" label="$3"
    if grep -Fq -- "$needle" "$TMP/$id.out" 2>/dev/null; then
        pass "$id: $label"
    else
        fail "$id: $label" "stdout does not contain [$(printf '%q' "$needle")]"
        dump_run "$id"
    fi
}

check_out_not_contains() { # <id> <fixed-needle> <label>
    local id="$1" needle="$2" label="$3"
    if grep -Fq -- "$needle" "$TMP/$id.out" 2>/dev/null; then
        fail "$id: $label" "stdout unexpectedly contains [$(printf '%q' "$needle")]"
        dump_run "$id"
    else
        pass "$id: $label"
    fi
}

check_out_match() { # <id> <ere-regex> <label>
    local id="$1" regex="$2" label="$3"
    if grep -Eq -- "$regex" "$TMP/$id.out" 2>/dev/null; then
        pass "$id: $label"
    else
        fail "$id: $label" "stdout has no line matching /$regex/"
        dump_run "$id"
    fi
}

check_out_not_match() { # <id> <ere-regex> <label>
    local id="$1" regex="$2" label="$3"
    if grep -Eq -- "$regex" "$TMP/$id.out" 2>/dev/null; then
        fail "$id: $label" "stdout unexpectedly matches /$regex/"
        dump_run "$id"
    else
        pass "$id: $label"
    fi
}

check_err_empty() { # <id> <label>
    local id="$1" label="$2"
    if [ -s "$TMP/$id.err" ]; then
        fail "$id: $label" "stderr is not empty ($(wc -c <"$TMP/$id.err" | tr -d ' ') bytes)"
        dump_run "$id"
    else
        pass "$id: $label"
    fi
}

check_err_nonempty() { # <id> <label>
    local id="$1" label="$2"
    if [ -s "$TMP/$id.err" ]; then
        pass "$id: $label"
    else
        fail "$id: $label" "stderr is empty (a diagnostic was expected)"
        dump_run "$id"
    fi
}

check_combined_contains() { # <id> <fixed-needle> <label>
    local id="$1" needle="$2" label="$3"
    if grep -Fq -- "$needle" "$TMP/$id.out" "$TMP/$id.err" 2>/dev/null; then
        pass "$id: $label"
    else
        fail "$id: $label" "stdout+stderr do not contain [$(printf '%q' "$needle")]"
        dump_run "$id"
    fi
}

check_line_eq() { # <id> <line-number> <expected> <label>
    local id="$1" lineno="$2" expected="$3" label="$4"
    local actual
    actual="$(sed -n "${lineno}p" "$TMP/$id.out" 2>/dev/null | sed 's/\r$//')"
    if [ "$actual" = "$expected" ]; then
        pass "$id: $label"
    else
        fail "$id: $label" "line $lineno: expected [$(printf '%q' "$expected")], got [$(printf '%q' "$actual")]"
        dump_run "$id"
    fi
}

check_line_match() { # <id> <line-number> <ere-regex> <label>
    local id="$1" lineno="$2" regex="$3" label="$4"
    local line
    line="$(sed -n "${lineno}p" "$TMP/$id.out" 2>/dev/null | sed 's/\r$//')"
    if printf '%s\n' "$line" | grep -Eq -- "$regex"; then
        pass "$id: $label"
    else
        fail "$id: $label" "line $lineno [$(printf '%q' "$line")] does not match /$regex/"
        dump_run "$id"
    fi
}

# Seccomp blocking check: accept either SIGSYS termination (rc 159 or 31, no
# "<TOKEN>" output) or an EPERM return (rc 0 and a line "<TOKEN> -1 1").
check_seccomp_blocked() { # <id> <label> <RETURNED-TOKEN>
    local id="$1" label="$2" token="$3"
    local out="$TMP/$id.out"
    local ok=0
    local reason=""

    if [ "$RC" -eq 159 ] || [ "$RC" -eq 31 ]; then
        if grep -Fq -- "$token" "$out" 2>/dev/null; then
            reason="rc=$RC (SIGSYS) but output contains $token"
        else
            ok=1
            reason="killed by SIGSYS (rc=$RC), no $token output"
        fi
    elif [ "$RC" -eq 0 ]; then
        if grep -Eq -- "^${token} -1 1[[:space:]]*$" "$out" 2>/dev/null \
            && ! grep -Eq -- "^${token}[[:space:]]+0([[:space:]]|$)" "$out" 2>/dev/null; then
            ok=1
            reason="syscall denied with EPERM (${token} -1 1), process survived"
        else
            reason="rc=0 but output is not a clean '${token} -1 1' EPERM result"
        fi
    else
        reason="expected SIGSYS kill (rc 159/31) or EPERM (rc 0, '${token} -1 1'); got rc=$RC"
        if [ "$RC" -eq 124 ] || [ "$RC" -eq 137 ]; then
            reason="$reason (TIMEOUT after ${SB_TIMEOUT}s)"
        fi
    fi

    if [ "$ok" -eq 1 ]; then
        pass "$id: $label ($reason)"
    else
        fail "$id: $label" "$reason"
        dump_run "$id"
    fi
}

# ===========================================================================
# 1. Default sandbox: basic command
# ===========================================================================
section "1. Default sandbox: basic command execution"
run_sb t01_echo /bin/sh -c 'echo hello-sandbox'
check_rc t01_echo 0 "default sandbox /bin/sh echo exits 0"
check_out_eq t01_echo 'hello-sandbox' "stdout is exactly 'hello-sandbox'"
check_err_empty t01_echo "stderr is empty"

# ===========================================================================
# 2. Introspection: PID 1, hostname, uid_map, caps, NoNewPrivs, Seccomp
# ===========================================================================
section "2. Default sandbox: namespace / capability introspection"
HOST_HOSTNAME_BEFORE="$(hostname)"
run_sb t02_introspect /bin/sh -c 'echo $$; hostname; cat /proc/self/uid_map; grep -E "^(CapEff|NoNewPrivs|Seccomp):" /proc/self/status'
check_rc t02_introspect 0 "introspection command exits 0"
check_line_eq t02_introspect 1 "1" "first output line is 1 (PID 1 inside new PID namespace)"
check_line_eq t02_introspect 2 "hemera-cell" "second output line is hostname hemera-cell"
MY_UID="$(id -u)"
check_line_match t02_introspect 3 "^[[:space:]]*0[[:space:]]+${MY_UID}[[:space:]]+1[[:space:]]*$" "uid_map maps inside uid 0 to host uid ${MY_UID} (length 1)"
check_out_match t02_introspect '^CapEff:[[:space:]]+0{16}$' "CapEff ends with 16 zeros (0000000000000000)"
check_out_match t02_introspect '^NoNewPrivs:[[:space:]]+1$' "NoNewPrivs is 1"
check_out_match t02_introspect '^Seccomp:[[:space:]]+2$' "Seccomp is 2 (filter mode)"
HOST_HOSTNAME_AFTER="$(hostname)"
if [ "$HOST_HOSTNAME_BEFORE" = "$HOST_HOSTNAME_AFTER" ]; then
    pass "t02_introspect: host hostname unchanged before/after (${HOST_HOSTNAME_BEFORE})"
else
    fail "t02_introspect: host hostname unchanged before/after" "before=[$HOST_HOSTNAME_BEFORE] after=[$HOST_HOSTNAME_AFTER]"
fi

# ===========================================================================
# 3. Network namespace: only lo inside, host keeps its interfaces
# ===========================================================================
section "3. Default sandbox: network namespace isolation"
run_sb t03_net /bin/sh -c 'ip -o link show; echo ---; cat /proc/net/dev'
check_rc t03_net 0 "network introspection command exits 0"

# Split stdout at the '---' marker.
awk '/^---[[:space:]]*$/{seen=1; next} !seen{print}' "$TMP/t03_net.out" >"$TMP/t03_net.links"
awk '/^---[[:space:]]*$/{seen=1; next} seen{print}' "$TMP/t03_net.out" >"$TMP/t03_net.dev"

# Interface names from `ip -o link show` ("1: lo: <...>" -> "lo").
awk 'NF { n=split($0, a, ": "); if (n >= 2) print a[2]; }' "$TMP/t03_net.links" >"$TMP/t03_net.link_names"
# Interface names from /proc/net/dev (skip header lines, which contain '|').
awk '/\|/ { next } /:/ { line=$0; sub(/:.*/, "", line); gsub(/[[:space:]]/, "", line); if (line != "") print line }' "$TMP/t03_net.dev" >"$TMP/t03_net.dev_names"

LINK_COUNT="$(grep -c '[^[:space:]]' "$TMP/t03_net.links" || true)"
LINK_NAMES="$(cat "$TMP/t03_net.link_names" 2>/dev/null || true)"
if [ "$LINK_COUNT" -eq 1 ]; then
    pass "t03_net: exactly one interface line from ip -o link (count=$LINK_COUNT)"
else
    fail "t03_net: exactly one interface line from ip -o link" "expected 1, got $LINK_COUNT"
    dump_run t03_net
fi
if [ "$LINK_NAMES" = "lo" ]; then
    pass "t03_net: only interface inside netns is lo"
else
    fail "t03_net: only interface inside netns is lo" "got [$(printf '%q' "$LINK_NAMES")]"
    dump_run t03_net
fi
check_out_not_match t03_net '^[0-9]+:[[:space:]]*(eth|en|wl|wlan|docker|virbr|br-|veth|tun|tap|sit|ip6)' "no eth/en/wl/docker/veth/etc. interface line inside netns"
check_out_not_contains t03_net 'eth0' "no eth0 mention in netns output"

DEV_COUNT="$(grep -c '[^[:space:]]' "$TMP/t03_net.dev_names" || true)"
DEV_NAMES="$(cat "$TMP/t03_net.dev_names" 2>/dev/null || true)"
if [ "$DEV_COUNT" -eq 1 ] && [ "$DEV_NAMES" = "lo" ]; then
    pass "t03_net: /proc/net/dev lists only lo inside netns"
else
    fail "t03_net: /proc/net/dev lists only lo inside netns" "count=$DEV_COUNT names=[$(printf '%q' "$DEV_NAMES")]"
    dump_run t03_net
fi

# Host comparison (WSL host has eth0; stay robust if a host only has lo).
HOST_IP="$(ip -o link show 2>/dev/null || true)"
HOST_LINK_COUNT="$(printf '%s\n' "$HOST_IP" | grep -c '[^[:space:]]' || true)"
if [ "$HOST_LINK_COUNT" -gt 1 ]; then
    if [ "$HOST_LINK_COUNT" -gt "$LINK_COUNT" ]; then
        pass "t03_net: host retains extra interfaces ($HOST_LINK_COUNT on host vs $LINK_COUNT inside sandbox)"
    else
        fail "t03_net: host retains extra interfaces" "host count=$HOST_LINK_COUNT not greater than sandbox count=$LINK_COUNT"
    fi
else
    printf 'NOTE: host has only %s interface line(s); skipping host-vs-sandbox interface count comparison\n' "$HOST_LINK_COUNT"
fi
if printf '%s\n' "$HOST_IP" | grep -Fq 'eth0'; then
    if grep -Fq 'eth0' "$TMP/t03_net.out"; then
        fail "t03_net: host eth0 is hidden inside sandbox" "sandbox output mentions eth0"
        dump_run t03_net
    else
        pass "t03_net: host eth0 is hidden inside sandbox"
    fi
else
    printf 'NOTE: host has no eth0; skipping eth0-specific host comparison\n'
fi

# ===========================================================================
# 4. Seccomp basic: allowed command, forbidden unshare, forbidden mount
# ===========================================================================
section "4. Seccomp basic: allowed command and blocked syscalls"

# 4a) explicit --seccomp basic permits a normal command
run_sb t04a_seccomp_basic --seccomp basic /bin/sh -c 'echo ok'
check_rc t04a_seccomp_basic 0 "--seccomp basic /bin/sh echo exits 0"
check_out_eq t04a_seccomp_basic 'ok' "--seccomp basic stdout is 'ok'"
check_err_empty t04a_seccomp_basic "--seccomp basic stderr is empty"

# 4b) unshare(CLONE_NEWNS = 0x00020000)? Contract uses 0x10000000 (CLONE_NEWUSER?);
#     the exact flag does not matter: the syscall itself must be blocked.
UNSHARE_PY="import ctypes; libc=ctypes.CDLL('libc.so.6', use_errno=True); r=libc.unshare(0x10000000); print('UNSHARE-RETURNED', r, ctypes.get_errno())"
run_sb t04b_seccomp_unshare --seccomp basic python3 -c "$UNSHARE_PY"
check_seccomp_blocked t04b_seccomp_unshare "seccomp basic blocks unshare() (SIGSYS or EPERM, never success)" "UNSHARE-RETURNED"

# 4c) mount() must be blocked the same way, while Python still starts and prints
MOUNT_PY="import ctypes; libc=ctypes.CDLL('libc.so.6', use_errno=True); r=libc.mount(None, b'/tmp', None, 0, None); print('MOUNT-RETURNED', r, ctypes.get_errno())"
run_sb t04c_seccomp_mount --seccomp basic python3 -c "$MOUNT_PY"
check_seccomp_blocked t04c_seccomp_mount "seccomp basic blocks mount() (SIGSYS or EPERM, never success)" "MOUNT-RETURNED"

# 4d) prctl(2) option filtering (H-05): PR_SET_PDEATHSIG and other unsafe
#     options must return EPERM, while safe operations remain available.
PRCTL_PY=$'import ctypes\nlibc = ctypes.CDLL("libc.so.6", use_errno=True)\nlibc.prctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong]\nlibc.prctl.restype = ctypes.c_int\nfor opt in (1, 22, 26, 35, 36):\n    ctypes.set_errno(0)\n    r = libc.prctl(opt, 0, 0, 0, 0)\n    print("PRCTL-BLOCKED", opt, r, ctypes.get_errno())\nname = ctypes.create_string_buffer(b"hemera-probe", 32)\nr_set = libc.prctl(15, ctypes.addressof(name), 0, 0, 0)\nout = ctypes.create_string_buffer(32)\nr_get = libc.prctl(16, ctypes.addressof(out), 0, 0, 0)\nctypes.set_errno(0)\nr_amb = libc.prctl(47, 1, 0, 0, 0)\ne_amb = ctypes.get_errno()\nprint("PRCTL-ALLOWED", r_set, r_get, out.value.decode(), r_amb, e_amb)\n'
run_sb t04d_prctl_options --seccomp basic python3 -c "$PRCTL_PY"
check_rc t04d_prctl_options 0 "prctl option probe exits 0 (EPERM filtering, no SIGSYS kill)"
for opt in 1 22 26 35 36; do
    check_out_contains t04d_prctl_options "PRCTL-BLOCKED $opt -1 1" "prctl option $opt returns EPERM (blocked)"
done
check_out_contains t04d_prctl_options "PRCTL-ALLOWED 0 0 hemera-probe 0 0" "safe prctl PR_SET_NAME/PR_GET_NAME/PR_CAP_AMBIENT_IS_SET still allowed"

# ===========================================================================
# 5. RLIMIT_AS via --max-as-mb 64
# ===========================================================================
section "5. RLIMIT_AS: --max-as-mb 64 forces MemoryError"
run_sb t05_max_as_mb --max-as-mb 64 python3 -c 'x=bytearray(200*1024*1024)'
check_rc_nonzero t05_max_as_mb "200MB bytearray under --max-as-mb 64 fails (does not succeed)"
check_combined_contains t05_max_as_mb "MemoryError" "stdout+stderr contain MemoryError"

# ===========================================================================
# 6. --no-sandbox: host PID namespace, host hostname, exit 0
# ===========================================================================
section "6. --no-sandbox: rlimits only, no namespaces/seccomp"
HOST_HOSTNAME_NS="$(hostname)"
run_sb t06_no_sandbox --no-sandbox /bin/sh -c 'echo no-sandbox-ok; echo $$; hostname'
check_rc t06_no_sandbox 0 "--no-sandbox command exits 0"
check_line_eq t06_no_sandbox 1 "no-sandbox-ok" "stdout line 1 is no-sandbox-ok"
NO_SANDBOX_PID="$(sed -n '2p' "$TMP/t06_no_sandbox.out" 2>/dev/null | sed 's/\r$//')"
if printf '%s\n' "$NO_SANDBOX_PID" | grep -Eq '^[0-9]+$' && [ "$NO_SANDBOX_PID" -ne 1 ]; then
    pass "t06_no_sandbox: \$\$ is a numeric host PID != 1 (${NO_SANDBOX_PID})"
else
    fail "t06_no_sandbox: \$\$ is a numeric host PID != 1" "got [$(printf '%q' "$NO_SANDBOX_PID")]"
    dump_run t06_no_sandbox
fi
check_line_eq t06_no_sandbox 3 "$HOST_HOSTNAME_NS" "hostname equals host hostname (${HOST_HOSTNAME_NS})"

# ===========================================================================
# 7. Existing Blood binary under default sandbox + seccomp basic
# ===========================================================================
section "7. Existing Blood binary: /home/diego/bench1/bench1"
BENCH1="/home/diego/bench1/bench1"
if [ ! -e "$BENCH1" ]; then
    fail "t07_bench1: bench1 under default sandbox" "binary missing: $BENCH1 (must FAIL, not skip)"
elif [ ! -x "$BENCH1" ]; then
    fail "t07_bench1: bench1 under default sandbox" "binary not executable: $BENCH1 (must FAIL, not skip)"
else
    run_sb t07_bench1 --seccomp basic -- "$BENCH1"
    check_rc t07_bench1 0 "bench1 under default sandbox + seccomp basic exits 0"
    check_combined_contains t07_bench1 'ok' "bench1 output (stdout+stderr) contains 'ok'"
fi

# 7b) Real Hemera Blood adapter (AAP v1 over stdio) under the default sandbox:
#     it must print its ready line and exit cleanly on shutdown.
HEMERA_BIN="/mnt/c/Users/pator/Desktop/HEMERA/hemera/hemera"
if [ ! -x "$HEMERA_BIN" ]; then
    fail "t07b_blood_adapter: hemera __adapter notes under default sandbox" "binary missing/not executable: $HEMERA_BIN (must FAIL, not skip)"
else
    printf '{"t":"shutdown"}\n' >"$TMP/t07b_notes.in"
    run_sb_stdin t07b_blood_adapter "$TMP/t07b_notes.in" --workspace /tmp --seccomp basic -- "$HEMERA_BIN" __adapter notes
    check_rc t07b_blood_adapter 0 "Blood adapter 'hemera __adapter notes' exits 0 under default sandbox + seccomp basic"
    check_out_contains t07b_blood_adapter '"t":"ready"' "Blood adapter emits its ready line on stdout"
    check_out_contains t07b_blood_adapter '"name":"builtin:notes"' "Blood adapter ready line identifies builtin:notes"
fi

# ===========================================================================
# 8. Extra contract checks
# ===========================================================================
section "8. Extra contract checks"

# 8a) exit code propagation
run_sb t08_exit /bin/sh -c 'exit 42'
check_rc t08_exit 42 "child exit code 42 propagates through sandbox"

# 8b) direct signal propagation (required contract behavior).  The adapter is
#     PID 1 of its PID namespace, so unhandled signals sent from inside the
#     namespace (including a self-sent SIGKILL) are ignored by the kernel
#     (documented limit).  A synchronous SIGSEGV cannot be ignored and kills
#     PID 1 directly; the wrapper must report 128+11=139.
run_sb t08_signal_direct python3 -c 'import ctypes; ctypes.string_at(0)'
check_rc t08_signal_direct 139 "PID 1 killed by SIGSEGV reports 139 (128+11)"

# 8b2) documented PID 1 behaviour: unhandled SIGTERM from inside is ignored.
run_sb t08_signal_term_init /bin/sh -c 'kill -TERM $$; echo term-ignored'
check_rc t08_signal_term_init 0 "PID 1 ignores unhandled SIGTERM from inside its namespace"
check_out_eq t08_signal_term_init 'term-ignored' "PID 1 survives its own unhandled SIGTERM (documented limit)"

# 8c) signal propagation via a non-PID-1 child (SIGTERM -> 128+15)
run_sb t08_signal_child /bin/sh -c 'sh -c "kill -TERM \$\$"; exit $?'
check_rc t08_signal_child 143 "child process killed by SIGTERM reports 143 (128+15)"

# 8d) stdin/stdout/stderr preservation
printf 'ping-stdin\n' >"$TMP/t08_stdio.in"
run_sb_stdin t08_stdio "$TMP/t08_stdio.in" /bin/sh -c 'cat; echo err-line >&2; echo out-line'
check_rc t08_stdio 0 "stdin/stdout/stderr command exits 0"
STDIO_EXPECTED_STDOUT=$'ping-stdin\nout-line'
check_out_eq t08_stdio "$STDIO_EXPECTED_STDOUT" "stdout has ping-stdin then out-line in order"
check_err_eq t08_stdio 'err-line' "stderr has err-line only (stream separation preserved)"

# 8e) --workspace valid dir and missing dir
WS_DIR="$TMP/ws"
mkdir -p "$WS_DIR"
WS_REAL="$(realpath "$WS_DIR")"
run_sb t08_workspace --workspace "$WS_REAL" /bin/sh -c pwd
check_rc t08_workspace 0 "--workspace <existing dir> exits 0"
check_out_eq t08_workspace "$WS_REAL" "pwd inside --workspace equals realpath of workspace"
run_sb t08_workspace_missing --workspace "$TMP/does-not-exist" /bin/sh -c true
check_rc t08_workspace_missing 125 "missing --workspace directory fails with rc 125"
check_err_nonempty t08_workspace_missing "missing --workspace directory prints diagnostic on stderr"

# 8f) nonexistent program
run_sb t08_nonexistent /definitely/not/here
check_rc t08_nonexistent 127 "nonexistent program /definitely/not/here returns rc 127"
check_err_nonempty t08_nonexistent "nonexistent program prints diagnostic on stderr"

# 8g) bad option value
run_sb t08_bad_option --seccomp bogus /bin/true
check_rc t08_bad_option 125 "bad option '--seccomp bogus' returns rc 125"
check_err_nonempty t08_bad_option "bad option '--seccomp bogus' prints diagnostic on stderr"

# 8h) -- separator
run_sb t08_dashdash -- /bin/sh -c 'echo dashdash-ok'
check_rc t08_dashdash 0 "'--' separator invocation exits 0"
check_out_eq t08_dashdash 'dashdash-ok' "'--' separator passes program and args through"

# 8i) --seccomp none keeps namespaces, disables filter
run_sb t08_seccomp_none --seccomp none /bin/sh -c 'hostname; grep ^Seccomp: /proc/self/status'
check_rc t08_seccomp_none 0 "--seccomp none command exits 0"
check_line_eq t08_seccomp_none 1 "hemera-cell" "--seccomp none still applies UTS namespace (hostname hemera-cell)"
check_out_match t08_seccomp_none '^Seccomp:[[:space:]]+0$' "--seccomp none reports Seccomp: 0"

# 8j) --max-pids and --cpu-secs smoke checks (acceptance only, no exhaustion)
run_sb t08_max_pids --max-pids 32 /bin/sh -c 'echo pids-ok'
check_rc t08_max_pids 0 "--max-pids 32 accepted (exit 0)"
check_out_eq t08_max_pids 'pids-ok' "--max-pids 32 smoke stdout is pids-ok"
run_sb t08_cpu_secs --cpu-secs 5 /bin/sh -c 'echo cpu-ok'
check_rc t08_cpu_secs 0 "--cpu-secs 5 accepted (exit 0)"
check_out_eq t08_cpu_secs 'cpu-ok' "--cpu-secs 5 smoke stdout is cpu-ok"

# 8k) default rlimits (contract: RLIMIT_CORE=0, RLIMIT_NOFILE<=1024, RLIMIT_NPROC=4096)
RLIMITS_PY='import resource; print(resource.getrlimit(resource.RLIMIT_CORE)[0], resource.getrlimit(resource.RLIMIT_NOFILE)[0], resource.getrlimit(resource.RLIMIT_NPROC)[0])'
run_sb t08_rlimits python3 -c "$RLIMITS_PY"
check_rc t08_rlimits 0 "default rlimits introspection exits 0"
RL_LINE="$(sed -n '1p' "$TMP/t08_rlimits.out" 2>/dev/null | sed 's/\r$//')"
RL_CORE=""
RL_NOFILE=""
RL_NPROC=""
if [ -n "$RL_LINE" ]; then
    read -r RL_CORE RL_NOFILE RL_NPROC <<<"$RL_LINE" || true
fi
if [ "$RL_CORE" = "0" ]; then
    pass "t08_rlimits: RLIMIT_CORE soft limit is 0"
else
    fail "t08_rlimits: RLIMIT_CORE soft limit is 0" "got [$(printf '%q' "$RL_CORE")] (line=[$(printf '%q' "$RL_LINE")])"
    dump_run t08_rlimits
fi
if printf '%s\n' "$RL_NOFILE" | grep -Eq '^[0-9]+$' && [ "$RL_NOFILE" -gt 0 ] && [ "$RL_NOFILE" -le 1024 ]; then
    pass "t08_rlimits: RLIMIT_NOFILE soft limit is <= 1024 (${RL_NOFILE})"
else
    fail "t08_rlimits: RLIMIT_NOFILE soft limit is <= 1024" "got [$(printf '%q' "$RL_NOFILE")] (line=[$(printf '%q' "$RL_LINE")])"
    dump_run t08_rlimits
fi
if [ "$RL_NPROC" = "4096" ]; then
    pass "t08_rlimits: RLIMIT_NPROC soft limit is 4096"
else
    fail "t08_rlimits: RLIMIT_NPROC soft limit is 4096" "got [$(printf '%q' "$RL_NPROC")] (line=[$(printf '%q' "$RL_LINE")])"
    dump_run t08_rlimits
fi

# 8l) compatibility aliases used by the current Hemera runtime.blood:
#     --memory-mb (== --max-as-mb) and --pids-max (== --max-pids).
run_sb t08_alias_flags --memory-mb 256 --pids-max 64 --seccomp basic -- /bin/sh -c 'echo alias-ok'
check_rc t08_alias_flags 0 "--memory-mb/--pids-max aliases accepted (exit 0)"
check_out_eq t08_alias_flags 'alias-ok' "alias-flag invocation prints alias-ok"

# ===========================================================================
# 9. Optional HEMERA_SANDBOX_TRACE=1 (soft note, exact format never asserted)
# ===========================================================================
section "9. Optional HEMERA_SANDBOX_TRACE=1 (soft)"
HEMERA_SANDBOX_TRACE=1 timeout -k 2 "$SB_TIMEOUT" "$SANDBOX_BIN" /bin/sh -c 'echo trace-ok' >"$TMP/t09_trace.out" 2>"$TMP/t09_trace.err"
RC=$?
LAST_ID="t09_trace"
check_rc t09_trace 0 "HEMERA_SANDBOX_TRACE=1 does not break execution (exit 0)"
check_out_eq t09_trace 'trace-ok' "HEMERA_SANDBOX_TRACE=1 preserves stdout"
if [ -s "$TMP/t09_trace.err" ]; then
    TRACE_LINES="$(wc -l <"$TMP/t09_trace.err" | tr -d ' ')"
    printf 'NOTE: HEMERA_SANDBOX_TRACE=1 wrote %s stderr line(s); first line: %s\n' "$TRACE_LINES" "$(head -n 1 "$TMP/t09_trace.err")"
else
    printf 'NOTE: HEMERA_SANDBOX_TRACE=1 produced no stderr output (trace is optional; not a failure)\n'
fi

# ===========================================================================
# 10. Die-with-parent: daemon SIGKILL must cascade through the whole chain
# ===========================================================================
section "10. Die-with-parent (PDEATHSIG cascade)"

cat >"$TMP/die_parent.py" <<'PY'
import subprocess
import sys
import time

sandbox, mode, token = sys.argv[1], sys.argv[2], sys.argv[3]
extra = sys.argv[4] if len(sys.argv) > 4 else ""
if extra == "clear-pdeathsig":
    adapter_code = (
        "import ctypes, sys, time; "
        "libc = ctypes.CDLL('libc.so.6', use_errno=True); "
        "libc.prctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong]; "
        "libc.prctl.restype = ctypes.c_int; "
        "ctypes.set_errno(0); "
        "r = libc.prctl(1, 0, 0, 0, 0); "
        "print('CLEAR-RC', r, ctypes.get_errno(), file=sys.stderr, flush=True); "
        "time.sleep(60)"
    )
else:
    adapter_code = "import time; time.sleep(60)"
if mode == "no-sandbox":
    argv = [sandbox, "--no-sandbox", "--workspace", "/tmp", "--"]
else:
    argv = [sandbox, "--workspace", "/tmp", "--seccomp", "basic", "--"]
argv += ["python3", "-c", adapter_code, token]
child = subprocess.Popen(argv)
print(child.pid, flush=True)
time.sleep(60)
PY

check_die_with_parent() { # <id> <mode> [clear-pdeathsig]
    local id="$1" mode="$2" extra="${3:-}"
    local token="hemera-die-${id}-$$-${RANDOM}"
    local pidfile="$TMP/$id.sbpid"
    local errfile="$TMP/$id.parent.err"
    local parent_pid sb_pid i count gone sb_alive tok_alive clear_ok

    : >"$pidfile"
    : >"$errfile"
    DIE_TOKENS+=("$token")

    python3 "$TMP/die_parent.py" "$SANDBOX_BIN" "$mode" "$token" "$extra" \
        >"$pidfile" 2>"$errfile" &
    parent_pid=$!
    BG_PIDS+=("$parent_pid")

    # Wait up to 5s for the helper to start hemesandbox and print its PID.
    for i in $(seq 1 100); do
        if [ -s "$pidfile" ]; then
            break
        fi
        if ! kill -0 "$parent_pid" 2>/dev/null; then
            break
        fi
        sleep 0.05
    done

    sb_pid="$(head -n 1 "$pidfile" 2>/dev/null | tr -d '[:space:]')"
    if ! printf '%s\n' "$sb_pid" | grep -Eq '^[0-9]+$'; then
        fail "$id: helper parent prints the hemesandbox PID" "pidfile=[$(cat "$pidfile" 2>/dev/null || true)] parent_err=[$(cat "$errfile" 2>/dev/null || true)]"
        kill -KILL "$parent_pid" 2>/dev/null || true
        wait "$parent_pid" 2>/dev/null || true
        return
    fi
    pass "$id: helper parent launched hemesandbox (pid=$sb_pid)"

    if kill -0 "$sb_pid" 2>/dev/null; then
        pass "$id: hemesandbox parent is alive before the daemon is killed"
    else
        fail "$id: hemesandbox parent is alive before the daemon is killed" "pid $sb_pid not running; parent_err=[$(cat "$errfile" 2>/dev/null || true)]"
        kill -KILL "$parent_pid" 2>/dev/null || true
        wait "$parent_pid" 2>/dev/null || true
        return
    fi

    # Wait up to 5s for the adapter process (python3 sleep) to be running.
    # Matching cmdlines: helper parent, hemesandbox main, intermediate
    # supervisor and the adapter itself (default: 4, --no-sandbox: 3).
    count=0
    for i in $(seq 1 100); do
        count="$(pgrep -f "$token" 2>/dev/null | wc -l | tr -d ' ')"
        if [ "$count" -ge 3 ]; then
            break
        fi
        sleep 0.05
    done
    if [ "$count" -ge 3 ]; then
        pass "$id: adapter process chain is running before kill (matching processes=$count)"
    else
        fail "$id: adapter process chain is running before kill" "expected >=3 token processes, got $count; parent_err=[$(cat "$errfile" 2>/dev/null || true)]"
        kill -KILL "$parent_pid" 2>/dev/null || true
        wait "$parent_pid" 2>/dev/null || true
        return
    fi

    # H-05 scenario: adapter attempts to clear its PDEATHSIG before we kill
    # the parent.  Under seccomp basic the attempt must return EPERM, and the
    # whole chain must still die promptly below.
    if [ "$extra" = "clear-pdeathsig" ]; then
        clear_ok=0
        for i in $(seq 1 100); do
            if grep -Fq 'CLEAR-RC -1 1' "$errfile" 2>/dev/null; then
                clear_ok=1
                break
            fi
            sleep 0.05
        done
        if [ "$clear_ok" -eq 1 ]; then
            pass "$id: adapter PR_SET_PDEATHSIG(0) attempt returned EPERM (-1, errno 1)"
        else
            fail "$id: adapter PR_SET_PDEATHSIG(0) attempt returned EPERM" "expected CLEAR-RC -1 1 in stderr; got [$(cat "$errfile" 2>/dev/null || true)]"
            kill -KILL "$parent_pid" 2>/dev/null || true
            wait "$parent_pid" 2>/dev/null || true
            return
        fi
    fi

    # SIGKILL the daemon stand-in.
    kill -KILL "$parent_pid" 2>/dev/null || true
    wait "$parent_pid" 2>/dev/null || true

    # Everything must vanish within 1 second.
    gone=0
    for i in $(seq 1 20); do
        sb_alive=0
        tok_alive=0
        if kill -0 "$sb_pid" 2>/dev/null; then
            sb_alive=1
        fi
        if pgrep -f "$token" >/dev/null 2>&1; then
            tok_alive=1
        fi
        if [ "$sb_alive" -eq 0 ] && [ "$tok_alive" -eq 0 ]; then
            gone=1
            break
        fi
        sleep 0.05
    done

    if [ "$gone" -eq 1 ]; then
        pass "$id: whole chain (hemesandbox + adapter) gone within 1s of parent SIGKILL"
        # hemesandbox main was SIGKILLed, so it could not rmdir its cgroup
        # itself.  Remove the empty test cgroup from the delegated base.
        if [ -n "${CGROUP_BASE:-}" ]; then
            for cgdir in "$CGROUP_BASE/hemera-$sb_pid"-*; do
                if [ -d "$cgdir" ]; then
                    rmdir "$cgdir" 2>/dev/null || true
                fi
            done
        fi
    else
        fail "$id: whole chain (hemesandbox + adapter) gone within 1s of parent SIGKILL" "still alive: hemesandbox_pid_alive=$sb_alive token_procs=$tok_alive"
        ps -eo pid,ppid,stat,args | grep -E "(hemesandbox|${token})" | grep -v grep | sed 's/^/      | /' || true
        # Best-effort cleanup so later tests are not polluted.
        if command -v pkill >/dev/null 2>&1; then
            pkill -KILL -f "$token" 2>/dev/null || true
        fi
    fi
}

check_die_with_parent t10_die_default default
check_die_with_parent t10_die_no_sandbox no-sandbox
check_die_with_parent t10_die_clear_attempt default clear-pdeathsig

# ===========================================================================
# 11. Landlock filesystem write-jail
# ===========================================================================
section "11. Landlock filesystem write-jail"

JAIL_WS="$TMP/jail-ws"
mkdir -p "$JAIL_WS"
JAIL_OUT_EXIST="$TMP/jail-outside-existing.txt"
JAIL_OUT_NEW="$TMP/jail-outside-new.txt"
JAIL_OUT_DIR="$TMP/jail-outside-dir"
printf 'outside-read-ok\n' >"$JAIL_OUT_EXIST"

cat >"$TMP/jail_probe.py" <<'PY'
import os
import sys

ws, out_exist, out_new, out_dir = sys.argv[1:5]


def attempt(label, fn):
    try:
        fn()
        print(label, "ALLOWED", flush=True)
    except OSError as e:
        print(label, "ERR", e.errno, flush=True)


p = os.path.join(ws, "in.txt")
with open(p, "w") as f:
    f.write("inside-data")
print("WRITE_WS", open(p).read(), flush=True)
with open(p, "r+") as f:
    f.truncate(4)
print("TRUNCATE_WS", open(p).read(), flush=True)
q = os.path.join(ws, "renamed.txt")
os.rename(p, q)
os.mkdir(os.path.join(ws, "sub"))
os.rmdir(os.path.join(ws, "sub"))
os.unlink(q)
print("OPS_WS OK", flush=True)
with open("/dev/null", "w") as f:
    f.write("x")
print("DEVNULL_OK", flush=True)
attempt("WRITE_OUT", lambda: open(out_new, "w").write("bad"))
attempt("TRUNCATE_OUT", lambda: open(out_exist, "r+").truncate(0))
attempt("REMOVE_OUT", lambda: os.unlink(out_exist))
attempt("MKDIR_OUT", lambda: os.mkdir(out_dir))
print("READ_OUT", open(out_exist).read().strip(), flush=True)
PY

run_sb t11_jail_workspace --workspace "$JAIL_WS" python3 "$TMP/jail_probe.py" \
    "$JAIL_WS" "$JAIL_OUT_EXIST" "$JAIL_OUT_NEW" "$JAIL_OUT_DIR"
check_rc t11_jail_workspace 0 "Landlock jail probe exits 0"
check_out_contains t11_jail_workspace "WRITE_WS inside-data" "write inside --workspace succeeds"
check_out_contains t11_jail_workspace "TRUNCATE_WS insi" "truncate inside --workspace succeeds"
check_out_contains t11_jail_workspace "OPS_WS OK" "rename/mkdir/rmdir/unlink inside --workspace succeed"
check_out_contains t11_jail_workspace "DEVNULL_OK" "writing /dev/null still succeeds"
check_out_match t11_jail_workspace '^WRITE_OUT ERR (13|1)$' "creating a file outside workspace is denied (EACCES/EPERM)"
check_out_match t11_jail_workspace '^TRUNCATE_OUT ERR (13|1)$' "truncating a file outside workspace is denied"
check_out_match t11_jail_workspace '^REMOVE_OUT ERR (13|1)$' "removing a file outside workspace is denied"
check_out_match t11_jail_workspace '^MKDIR_OUT ERR (13|1)$' "mkdir outside workspace is denied"
check_out_contains t11_jail_workspace "READ_OUT outside-read-ok" "reading outside workspace still works"
if [ ! -e "$JAIL_OUT_NEW" ] && [ ! -e "$JAIL_OUT_DIR" ] && grep -Fq 'outside-read-ok' "$JAIL_OUT_EXIST"; then
    pass "t11_jail_workspace: outside filesystem unchanged by denied operations"
else
    fail "t11_jail_workspace: outside filesystem unchanged by denied operations" "new=[$(ls -ld "$JAIL_OUT_NEW" "$JAIL_OUT_DIR" 2>&1 | tr '\n' '|')] existing=[$(cat "$JAIL_OUT_EXIST" 2>/dev/null || true)]"
fi
check_err_empty t11_jail_workspace "jail probe produced no stderr"

# auto without --workspace skips the write-jail (documented default)
JAIL_AUTO_OUT="$TMP/jail-auto-out.txt"
run_sb t11_auto_no_workspace /bin/sh -c 'echo auto-skip > "$1"; cat "$1"' _ "$JAIL_AUTO_OUT"
check_rc t11_auto_no_workspace 0 "auto jail without --workspace exits 0"
check_out_eq t11_auto_no_workspace 'auto-skip' "auto jail without --workspace allows writes (skipped)"
rm -f "$JAIL_AUTO_OUT"

# --fs-jail off disables the write-jail even with --workspace
JAIL_OFF_OUT="$TMP/jail-off-out.txt"
run_sb t11_fs_jail_off --workspace "$JAIL_WS" --fs-jail off /bin/sh -c 'echo fs-off-ok > "$1"; cat "$1"' _ "$JAIL_OFF_OUT"
check_rc t11_fs_jail_off 0 "--fs-jail off exits 0"
check_out_eq t11_fs_jail_off 'fs-off-ok' "--fs-jail off allows writing outside workspace"
rm -f "$JAIL_OFF_OUT"

# --fs-jail strict without --workspace enforces a read-only filesystem
cat >"$TMP/strict_probe.py" <<'PY'
import sys

p = sys.argv[1]
try:
    with open(p, "w") as f:
        f.write("bad")
    print("STRICT_WRITE ALLOWED", flush=True)
except OSError as e:
    print("STRICT_WRITE ERR", e.errno, flush=True)
print("STRICT_READ", open("/etc/hostname").read().strip(), flush=True)
PY
JAIL_STRICT_OUT="$TMP/jail-strict-out.txt"
run_sb t11_strict_no_workspace --fs-jail strict python3 "$TMP/strict_probe.py" "$JAIL_STRICT_OUT"
check_rc t11_strict_no_workspace 0 "--fs-jail strict without workspace exits 0"
check_out_match t11_strict_no_workspace '^STRICT_WRITE ERR (13|1)$' "--fs-jail strict without workspace denies writes"
check_out_match t11_strict_no_workspace '^STRICT_READ .+$' "--fs-jail strict without workspace still allows reads"
if [ ! -e "$JAIL_STRICT_OUT" ]; then
    pass "t11_strict_no_workspace: denied write created no file"
else
    fail "t11_strict_no_workspace: denied write created no file" "$JAIL_STRICT_OUT exists"
fi

run_sb t11_bad_fs_jail --fs-jail bogus /bin/true
check_rc t11_bad_fs_jail 125 "invalid --fs-jail value returns rc 125"
check_err_nonempty t11_bad_fs_jail "invalid --fs-jail value prints diagnostic on stderr"

# ===========================================================================
# 12. cgroup v2 enforcement (delegated user cgroup)
# ===========================================================================
section "12. cgroup v2 enforcement (delegated user cgroup)"

cat >"$TMP/cgroup_probe.py" <<'PY'
import os

rel = ""
for line in open("/proc/self/cgroup"):
    if line.startswith("0::"):
        rel = line.strip().split("::", 1)[1]
print("CGROUP_REL", rel, flush=True)
base = "/sys/fs/cgroup" + rel
for name in ("memory.max", "pids.max", "memory.swap.max", "memory.oom.group"):
    try:
        print(name.upper().replace(".", "_"),
              open(os.path.join(base, name)).read().strip(), flush=True)
    except OSError as e:
        print(name.upper().replace(".", "_"), "ERR", e.errno, flush=True)
try:
    print("CGROUP_PROCS",
          " ".join(open(os.path.join(base, "cgroup.procs")).read().split()),
          flush=True)
except OSError as e:
    print("CGROUP_PROCS ERR", e.errno, flush=True)
PY

# Probe whether this context can actually migrate into the delegated cgroup.
HEMERA_SANDBOX_TRACE=1 timeout -k 2 "$SB_TIMEOUT" "$SANDBOX_BIN" \
    --workspace "$JAIL_WS" /bin/sh -c true >"$TMP/t12_probe.out" 2>"$TMP/t12_probe.err"
RC=$?
LAST_ID="t12_probe"
check_rc t12_probe 0 "cgroup trace probe exits 0"
CGROUP_WORKS=0
if grep -Eq 'cgroup=/sys/fs/cgroup/.*/hemera-[0-9]+-[0-9]+' "$TMP/t12_probe.err"; then
    CGROUP_WORKS=1
else
    printf 'NOTE: active cgroup attach unavailable in this context; trace: %s\n' "$(head -n 1 "$TMP/t12_probe.err" 2>/dev/null || true)"
fi

if [ "$CGROUP_WORKS" -eq 1 ]; then
    HEMERA_SANDBOX_TRACE=1 timeout -k 2 "$SB_TIMEOUT" "$SANDBOX_BIN" \
        --workspace "$JAIL_WS" --memory-mb 64 --pids-max 32 \
        python3 "$TMP/cgroup_probe.py" >"$TMP/t12_cgroup.out" 2>"$TMP/t12_cgroup.err"
    RC=$?
    LAST_ID="t12_cgroup"
    check_rc t12_cgroup 0 "cgroup probe exits 0 under --memory-mb 64 --pids-max 32"
    check_out_match t12_cgroup '^CGROUP_REL /.*hemera-[0-9]+-[0-9]+$' "/proc/self/cgroup inside contains hemera-<pid>-<seq>"
    check_out_contains t12_cgroup "MEMORY_MAX 67108864" "memory.max matches --memory-mb 64 (67108864 bytes)"
    check_out_contains t12_cgroup "PIDS_MAX 32" "pids.max matches --pids-max 32"
    check_out_match t12_cgroup '^MEMORY_SWAP_MAX (0|ERR [0-9]+)$' "memory.swap.max is 0 or unsupported (best effort)"
    check_out_match t12_cgroup '^MEMORY_OOM_GROUP (1|ERR [0-9]+)$' "memory.oom.group is 1 or unsupported (best effort)"
    check_out_match t12_cgroup '^CGROUP_PROCS( |$)' "cgroup.procs is readable inside the sandbox"
    check_out_match t12_cgroup '^CGROUP_PROCS .*1$' "sandbox PID 1 is attached to the cgroup"

    if grep -Eq 'landlock=3( |$)' "$TMP/t12_cgroup.err"; then
        pass "t12_cgroup: trace reports landlock=3"
    else
        fail "t12_cgroup: trace reports landlock=3" "stderr: $(head -n 1 "$TMP/t12_cgroup.err" 2>/dev/null || true)"
    fi
    if grep -Eq 'cgroup=/sys/fs/cgroup/.*/hemera-[0-9]+-[0-9]+' "$TMP/t12_cgroup.err"; then
        pass "t12_cgroup: trace reports cgroup=<hemera path>"
    else
        fail "t12_cgroup: trace reports cgroup=<hemera path>" "stderr: $(head -n 1 "$TMP/t12_cgroup.err" 2>/dev/null || true)"
    fi

    CGROUP_REL="$(sed -n 's/^CGROUP_REL //p' "$TMP/t12_cgroup.out" | head -n 1 | tr -d '\r')"
    CGROUP_TRACE_PATH="$(sed -n 's/.* cgroup=\([^ ]*\).*/\1/p' "$TMP/t12_cgroup.err" | head -n 1 | tr -d '\r')"
    if [ -n "$CGROUP_REL" ] && [ ! -e "/sys/fs/cgroup$CGROUP_REL" ]; then
        pass "t12_cgroup: cgroup directory removed after exit"
    else
        fail "t12_cgroup: cgroup directory removed after exit" "rel=[$CGROUP_REL] path=[/sys/fs/cgroup$CGROUP_REL]"
    fi
    if [ -n "$CGROUP_REL" ] && [ "$CGROUP_TRACE_PATH" = "/sys/fs/cgroup$CGROUP_REL" ]; then
        pass "t12_cgroup: trace cgroup path matches /proc/self/cgroup"
    else
        fail "t12_cgroup: trace cgroup path matches /proc/self/cgroup" "trace=[$CGROUP_TRACE_PATH] rel=[$CGROUP_REL]"
    fi

    # Allocation beyond the 64 MiB limit must fail (RLIMIT_AS and/or cgroup OOM).
    run_sb t12_cgroup_memory --workspace "$JAIL_WS" --memory-mb 64 \
        python3 -c 'x=bytearray(300*1024*1024); print("ALLOCATED")'
    check_rc_nonzero t12_cgroup_memory "300MB allocation under --memory-mb 64 fails or is killed"
    check_out_not_contains t12_cgroup_memory "ALLOCATED" "300MB allocation does not complete"
    if grep -Fq 'MemoryError' "$TMP/t12_cgroup_memory.out" "$TMP/t12_cgroup_memory.err" \
       || [ "$RC" -eq 137 ] || [ "$RC" -eq 134 ]; then
        pass "t12_cgroup_memory: failure is MemoryError (RLIMIT_AS/cgroup) or OOM kill"
    else
        fail "t12_cgroup_memory: failure is MemoryError (RLIMIT_AS/cgroup) or OOM kill" "rc=$RC"
        dump_run t12_cgroup_memory
    fi
else
    printf 'NOTE: skipping active cgroup assertions (no usable delegated cgroup migration in this context)\n'
fi

# --no-cgroup opt-out: sandbox must still work and stay out of hemera- cgroups.
HEMERA_SANDBOX_TRACE=1 timeout -k 2 "$SB_TIMEOUT" "$SANDBOX_BIN" \
    --workspace "$JAIL_WS" --no-cgroup python3 "$TMP/cgroup_probe.py" \
    >"$TMP/t12_no_cgroup.out" 2>"$TMP/t12_no_cgroup.err"
RC=$?
LAST_ID="t12_no_cgroup"
check_rc t12_no_cgroup 0 "--no-cgroup invocation exits 0"
check_out_not_match t12_no_cgroup '^CGROUP_REL /.*hemera-' "--no-cgroup process is not placed in a hemera- cgroup"
if grep -Eq 'cgroup=off( |$)' "$TMP/t12_no_cgroup.err"; then
    pass "t12_no_cgroup: trace reports cgroup=off"
else
    fail "t12_no_cgroup: trace reports cgroup=off" "stderr: $(head -n 1 "$TMP/t12_no_cgroup.err" 2>/dev/null || true)"
fi
if grep -Eq 'landlock=3( |$)' "$TMP/t12_no_cgroup.err"; then
    pass "t12_no_cgroup: Landlock remains active (landlock=3)"
else
    fail "t12_no_cgroup: Landlock remains active (landlock=3)" "stderr: $(head -n 1 "$TMP/t12_no_cgroup.err" 2>/dev/null || true)"
fi

# ===========================================================================
# Summary
# ===========================================================================
TOTAL_COUNT=$((PASS_COUNT + FAIL_COUNT))
printf '\n============================================================\n'
printf 'SUMMARY: total=%d passed=%d failed=%d\n' "$TOTAL_COUNT" "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    printf 'FAILED CHECKS:\n'
    for name in "${FAILED_NAMES[@]}"; do
        printf '  - %s\n' "$name"
    done
fi
printf '============================================================\n'

if [ "$FAIL_COUNT" -eq 0 ]; then
    exit 0
fi
exit 1

#!/usr/bin/env bash
# =============================================================================
# Project Hemera - idempotent WSL build script
#
# Builds:
#   1. ./hemera        - Blood binary (blood build, package.blood)
#   2. bin/hemesandbox - C sandbox launcher (blood-cc, see c/README.md)
#
# Usage (from anywhere):
#   wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/scripts/build.sh
#
# Environment overrides:
#   HEMERA_REPO   repository root (default: parent of this script's directory)
#   BLOOD_HOME    Blood toolchain dir (default: $HOME/blood)
#   BLOOD_BIN_DIR dir containing blood-cc (default: $HOME/bin)
# =============================================================================
set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HEMERA_REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}"
BLOOD_HOME="${BLOOD_HOME:-$HOME/blood}"
BLOOD_BIN_DIR="${BLOOD_BIN_DIR:-$HOME/bin}"

export PATH="$BLOOD_HOME:$BLOOD_BIN_DIR:$PATH"
export BLOOD_CC="${BLOOD_CC:-$BLOOD_BIN_DIR/blood-cc}"

echo "== Hemera build =="
echo "repo:      $REPO"

echo "blood:     $(command -v blood || echo MISSING)"
echo "blood-cc:  ${BLOOD_CC}"

if ! command -v blood >/dev/null 2>&1; then
    echo "FATAL: 'blood' not found on PATH (looked in $BLOOD_HOME)" >&2
    exit 1
fi
if [ ! -x "$BLOOD_CC" ]; then
    echo "FATAL: blood-cc not executable: $BLOOD_CC" >&2
    exit 1
fi

cd "$REPO"

echo
echo "-- 1/2 blood build (hemera) --"
blood build

echo
echo "-- 2/2 C sandbox build (bin/hemesandbox) --"
mkdir -p "$REPO/bin"
"$BLOOD_CC" -O2 -Wall -Wextra -Werror \
    -o "$REPO/bin/hemesandbox" \
    "$REPO/c/hemesandbox.c" \
    "$REPO/c/sandbox_ns.c" \
    "$REPO/c/sandbox_policy.c" \
    "$REPO/c/sandbox_fs.c" \
    "$REPO/c/sandbox_cgroup.c"

echo
echo "-- 3/3 C warm-pool shim build (bin/hemepool) --"
"$BLOOD_CC" -O2 -Wall -Wextra -Werror \
    -o "$REPO/bin/hemepool" \
    "$REPO/c/hemepool.c"

echo
echo "-- verify --"
for f in "$REPO/hemera" "$REPO/bin/hemesandbox" "$REPO/bin/hemepool"; do
    if [ ! -x "$f" ]; then
        echo "FATAL: expected executable missing after build: $f" >&2
        exit 1
    fi
    printf 'ok: %s (%s bytes)\n' "$f" "$(stat -c %s "$f")"
done

"$REPO/hemera" version
"$REPO/bin/hemesandbox" --no-sandbox /bin/sh -c 'echo "sandbox smoke: ok"' >/dev/null 2>&1 \
    && echo "ok: hemesandbox --no-sandbox smoke" \
    || { echo "FATAL: hemesandbox smoke failed" >&2; exit 1; }

echo "== build complete =="

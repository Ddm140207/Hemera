#!/usr/bin/env bash
# Hemera - macOS (arm64/x86-64) build script.
#
# Requirements: macOS 15+ on Apple Silicon (or Intel with Blood 0.0.27 x64 support),
# Xcode Command Line Tools (Clang 16+), Blood 0.0.27 installed (https://blood-lang.org).
#
# Usage: bash scripts/build_macos.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

if ! command -v blood >/dev/null 2>&1; then
    echo "FATAL: blood not found on PATH. Install Blood 0.0.27 (see https://blood-lang.org)." >&2
    exit 1
fi
if ! command -v clang >/dev/null 2>&1; then
    echo "FATAL: clang not found. Install Xcode Command Line Tools: xcode-select --install" >&2
    exit 1
fi

echo "== Hemera macOS build =="
blood build
echo "ok: $(pwd)/hemera ($(stat -f%z ./hemera) bytes)"
./hemera version

# No Linux hemesandbox is built on macOS: the prototype runs process adapters
# in compatibility mode as plain child processes (no kernel sandbox).
echo "note: macOS runs process adapters in compatibility mode (no kernel sandbox)."
echo "== build complete =="

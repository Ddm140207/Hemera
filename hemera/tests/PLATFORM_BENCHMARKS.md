# Hemera - Cross-platform compatibility and benchmarks (final optimized build)

Date: 2026-12-30 (after 100k-event optimization round). Host: Intel Core Ultra 7 155U, 14 logical CPUs, Windows 11 Pro; Linux = WSL2 Ubuntu 24.04 (kernel 6.6.87.2), Windows = native `hemera.exe`.
Raw data: `tests/bench-results-linux.json`, `tests/bench-results-windows.json` (`scripts/bench_portable.py`), `tests/bench-100k-linux.json` (`scripts/bench_100k.py`), `tests/bench-compare-linux.json` (`scripts/bench_compare.py`). Full comparisons: `tests/COMPARISON.md`, `tests/BENCHMARK_100K.md`.

## Platform support

| Platform | Daemon transport | Process adapter execution | Kernel sandbox | Status |
| --- | --- | --- | --- | --- |
| **Linux x86-64** | Unix socket `<root>/hemerad.sock`, mode `0600`, peer-UID check | `bin/hemesandbox` via `/proc/self/exe` lookup | User/mount/PID/net/UTS/IPC namespaces, uid/gid maps, rlimits, caps drop, `no_new_privs`, seccomp-bpf allowlist with `prctl` filter, die-with-parent | Built + tested: **integration 149/149, crash 117/117, bench 49/49, sandbox 88/88, adapter 17/17, Blood tests 26/26, 100k scenarios all correct** |
| **Windows x86-64** | Loopback TCP `127.0.0.1:<ephemeral>`, `port:token` in `<root>/hemerad.addr`, token checked on every RPC (`E_AUTH`) | Plain child process (`std.sys.spawn_stdin`, cwd = workspace) - **compatibility mode** | None (no Job Objects/restricted token) | Built with Blood 0.0.27 Windows + LLVM 18.1.8 + MSVC; **27/27 checks pass** (`scripts/test_windows.ps1`); 1,058,304 B |
| **macOS arm64** | Unix socket (same POSIX branch as Linux; peer UID via `getpeereid`) | Plain child process - **compatibility mode** | None | `macos-arm64` LLVM IR emitted (46 shards); `scripts/build_macos.sh` + `scripts/test_macos.sh`; **not executed on macOS hardware here** |

## Benchmark: Linux (WSL2) vs Windows (native) - portable harness, final build

Fresh root, one daemon; 300 sequential actor creates; 200 durable events sent one-by-one to a `builtin:notes` actor followed by one `run` (repeated for wall timing); 20 rounds of 5 events; 10 cold Python adapter invocations; daemon RSS from OS.

| Metric | Linux (WSL2) | Windows (native) |
| --- | ---: | ---: |
| Hemera binary | 1,059,232 B | 1,058,304 B |
| CLI `version` round-trip p50 / p95 | 6.80 / 10.96 ms | 7.82 / 8.47 ms |
| Create 300 actors total / avg / rate | 1,723 ms / 5.74 ms / 174.1 per s | 4,845 ms / 16.15 ms / 61.9 per s |
| Notes batch: send 200 events (durable fdatasync each) | 1,250 ms (160/s) | 3,919 ms (51/s) |
| Notes batch: one `run` of 200 events (wall) | **5.9 ms -> 33,641 events/s** | **18.1 ms -> 11,055 events/s** |
| Notes batch `run`: daemon wake / checkpoint | 19 us / 1,263 us | 29 us / 1,368 us |
| 20 rounds x 5 events: wake p50 / p95 | **0.010 / 0.011 ms** | **0.0295 / 0.0535 ms** |
| 20 rounds x 5 events: checkpoint p50 / p95 | **1.066 / 1.888 ms** | **1.605 / 2.551 ms** |
| Python adapter (cold process cell) wake p50 / p95 | 35.8 / 39.9 ms | 82.2 / 138.1 ms |
| Python adapter checkpoint p50 | 1.56 ms | 15.62 ms |
| Daemon RSS after benchmark | 2,688 KiB | 6,316 KiB (working set) |

## 100,000-event stress results (Linux/WSL2, `scripts/bench_100k.py`)

| Scenario | Bulk send | One `run` | Verification |
| --- | ---: | ---: | --- |
| counter 100k `inc` | 47.0 ms (2.13M ev/s) | **28.1 ms (3.56M ev/s)** | count=100000; rerun 2.8 ms -> 0; +1 event -> 100005; data dir 2.2 KB after compaction |
| notes 100k `add` (state 1.4 MB) | 69.3 ms (1.44M ev/s) | **46.0 ms (2.18M ev/s)** | 100,000 unique notes in order; list verify 33.4 ms; rerun 9.2 ms -> 0; inspect 11.1 ms; data dir 4.6 MB |
| counter 100k + `kill -9` before run | 47.8 ms | 35.6 ms after restart | count=100000 exactly once |
| notes 100k + `kill -9` 12 ms into run | — | replay 100k + list | 100,000 unique notes, rerun 0 |

Single-event vs baselines (Linux, `scripts/bench_compare.py`, latest): Hemera wake **6 us**, checkpoint **1.467 ms**, batch **0.070 ms/event (14,203 ev/s)**; Python resident SQLite WAL+FULL **1.000 ms/event**, Python fsync JSON **2.037 ms**, Python spawn-per-event **22.07 ms**, Docker `alpine true` **393 ms**. Hemera batch is ~14x faster than SQLite WAL+FULL, ~29x than Python fsync JSON, ~313x than spawn-per-event, ~5,600x than container-per-event. Single-event durable checkpoint (~1.47 ms) is roughly 1.5x one raw SQLite commit (~1.0 ms) while wake is 6 us.

### Reading the numbers honestly

- **Durability model:** events are fsynced in `mailbox.log` before `run` (bulk send: one fdatasync per batch); a run applies events and commits one synced final record to `journal.log` (fdatasync) plus a fast atomic `meta.json` snapshot; large mailboxes are truncated after the committed run (safe by sequence) and large journal lines are compacted. A `kill -9` mid-run rolls back the whole run; events replay from the durable mailbox, final state exactly-once for deterministic built-ins.
- **Optimization effect:** Linux notes batch 476 ms (original) -> 22 ms (journal/group commit) -> **5.9 ms** (batch apply + single commit + compaction); Windows batch 1,049 ms -> 281 ms -> **18.1 ms**. Wake p50 Linux 2.40 ms -> 0.152 ms -> **0.010 ms**; checkpoint p50 4.46 ms -> 1.345 ms -> **1.066 ms**.
- **Isolation trade-off:** Windows/macOS process adapters run as plain child processes with NO kernel sandbox (compatibility mode, stated by `doctor`). Linux keeps the process-class sandbox (no cgroups, no filesystem jail).
- **macOS** is not benchmarked here (no macOS host). `scripts/bench_portable.py` and `scripts/bench_100k.py` are stdlib Python and runnable on macOS; the Unix transport/peer-UID branch is the same code path exercised on Linux.
- All numbers are directional single-machine shared-host measurements, not published benchmark claims.

---

## Final isolation build update (Landlock + cgroups on Linux, Job Object on Windows)

| Metric | Linux (WSL2) | Windows (native, `hemesandbox.exe` Job Object) |
| --- | ---: | ---: |
| Binaries | `hemera` 1,067,424 B; `bin/hemesandbox` 40,416 B | `hemera.exe` 1,063,936 B; `bin/hemesandbox.exe` 147,968 B |
| Create 300 actors avg | 5.39 ms/actor | 14.61 ms/actor |
| Notes batch: one run of 200 events (wall) | **4.6 ms -> 43,803 ev/s** | **19.8 ms -> 10,123 ev/s** |
| Wake p50 / checkpoint p50 (20 rounds x 5 events) | **10 us / 1.09 ms** | **25.5 us / 1.54 ms** |
| Cold Python adapter wake p50 | **68.5 ms** (Landlock + seccomp + cgroup via `systemd-run --user --scope` re-exec; ~33 ms isolation entry overhead) | **92.4 ms** (Job Object adds ~10 ms) |
| Python adapter checkpoint p50 | 17.05 ms | — |
| Daemon RSS after bench | 2,688 KiB | 6,352 KiB (working set) |

Isolation verification: `c/test_sandbox.sh` **130/130** (includes Landlock write-jail, cgroup limits/cleanup, seccomp, die-with-parent), `c/test_sandbox_win.ps1` **28/28** (Job memory/process limits, parent-death cleanup, AAP adapter end-to-end), `scripts/crash_test.sh` **117/117** (probe adapter now writes inside its workspace as the jail requires), integration 149/149, Windows 27/27, 100k scenarios all correct (counter run 31.2 ms = 3.20M ev/s, notes run 47.7 ms = 2.10M ev/s). Remaining Docker advantages: filesystem read isolation/rootfs images, networking/volumes/secrets, full cgroup controllers, VM-grade multi-tenant isolation.

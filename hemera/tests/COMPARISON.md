# Hemera vs. other approaches - measured on one machine

Date: 2026-12-30. Same physical host (Intel Core Ultra 7 155U, 14 logical CPUs, Windows 11; Linux numbers from WSL2 Ubuntu 24.04 kernel 6.6.87.2; Docker Desktop 29.10.1 Linux containers on the same host).
Raw data: `tests/bench-compare-linux.json`, `tests/bench-compare-docker-windows.json`, `tests/bench-results-linux.json`, `tests/bench-results-windows.json`. Harnesses: `scripts/bench_compare.py`, `scripts/bench_portable.py`.

**What was actually run here:** Hemera (Linux + Windows), raw native process spawn (Blood hello binary), a naive Python "process per event + fsync'd JSON" agent, a resident Python actor worker with fsync'd JSON state, a resident Python worker with SQLite WAL `synchronous=FULL`, a memory-only Python worker, and Docker container starts (alpine / python:3.12-alpine). **Not run here:** E2B, Modal, Daytona, Fly Machines, Cloudflare Sandbox, Vercel Sandbox, Rivet, Temporal, Restate, Google Agent Substrate - those need accounts, clusters or heavy installs; only their published/third-party numbers are cited and labelled as such.

## 0. What changed after the first comparison (optimization round)

The first comparison showed Hemera's durable per-event commit at ~2.26 ms/event - slower than a resident Python worker on SQLite WAL (`synchronous=FULL`, ~0.91 ms/event). The store and runtime were then optimized:

1. **Append-only commit journal instead of full-file rewrites.** `meta.json` is now only a snapshot; each commit appends one JSON line to `journal.log` with `O_APPEND` + fdatasync (`SyncMode.Ordered`), and the loader replays lines newer than the snapshot (`commit_seq`).
2. **Write-ahead mailbox log.** Events are appended as one line to `mailbox.log` with fdatasync instead of rewriting `mailbox.json` and `meta.json` on every send.
3. **Group commit per run.** Events are already durable in `mailbox.log` before `run`; intermediate per-event journal appends are written without syncing, and a single synced commit (plus a fast atomic non-fsync `meta.json` snapshot) at quiesce flushes the whole run. Crash mid-run replays from the durable mailbox; verified: `kill -9` at 382/800 events left 418 pending, replay produced exactly 800 unique notes and a second run processed 0.
4. **No separate durable RUNNING record**; startup recovery still converts a persisted RUNNING from a mid-run crash to SUSPENDED.

## 1. Measured results - final optimized build (Linux/WSL2 unless noted)

| Approach | What it is | Latency per event / wake (p50 / p95) | Isolation | Idle / process memory | Notes |
| --- | --- | --- | --- | --- | --- |
| **Hemera batch (50-200 events, one run)** | durable mailbox + group-committed journal + snapshot | **0.109-0.132 ms/event** (**7,583-9,190 events/s**) | process cell for adapters; builtins in-daemon | daemon 2,688-4,096 KiB with 1,000+ idle actors; 0 per suspended actor | **7-8.5x faster per event than Python SQLite WAL+FULL**, ~15-17x faster than Python fsync'd JSON, ~150-180x faster than spawn-Python-per-event |
| **Hemera single event (daemon-reported)** | send + restore + event commit + final synced checkpoint + snapshot | **wake 0.093 / 0.156 ms** + **checkpoint 1.111 / 1.852 ms** | same | same | single-event full cycle ~1.2 ms (durable fdatasync at quiesce); wake itself 10x faster than SQLite's commit latency |
| **Hemera single event (CLI wall, send+run)** | two CLI invocations + RPC + above | 7.11 ms p50 | same | same | includes 2x CLI process start |
| **Hemera durable send (batch CLI)** | one CLI invocation per durable enqueue | 3.08 ms/event p50 (batch avg) | same | same | CLI process startup dominates; daemon-side append is sub-ms |
| **Hemera Python process adapter (cold cell, Linux)** | fresh Python adapter in Linux sandbox per activation | **wake 31.8 / 33.2 ms**, checkpoint 3-4 ms | Linux namespaces + rlimits + seccomp; compat mode elsewhere | 0 when suspended | 17/17 adapter protocol tests |
| **Hemera Python adapter (Windows native)** | same adapter, compatibility mode | **wake 79.4 ms p50** (portable bench), checkpoint ~2.7 ms | none (compat mode) | daemon 8,124 KiB (Windows working set) | `bench-results-windows.json` |
| Raw native process spawn | Blood hello binary, fork+exec+exit | **0.308 / 0.744 ms** | none | 1.4 MB peak (probe) | absolute floor for any process-based cell |
| Python "process per event" + fsync JSON | New Python process per event, loads/writes state durably | **19.6 / 22.7 ms** | none | 0 when idle | naive agent runner; **Hemera batch is ~150-180x faster per event** |
| Resident Python worker, fsync'd JSON per event | One long-lived process, durable atomic write per event | **1.84 / 2.62 ms** | none (in-process) | 13,056 KiB | Hemera batch ~14-17x faster; Hemera single cycle ~1.2 ms vs 1.84 ms |
| Resident Python worker, SQLite WAL + `synchronous=FULL` per event | One long-lived process, one committed INSERT per event | **0.928 / 1.325 ms** | none (in-process) | 13,568 KiB | fastest Python baseline; **Hemera batch 7-8.5x faster**; single-event full cycle is comparable (~1.2 ms vs 0.93 ms) while Hemera also has wake/queue/lifecycle/process isolation |
| Resident Python worker, memory only | In-process IPC floor, no persistence | **0.0347 / 0.044 ms** | none | 13,184 KiB | protocol floor only; loses state on crash |
| Docker `alpine:3.20 true` (Windows host, `--network none`) | Container per event, warm image | **393 / 591 ms** | container (namespaces + cgroups) | container memory | ~3,000-3,600x slower per event than Hemera batch |
| Docker `python:3.12-alpine python -c print` (Windows host) | Python in a fresh container | **479 / 576 ms** | container | — | Hemera's sandboxed Python cell (31.8 ms) is **~15x faster** |

Cross-platform portable harness (same host, 300 sequential creates, 200-event notes batch, 20 rounds, 10 Python adapter invocations):

| Metric | Linux WSL2 | Windows native |
| --- | ---: | ---: |
| Binary size | 1,042,848 B | 1,044,992 B |
| Create 300 actors (sequential CLI) | 6.81 ms/actor | 13.32 ms/actor |
| Notes batch: one run of 200 events (wall) | **22.0 ms -> 9,083 events/s** | **281.4 ms -> 711 events/s** |
| 20 rounds x 5 events: wake p50 | **0.152 ms** | **1.099 ms** |
| 20 rounds x 5 events: checkpoint p50 | **1.345 ms** | **2.725 ms** |
| Cold Python adapter wake p50 | 37.6 ms | 79.4 ms |
| Daemon RSS after bench (~300+ idle actors) | 4,096 KiB | 8,124 KiB (working set) |

## 2. How good is it now?

**Hemera wins on the dimensions it targets (measured):**
1. **Durable throughput per event:** ~0.11-0.13 ms/event (7.6k-9.2k events/s) - **7-8.5x faster than a resident Python worker committing every event to SQLite WAL+FULL**, ~15-17x faster than Python fsync'd JSON, ~150-180x faster than spawning a Python process per event, ~3,000x faster than a Docker container per event. This is with real durability: msync'd mailbox + fdatasync'd group-commit journal + crash-tested recovery.
2. **Wake latency:** 93-152 us (Linux) / 1.1 ms (Windows) for built-in actors - **~10x faster than one SQLite commit**; single-event full cycle ~1.2 ms including a durable fdatasync checkpoint, comparable to SQLite's single commit but with actor lifecycle, queue, dedupe, workspace and process isolation.
3. **Footprint:** one ~1.0 MB native binary, daemon **~2.7-4 MiB RSS with 1,000+ idle actors** (Linux), **zero process per suspended actor**, ~4x smaller than one idle Python worker (~13 MiB).
4. **Polyglot cold start:** sandboxed Python adapter in **~32 ms** (Linux) vs **~479 ms** Python-in-Docker (~15x faster) and well below published ~0.5-3.3 s resumes of hosted microVM sandboxes (E2B ~0.66 s, Modal snapshot ~2.3 s, Vercel ~3.3 s, Agent Substrate <0.5 s - vendor/third-party claims, not measured here).
5. **Crash consistency:** queued events survive `kill -9`; mid-run crash replays uncommitted events with exactly-once state (382/800 killed -> 418 replayed -> 800 unique, second run 0); adapter state restored in fresh process; 117 crash checks Linux + 27 Windows checks.

**Where it still trails alternatives (honest):**
1. **Single-event commit floor:** SQLite WAL in a resident Python worker commits one event in ~0.93 ms; Hemera's first durable fdatasync checkpoint for a single event takes ~1.11 ms (plus 0.09 ms wake) - roughly comparable (Hemera ~20-30% slower single-event end-to-end), because each run pays a final fdatasync + snapshot; batching/group commit is where Hemera wins decisively. A persistent pre-opened journal or direct SQLite backend could close the single-event gap.
2. **Pure in-memory IPC floor:** Python resident memory-only round-trip is 0.035 ms - 3x faster than Hemera's wake (0.093 ms) and ~3x faster than Hemera batch per event (0.11 ms), but it has no persistence, no crash recovery, no process isolation and costs 13 MiB per worker.
3. **Isolation:** Linux `hemesandbox` is a *process-class* boundary (user/mount/PID/net/UTS/IPC namespaces, uid/gid maps, rlimits, capability drop, `no_new_privs`, seccomp-bpf allowlist + `prctl` filter; no cgroups, no filesystem jail - workspace is `chdir`, shared kernel, not hardened for hostile multi-tenancy). Docker has cgroups/FS isolation Hemera lacks; gVisor/microVM (Agent Substrate, E2B, Fly) is far stronger. **Windows/macOS run process adapters as plain child processes with NO sandbox** - the weakest point of compatibility mode.
4. **F2/F3 (full memory snapshot):** no heap/socket/fd snapshot; Python adapter re-executes and restores from checkpoint state. Hosted/VM runtimes win for browser/REPL/live native process state.
5. **Scale & ecosystem:** single-node, sequential daemon (one request per connection at a time), no warm pool, no scheduler, no timers/effects/outbox/multi-node/TLS; Temporal/Restate/DBOS/Rivet have workflow semantics and mature SDKs; Agent Substrate is a Kubernetes-scale control plane (published targets: <500 ms resume, 10x-30x oversubscription, CNCF, gVisor/microVM).
6. **Windows throughput:** 711 events/s batch (~1.1 ms wake, 2.7 ms checkpoint) - ~13x slower than Linux batch on NTFS due to fsync/process costs; still 8-10x faster than Python-in-Docker per event and improves over the pre-optimization 191 events/s by 3.7x.

## 3. Positioning in one paragraph

Hemera is **not** a better sandbox than E2B/Fly/Agent Substrate, **not** a better workflow engine than Temporal/Restate, and **not** hardened multi-tenancy. It is a **very small, fast, portable F0/F1 actor kernel**: ~1 MB binary, ~2.7-4 MiB daemon, **0.09-0.15 ms wake**, **~0.11-0.13 ms/event durable batched throughput (~7.6k-9.2k events/s)** - faster than every Python baseline including SQLite WAL+FULL by 7-8.5x and faster than one Python SQLite commit by ~10x on wake - with crash-safe queue/group-commit recovery, zero idle compute per suspended actor, and identical semantics on Linux, Windows and a macOS-ready code path. For single isolated events it is roughly on par with a raw SQLite commit (~1.2 ms vs ~0.93 ms) while adding actor lifecycle, queueing and isolation; for hostile multi-tenant or full-memory-state workloads, use Agent Substrate / E2B / Fly / gVisor-class backends.

### Comparison caveats
- All local numbers are directional, single-machine, shared-host measurements (WSL2/Linux and native Windows); p50/p95 from 10-50 samples. Not a publishable benchmark report.
- Docker numbers were measured from the Windows host (Docker Desktop WSL2 backend, warm `alpine:3.20` / `python:3.12-alpine` images); the Docker CLI was not integrated into the WSL distro.
- Hosted-sandbox / Agent Substrate / Temporal / Rivet numbers are **not** head-to-head: they come from vendor or third-party publications cited in `docs/01`-`02` and `docs/12`, and conditions differ.
- The native spawn baseline used the previously built Blood hello binary (`/home/diego/bench1/bench1`).

---

## 4. Update after the 100,000-event stress test (final build)

The 100k test (`tests/BENCHMARK_100K.md`, `tests/bench-100k-linux.json`) added bulk ingest (`actor send-batch`), O(N) batch application for built-in actors, one synced commit per run, sequence-counter fast paths, reply capping and large-mailbox/journal compaction. Final numbers on the same machine (`scripts/bench_compare.py` latest run in `tests/bench-compare-linux.json`; baselines re-measured in the same run):

| Metric (Linux WSL2) | Hemera final | Python SQLite WAL+FULL | Python fsync JSON | Python spawn/event | Docker alpine true |
| --- | ---: | ---: | ---: | ---: | ---: |
| Batch durable per event | **0.070 ms/event (14,203 ev/s)** | 1.000 ms/event | 2.037 ms/event | 22.07 ms/event | 393 ms |
| Batch 200 events wall (`bench_portable`) | **5.9 ms (33,641 ev/s)** | ~200 ms | ~407 ms | ~4.4 s | ~79 s |
| Single-event wake p50 | **0.006 ms (6 us)** | n/a (commit is the only phase) | n/a | n/a | n/a |
| Single-event durable checkpoint p50 | **1.467 ms** (total ~1.47 ms) | 1.000 ms single commit | 2.037 ms | 22.07 ms | 393 ms |
| 100k events sent in bulk | **47-69 ms (1.4-2.1M ev/s)** | — | — | — | — |
| 100k events processed in one run | **28 ms counter / 46 ms notes (2.2-3.6M ev/s)** | — | — | ~37 min at 22 ms/event | ~11 h at 393 ms/event |
| Cold Python sandboxed adapter wake | 35.8 ms | — | — | — | 479 ms (Python in Docker) |
| Idle memory | daemon 2.6-4.1 MiB for 1,000+ idle actors | 13.7 MiB per worker | 12.8 MiB per worker | 0 idle | container memory |

Ratios for the final build: Hemera batch is **~14x faster per event than SQLite WAL+FULL**, **~29x faster than Python fsync JSON**, **~313x faster than spawn-Python-per-event** and **~5,600x faster than a Docker container per event**. Single-event durable checkpoint (~1.47 ms) is now roughly 1.5x one raw SQLite commit (~1.0 ms) while wake is 6 us; batched throughput is the decisive win. Cross-platform latest (`bench-results-linux/windows.json`): Linux 33,641 ev/s batch, wake p50 10 us, checkpoint p50 1.066 ms; Windows native 11,055 ev/s batch, wake p50 29.5 us, checkpoint p50 1.605 ms.

The earlier tables in sections 1-3 describe the pre-100k build and are kept for history; the numbers in this section are authoritative for the final binary.

---

## 5. Isolation parity round (final build) - what was missing vs Docker and what changed

Before this round Hemera beat Docker on latency/throughput/footprint/actor-state but **lost to Docker on isolation features**:

| Capability | Docker (Linux) | Hemera before | Hemera now (final) |
| --- | --- | --- | --- |
| Namespaces (PID/mount/net/UTS/IPC/user) | yes (user optional) | yes (user+all) | yes |
| seccomp syscall filter | default profile | allowlist + `prctl` arg filter | same |
| Memory / PID limits | cgroups v2 | only `RLIMIT_AS`/`RLIMIT_NPROC` | **cgroup v2 `memory.max`, `memory.swap.max=0`, `memory.oom.group=1`, `pids.max`** (when a delegated user cgroup is available; auto-reexec via `systemd-run --user --scope` from `/init.scope`) |
| Filesystem write confinement | overlay rootfs + mounts | none (host-wide same uid) | **Landlock ABI 3 write-jail: writes/creates/removes/truncates only in the actor workspace (+ `/dev/null`), reads still allowed host-wide** |
| Kill-on-parent-death / orphan cleanup | daemon/containerd kills container | PDEATHSIG cascade | same + **Windows Job Object `KILL_ON_JOB_CLOSE` + parent watchdog** |
| Windows limits/cleanup | Docker Desktop Linux VM | plain child process, no limits | **`hemesandbox.exe`: Job Object process/job memory limits, active-process limit, CPU time, kill-on-close, parent watchdog** |
| Filesystem read isolation / image rootfs | yes (container image, mount ns) | no | **still no** (writes jailed, reads host-wide same uid; no image rootfs) |
| CPU/IO controllers, networking bridge/DNS, image build/pull, volumes, secrets | full Docker feature set | none | **still missing** (no CPU cgroup flag, no net bridge, no image ecosystem) |
| Actor state persistence, suspend/resume without process, crash replay, 100k batch | not native (needs CRIU/volumes/app work) | yes | yes |

### Measured cost of the new isolation and final numbers (same machine)

Linux portable harness (`tests/bench-results-linux.json`, `bench-compare-linux.json` latest):
- Built-in actor batch: **4.6 ms for 200 events -> 43,803 events/s**; wake p50 **10 us**; checkpoint p50 **1.09 ms**; `bench_compare` single wake **5 us**, checkpoint **1.126 ms**, batch **0.066 ms/event (15,152 ev/s)**.
- Cold Python process adapter with **Landlock + seccomp + cgroup active: 68.5 ms p50** (was 35.8 ms without them; +~33 ms is the `systemd-run --user --scope` re-exec needed to enter the delegated cgroup from `/init.scope`). Still **~7x faster than Python-in-Docker (479 ms)**. Running the daemon itself inside a user scope (`systemd-run --user --scope hemera daemon ...`) removes the per-cell re-exec; the daemon-started adapter was verified inside `hemera-*` cgroup with `OUTSIDE_WRITE ERR 13` / `INSIDE_WRITE OK`.
- Daemon RSS with 1,000+ idle actors: 2.6 MiB.
- Windows native with Job Object helper (`hemesandbox.exe` 147,968 B): batch **19.8 ms for 200 events -> 10,123 ev/s**, wake **25.5 us**, checkpoint **1.54 ms**, cold Python adapter **92.4 ms p50** (Job Object setup adds ~10 ms), daemon RSS 6.4 MiB.
- 100k test after isolation changes: counter send 61.5 ms / run **31.2 ms (3.20M ev/s)**, notes send 96.4 ms / run **47.7 ms (2.10M ev/s)**, crash variants correct; all 3 scenarios `correct=true`.

### Verdict after this round

- **Vs Docker as a runtime for stateful, mostly-idle agents:** Hemera wins clearly on latency (100-4000x on wake/batch), footprint (one ~1 MiB binary, 0 per idle actor), and native persistent actor state/crash replay; it is now roughly at feature parity on the classic process-isolation checklist (namespaces + seccomp + cgroups memory/pids + filesystem write confinement) but **still weaker on filesystem read isolation, container images, networking, full cgroup controllers and multi-tenant hardening**. Docker remains the better choice when you need arbitrary OCI images, full rootfs isolation, bridge networking or VM-grade untrusted multi-tenancy (and gVisor/microVM/Agent Substrate/E2B remain stronger still for hostile multi-tenant).
- **Isolation honesty:** Linux cell = process-class boundary (stronger now with Landlock write-jail + cgroup limits; still shared kernel, reads host-wide, no cgroup namespace). Windows = Job Object limits/cleanup (no filesystem jail, no restricted token/AppContainer). macOS = compatibility mode (no sandbox).

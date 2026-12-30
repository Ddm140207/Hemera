# Hemera - Full 10,000-event benchmark (Linux + Windows) and remaining runtime gaps

Date: 2026-12-30 (final build with Landlock + cgroups on Linux and Job Object helper on Windows).
Host: Intel Core Ultra 7 155U, 14 logical CPUs, Windows 11; Linux = WSL2 Ubuntu 24.04 (kernel 6.6.87.2), Windows = native `hemera.exe`.
Harness: `scripts/bench_10k.py` (stdlib-only, runs on Linux, macOS, Windows). Raw data: `tests/bench-10k-linux.json`, `tests/bench-10k-windows.json`.
Binaries: `hemera` 1,067,424 B + `bin/hemesandbox` 40,416 B (Linux); `hemera.exe` 1,063,936 B + `bin/hemesandbox.exe` 147,968 B (Windows).

All scenarios use **10,000 events** each on fresh data roots. Every scenario reports `correct: true` on both platforms.

## Results - Linux (WSL2)

| Scenario | Bulk send / enqueue | One run (10k events) | Wake / checkpoint | Verification & notes |
| --- | ---: | ---: | ---: | --- |
| **counter_10k** (builtin) | 14.7 ms (680,456 ev/s) | **12.8 ms (779,192 ev/s)** | 257 us / 6.74 ms | `{"count":10000}`; rerun 3.73 ms -> 0; inspect 3.75 ms; +1 event -> 10005; data dir 2,145 B (mailbox 89 B, journal 1,351 B, meta 675 B); RSS 6,016 KiB |
| **notes_10k** (builtin, 140 KB state) | 21.3 ms (469,757 ev/s) | **11.7 ms (851,466 ev/s)** | 606 us / 4.71 ms | 10,000 unique notes in order; list verify 9.16 ms; state 140,011 B; rerun 4.63 ms -> 0; inspect 3.96 ms; data dir 622 KB (journal 321 KB, meta 161 KB, workspace 140 KB); RSS 6,400 KiB |
| **counter_10k_crash** (`kill -9` before run) | 13.8 ms | 12.6 ms after restart | 262 us / 4.75 ms | `{"count":10000}` exactly once; rerun 0 |
| **adapter_10k** (Python process adapter via hemesandbox: Landlock + seccomp + cgroup) | 15.8 ms (632,976 ev/s) | **987 ms (10,130 ev/s)** | **70.1 ms** wake / 4.48 ms checkpoint | 10k mixed inc/put/get; reply `{"count":7500,"value":null}`; rerun 2.63 ms -> 0; inspect 3.08 ms; data dir 6,266 B; RSS 6,272 KiB |
| **multi_actor_10k** (100 counter actors x 100 events) | create 100 actors 588.5 ms (5.89 ms/actor); send 717.9 ms (13,930 ev/s over 100 batch RPCs) | **529.4 ms (18,890 ev/s over 100 runs)** | per-actor | All 100 actors processed 100 each; last reply `{"count":100}`; daemon RSS 2,432 KiB; data dir 961 KB |

## Results - Windows native (Job Object helper active)

| Scenario | Bulk send / enqueue | One run (10k events) | Wake / checkpoint | Verification & notes |
| --- | ---: | ---: | ---: | --- |
| **counter_10k** | 34.3 ms (291,579 ev/s) | **21.6 ms (462,982 ev/s)** | 778 us / 2.92 ms | `{"count":10000}`; rerun 8.15 ms -> 0; inspect 18.4 ms; data dir 2,175 B; RSS (working set) 6,340 KiB |
| **notes_10k** (140 KB state) | 39.7 ms (251,776 ev/s) | **23.2 ms (431,732 ev/s)** | 1,170 us / 3.43 ms | 10,000 unique notes in order; list verify 17.9 ms; rerun 9.26 ms -> 0; inspect 11.1 ms; data dir 622 KB; RSS 7,048 KiB |
| **counter_10k_crash** (hard kill before run) | 41.4 ms | 26.5 ms after restart | 1,083 us / 5.96 ms | `{"count":10000}` exactly once; rerun 0 |
| **adapter_10k** (Python via `hemesandbox.exe` Job Object) | 33.2 ms (300,952 ev/s) | **788 ms (12,684 ev/s)** | **70.5 ms** wake / 6.50 ms checkpoint | reply `{"count":7500,"value":null}`; rerun 7.43 ms -> 0; inspect 10.37 ms; RSS 6,860 KiB |
| **multi_actor_10k** (100 actors x 100 events) | create 1,395.9 ms (13.96 ms/actor); send 1,574.2 ms (6,352 ev/s) | **1,648.1 ms (6,067 ev/s over 100 runs)** | per-actor | All processed 100 each; daemon RSS 5,728 KiB; data dir 961 KB |

### Linux vs Windows (10k events)

| Metric | Linux | Windows | Ratio |
| --- | ---: | ---: | ---: |
| Builtin counter run throughput | 779,192 ev/s | 462,982 ev/s | 1.68x Linux |
| Builtin notes (growing state) throughput | 851,466 ev/s | 431,732 ev/s | 1.97x Linux |
| Process adapter (Python) throughput | 10,130 ev/s | 12,684 ev/s | 0.80x (Windows faster here; Linux pays `systemd-run` isolation entry ~30 ms in the 70 ms wake, Windows Job Object is cheaper) |
| Multi-actor aggregate throughput | 18,890 ev/s | 6,067 ev/s | 3.11x Linux |
| Actor creation per actor | 5.89 ms | 13.96 ms | 2.37x Linux |

## What the 10k benchmark shows is still missing / weak in the runtime

Ranked by impact (all numbers measured above):

1. **Process-adapter protocol is synchronous one-event-per-round-trip.** Builtin actors do 0.78-0.85M ev/s; the Python adapter does 10-12.7k ev/s (**65-85x slower**). Every event is written to the pipe, parsed by Python, applied, re-serialized as full canonical state, acknowledged, and parsed by Blood. There is no `deliver_batch` / pipelining in AAP and the runtime commits/acks per event even though each run now has a single durable commit. Next optimization: batch delivery to process adapters (send N events per frame or stream without per-event state echo, checkpoint once at quiesce) -> expected 5-10x on adapter throughput.
2. **No warm process-cell pool.** First Python adapter event has `wake_us` ~70 ms on both platforms (spawn + sandbox/cgroup or Job Object + Python + AAP handshake) versus ~0.26-1.2 ms for built-in actors. Cold Python cell is still 7x faster than Docker, but a warm pool or persistent adapter process would cut it to near-zero for repeated bursts.
3. **No scheduler / multi-actor batch API.** 100 actors x 100 events run at only 18.9k ev/s Linux / 6.1k ev/s Windows because the daemon is single-threaded sequential and every actor run is a separate CLI process + RPC + snapshot/fsync. Actor creation is 5.9-14.0 ms/actor (one fsync'd snapshot + one CLI process each). A daemon-side `actors run --all` / background scheduler loop, parallel CLI-free scheduling and batched actor creation would remove the per-actor CLI overhead.
4. **Checkpoint dominates a large single run.** counter_10k run = 12.8 ms of which `checkpoint_us` = 6.74 ms (53%) / Windows 21.6 ms with 2.92 ms; includes final fdatasync + `meta.json` snapshot + mailbox truncation (>256 KiB). For 10k notes checkpoint 4.7 ms (40%). Pre-opened journal fd / avoiding duplicate snapshot or mailbox truncation inline would shave substantially for medium runs; with 100k it amortizes (4 ms/28 ms).
5. **State is stored up to three times for large notes.** 140 KB state -> data dir 622 KB (journal 321 KB + meta 161 KB + workspace notes.json 140 KB). Content-addressed blobs / single state store / dedupe would cut storage and write amplification.
6. **No F2/F3 memory snapshot.** Only application state + workspace survive (F0/F1). Hosted/VM runtimes (Agent Substrate, E2B, Fly) keep heap, sockets, browsers and REPL state; Hemera replays from checkpoint/queued events.
7. **No durable timers, effect journal/outbox, dead-letter queue or workflow primitives.** Crash recovery is replay-from-mailbox (exactly-once final state for deterministic built-ins; process-adapter side effects are at-least-once). Temporal/Restate/Rivet provide deadlines, retries, exactly-once effects, timers and long-lived workflow state.
8. **Isolation is still process-class and incomplete vs Docker/VM runtimes.** Linux: Landlock write-jail (reads host-wide), cgroups memory/pids only (no CPU/IO controller flags yet, no cgroup namespace, requires delegated user cgroup/systemd-run for cgroup entry), no filesystem read jail/rootfs image, no OCI images, no bridge networking/DNS/volumes/secrets. Windows: Job Object limits + cleanup, but no filesystem jail/restricted token/AppContainer. macOS: scripts only, not executed here, no sandbox. No VM-grade multi-tenant boundary (gVisor/Cloud Hypervisor/Firecracker/Agent Substrate/E2B are stronger).
9. **No TLS/auth/OIDC or multi-node.** Local UDS/loopback only; single-node single-daemon lock; no distributed scheduling/replication/HA.
10. **No streaming for huge replies/states** (100k notes `list` returns a 1.4 MB reply in one JSON string; reply persisted capped at 64 KiB but full in memory). Large-state actors are single-threaded in-daemon JSON.

## What is already strong at 10k (and beats the baselines)

- **Built-in actor throughput:** 431k-851k ev/s one run; end-to-end 200-event batch 4.6 ms (43,803 ev/s) on Linux / 19.8 ms (10,123 ev/s) Windows; wake 10 us / 25.5 us; durable checkpoint ~1.1-1.5 ms.
- **Bulk durable ingest:** 250k-680k events/s (14-40 ms for 10k events, one fdatasync per batch).
- **Crash correctness:** kill before run -> restart -> exactly 10k processed once, 0 on rerun (both platforms).
- **Footprint:** daemon 2.4-7 MiB RSS with 100-1,000+ idle actors; 0 per suspended actor; data dirs compacted after run (counter 2.1 KB).
- **Vs Python baselines (same machine):** Hemera batch ~14-16x faster per event than SQLite WAL+FULL (~1.0 ms/event), ~29x vs Python fsync JSON, ~313x vs spawn-Python-per-event, ~5,600x vs Docker-per-event; sandboxed Python adapter ~7x faster than Python-in-Docker.

---

## Update - batch adapter protocol + `run-all` (final build)

After the first 10k run, the two biggest runtime weaknesses were fixed:

1. **AAP batch delivery** (`hello` capability probe -> `deliver_batch` frame -> single `ack_batch` with final state/reply; Python adapter canonicalizes state once per batch, not per event). Legacy adapters that ignore `hello` fall back to one-event-per-frame after a 250 ms probe timeout.
2. **Daemon-side multi-actor call** `actions.run_batch` / CLI `hemera run-all`: runs every actor with pending events in one RPC/CLI invocation (no per-actor CLI process + RPC overhead).

| 10k scenario | Linux before | **Linux final** | Windows before | **Windows final** |
| --- | ---: | ---: | ---: | ---: |
| adapter_10k run (Python process adapter) | 987 ms (10,130 ev/s) | **139.8 ms (71,516 ev/s) - 7.1x faster** | 788 ms (12,684 ev/s) | **149.7 ms (66,807 ev/s) - 5.3x faster** |
| multi_actor_10k (100 actors x 100 events) run | 529 ms (18,890 ev/s) | **132.2 ms (75,645 ev/s) - 4.0x faster** | 1,648 ms (6,067 ev/s) | **304.4 ms (32,853 ev/s) - 5.4x faster** |
| counter_10k run | 12.8 ms (779k ev/s) | **10.2 ms (978k ev/s)** | 21.6 ms (463k ev/s) | 21.4 ms (467k ev/s) |
| notes_10k run (140 KB state) | 11.7 ms (851k ev/s) | 13.1 ms (764k ev/s) | 23.2 ms (432k ev/s) | 23.4 ms (428k ev/s) |
| counter_10k_crash restart run | 12.6 ms | 12.6 ms (correct) | 26.5 ms | 22.0 ms (correct) |
| multi_actor create 100 actors | 588 ms | 617 ms | 1,396 ms | 1,291 ms |

All scenarios still `correct=true` on both platforms (`tests/bench-10k-linux.json`, `tests/bench-10k-windows.json`). Latest source files: `src/runtime.blood` (batch handshake/deliver_batch), `adapters/python_adapter.py` (hello_ack + deliver_batch), `src/daemon.blood` (`actors.run_batch`), `src/cli.blood` (`run-all`).

### Remaining gaps after this update (re-ranked)

1. **Process-adapter first-event wake ~70-116 ms** (spawn + Python + sandbox/cgroup or Job Object + AAP handshake); throughput is now 67-72k ev/s batch (still 6-13x slower than built-ins' 0.43-0.98M ev/s, but ~10-20x faster than before). No warm process pool yet.
2. **Actor creation is 5.9-14 ms each** (one fsync'd snapshot + one CLI process each); no daemon-side batch create; multi-actor send still 100 CLI batch calls (0.79-1.56 s for 10k events across 100 actors).
3. **Checkpoint dominates medium single runs** (3.9-5.5 ms of 10-13 ms Linux; 2.8-3.5 ms of 21-23 ms Windows).
4. **Large state stored up to 3x** (notes 140 KB -> 622 KB data dir); no content-addressed blobs/dedupe.
5. **No F2/F3 memory snapshots; no timers/effects/outbox/DLQ; no TLS/auth/multi-node/HA; no streaming for huge replies**.
6. **Isolation remains process-class**: Linux Landlock write-jail only (reads host-wide), cgroup memory/pids only (no CPU/IO cgroups, no cgroup namespace, requires delegated user scope), Windows Job Object without filesystem jail/AppContainer, macOS no sandbox/untested. Docker still ahead on read isolation, OCI images, networking, volumes, full cgroup controllers and VM-grade multi-tenancy.

---

## Update 2 - daemon-side batch create/send + large-state journal compaction (final)

The second multi-actor bottleneck was CLI/RPC-per-actor overhead on create and send. Two daemon-side batch methods now close it:

1. **`actors.create_batch` / `hemera actors create-batch <prefix> --count N [--adapter A]`**: creates N builtin actors in one RPC with fast atomic snapshots and a single directory fsync at the end.
2. **`actors.send_batch` / `hemera actors send-batch <file>`**: enqueues `actor<TAB>kind<TAB>payload` lines for many actors in one RPC (one durable mailbox append per actor).
3. **Large-state journal compaction** in `finish_run`: after the atomic meta snapshot is written, redundant synced journal lines are truncated for states >128 KiB, removing the duplicate state copy.

| 10k scenario | Linux final | Windows final | Note |
| --- | ---: | ---: | --- |
| multi create 100 actors | **24.1 ms** (0.24 ms/actor) | **179.6 ms** (1.8 ms/actor) | before: 588-617 ms Linux / 1,290-1,396 ms Windows |
| multi send 10k events across 100 actors | **281.1 ms** (35.6k ev/s) | **393.7 ms** (25.4k ev/s) | before: 786 ms Linux / 1,560 ms Windows; remaining cost is 100 per-actor durable fsyncs |
| multi run-all 100 actors x 100 events | **116.5 ms** (85.8k ev/s) | **334.3 ms** (29.9k ev/s) | all 100 actor replies verified `{"count":100}` |
| notes_10k data dir | **300,781 B** (was 622,143 B) | **300,811 B** (was 622 KB) | journal.log 0 B; state ~2.1x (meta snapshot + workspace file) |
| counter_10k run | **10.5 ms** (954k ev/s) | **21.6 ms** (462k ev/s) | send 12.0 / 33.5 ms |
| notes_10k run (140 KB state) | **11.1 ms** (901k ev/s) | **23.4 ms** (428k ev/s) | send 14.0 / 33.7 ms |
| counter_10k_crash restart run | **11.9 ms** | **21.4 ms** | correct on both |
| adapter_10k Python process (batch AAP) | **156.4 ms** (63.9k ev/s; wake 125 ms) | **150.2 ms** (66.6k ev/s; wake 117 ms) | run varies 118-156 ms Linux; wake still dominates |

All scenarios `correct=true` on both platforms (`tests/bench-10k-linux.json`, `tests/bench-10k-windows.json`). Binaries: Linux `hemera` 1,092,000 B; Windows `hemera.exe` 1,095,680 B. Regression suites after these changes: Linux integration 149/149, crash 117/117, bench 49/49, sandbox 130/130, adapter 17/17, blood test 26/26; Windows suite 27/27.

### Still open (honest residual list)

1. **Warm process/adapter pool**: not implemented. Python adapter cold wake is still ~100-125 ms (sandbox + Python start + handshake); batch throughput is ~64-72k ev/s vs builtins ~0.9-1.0M ev/s.
2. **F2/F3 memory snapshots**: not implemented (no process-memory checkpoint/restore); fidelity `memory`/`process` still degrades or fails by contract.
3. **Timers, effects, outbox, DLQ**: not implemented.
4. **TLS/auth/OIDC, multi-node/HA, streaming replies**: not implemented (local UDS peer-UID check on Unix, loopback TCP + random token on Windows; JSON line replies capped at 16 MiB; single-node daemon only).
5. **Isolation remains process-class**: Linux namespaces/seccomp/rlimits/Landlock write-jail + cgroup memory/pids (no read jail, no OCI images, no network policy/volumes); Windows Job Object memory/process limits + kill-on-close (no filesystem jail/AppContainer/restricted token); macOS compatibility mode only (UDS + direct spawn, unsandboxed, untested on Apple hardware).
6. **State duplication**: journal duplicate removed and notes data dir reduced 2.07x, but state is still stored twice (durable `meta.json` + adapter workspace file); no content-addressed blob dedupe.

---

## Update 3 - warm adapter pool (Linux) + daemon cgroup self-migration (final)

The remaining adapter wake was dominated by per-run cold startup: Python interpreter + `hemesandbox` setup + `systemd-run --scope` re-exec + cgroup create/destroy (~70-125 ms). This round adds:

1. **Warm adapter pool broker** (`adapters/adapter_pool.py` + native bridge `bin/hemepool`, Linux). The daemon starts one broker per data root (lifetime bound to the daemon via `pidfd_open`; it exits immediately if the daemon dies). The runtime spawns the tiny native `hemepool` bridge instead of a cold sandboxed adapter; the broker keeps sandboxed workers alive between runs (keyed by workspace + limits + sandbox + command) with identical `hemesandbox` isolation flags. `shutdown` returns a worker to the pool; an unexpected disconnect/abort discards and kills it. Opt out with `HEMERA_DISABLE_ADAPTER_POOL=1`; direct-spawn fallback remains the default when the broker/shim is unavailable (and on Windows/macOS).
2. **Daemon cgroup self-migration** (`daemon_cgroup_reexec`): on Linux, when started outside the user systemd slice (e.g., WSL `/init.scope`), the daemon `execve`s itself once via `systemd-run --user --scope` (same PID and parent), so child sandboxes inherit a delegated cgroup and skip the per-spawn `systemd-run` probe/re-exec. Also shortened the cgroup `rmdir` retry sleep (25 ms -> 2 ms).
3. **Pool-aware benchmark**: `adapter_10k` now also sends a second full 10k batch and runs it warm on the same actor (warm `count` verified at 15,000).

### Measured effect (10k, Linux WSL2) and final cross-platform numbers

| Scenario | Linux final | Windows final |
| --- | ---: | ---: |
| counter_10k run | **8.5 ms** (1,178,034 ev/s) · send 12.7 ms | 17.4 ms (575,795 ev/s) · send 36.3 ms |
| notes_10k run (140 KB state) | **9.8 ms** (1,022,539 ev/s) · send 15.4 ms | 20.9 ms (477,950 ev/s) · send 38.2 ms |
| counter_10k_crash restart run | 12.7 ms · correct | 22.4 ms · correct |
| adapter_10k cold run (Python process adapter) | **119.2 ms** (83,902 ev/s; wake 100.4 ms) | 148.7 ms (67,262 ev/s; wake 113.1 ms) |
| adapter_10k **warm second 10k batch** (same worker) | **63.0 ms** (158,629 ev/s; wake 46.4 ms) | 163.6 ms (61,118 ev/s; no pool on Windows) |
| adapter warm **small** run wake (pool manual probe, 1 event) | **1.2-1.6 ms** (vs ~52-100 ms cold) | n/a |
| multi_actor create 100 actors | **21.0 ms** | 208.2 ms |
| multi_actor send 10k across 100 actors | **266.2 ms** | 399.1 ms |
| multi_actor run-all 100 x 100 | **95.8 ms** (104,376 ev/s) | 332.2 ms (30,100 ev/s) |
| notes_10k data dir | **300,781 B** | 300,811 B |

All scenarios `correct=true` on both platforms (`tests/bench-10k-linux.json`, `tests/bench-10k-windows.json`). Binaries: Linux `hemera` 1,141,152 B + `bin/hemepool` 16,960 B + `bin/hemesandbox` 40,416 B; Windows `hemera.exe` 1,096,192 B.

Note on `wake_us`: in batch mode the runtime records wake after the whole batch ack, so the warm 10k `wake_us` (46.4 ms) includes Python processing of 10k events; a 1-event warm run shows the true pool wake (~1.2-1.6 ms). The warm 10k run saves the entire cold startup (~56 ms) and reaches 158.6k ev/s through Python.

### Verification

- Linux: integration **149/149**, crash **117/117**, bench **49/49**, sandbox **130/130**, adapter **17/17**, `blood test` **26/26**.
- Crash suite runs with `HEMERA_DISABLE_ADAPTER_POOL=1` because it asserts zero adapter processes after each run; pool crash cleanup was validated separately: `kill -9` daemon -> broker + pooled worker exit within <0.4 s (pidfd watcher + PDEATHSIG cascade), restart recovers state and cold-starts a new worker.
- Windows: suite **27/27**, rebuild with pool code compiles cleanly (pool disabled at runtime on Windows).

### Still open after this round (honest)

1. **Warm pool is Linux-only**: Windows/macOS still cold-spawn every run (no named-pipe/TCP broker port yet).
2. **F2/F3 memory snapshots**: not implemented; fidelity `memory`/`process` still degrades/fails by contract.
3. **Timers, effects/outbox, DLQ**: not implemented.
4. **TLS/auth/OIDC, multi-node/HA, streaming replies**: not implemented (local UDS peer-UID / loopback TCP token, single-node daemon, 16 MiB JSON-line cap).
5. **Isolation remains process-class**: Linux Landlock write-jail (host-wide reads by default) + cgroup memory/pids + namespaces/seccomp/rlimits, no OCI images/network policy/volumes; Windows Job Object without filesystem jail/AppContainer; macOS compatibility mode unsandboxed/untested.
6. **State storage**: journal duplicate removed, but state remains ~2.1x (meta snapshot + workspace file); no content-addressed dedupe.

---

## Update 4 - Windows warm pool + outbox/effects + DLQ + durable timers (final)

This round closed the cross-platform part of the warm pool and added runtime features:

- **Windows warm pool**: `adapters/adapter_pool.py` now also serves TCP loopback (`<root>/adapter-pool.addr` with per-broker random token), and the daemon starts the broker as a direct child on Windows (kept alive via PipeChild handle; broker watches the daemon PID with Win32 `OpenProcess`/`WaitForSingleObject` and exits with it; Blood's child Job also reaps the tree). New native bridge `c/hemepool_win.c` -> `bin/hemepool.exe` (142,336 B, ws2_32) connects with `AUTH <token>` + `OPEN ...` and bridges stdio. Cold worker startup is paid once per actor; warm workers handle subsequent runs. `build_windows.ps1` now builds `hemepool.exe` too.
- **Outbox/effects**: `ActorReply` and `AdapterAck` carry `effects: []`; builtin adapters and the Python adapter accept event kind `emit` (JSON payload) and emit effects. The runtime appends them durably to `<actor>/outbox.log` with monotonic per-actor ids (`next_outbox_id` in `ActorMeta`) at-least-once. CLI: `hemera actor outbox <name> [--clear]`; RPC: `actor.outbox`, `actor.outbox.clear`.
- **DLQ**: `hemera actor deadletter <name>` (RPC `actor.deadletter`) atomically moves all pending failed events to `<actor>/dlq.log` (seq/kind/payload/error/failed_ns), advances `last_processed_seq`, clears `last_error` and commits; `hemera actor dlq <name> [--clear]`. Events remain pending on adapter error until the operator dead-letters them (crash/retry semantics unchanged).
- **Durable timers**: `hemera actor schedule <name> --delay-ms N [--kind K] [--payload P]` (RPC `actor.timer.set`), `hemera actor timers <name>` (list), `hemera tick [--run]` (RPC `actors.tick`); due timers are also fired into mailboxes on every daemon RPC (`tick_timers`) and persist in `<actor>/timers.json`.
- **Pool-aware benchmark on Windows**: adapter_10k now shows cold vs warm second 10k batch on both platforms (Linux warm 62.0 ms / 161.3k ev/s; Windows warm 89.6 ms / 111.6k ev/s; small warm run wake Windows ~15-18 ms vs ~90-140 ms cold; Linux ~1.5 ms vs ~80-110 ms).

### Final 10k numbers (both platforms, all `correct=true`)

| Scenario | Linux final | Windows final |
| --- | ---: | ---: |
| counter_10k run / send | **8.9 ms** (1,119,855 ev/s) / 14.1 ms | 19.5 ms (513,052 ev/s) / 38.7 ms |
| notes_10k run / send | **10.2 ms** (982,612 ev/s) / 16.4 ms | 22.5 ms (443,892 ev/s) / 35.2 ms |
| counter_10k_crash restart | 12.4 ms · correct | 20.9 ms · correct |
| adapter_10k cold run | **130.4 ms** (76,699 ev/s; wake 109.9 ms) | 205.7 ms (48,615 ev/s; wake 139.1 ms) |
| adapter_10k **warm** second 10k batch | **62.0 ms** (161,310 ev/s) | 89.6 ms (111,569 ev/s) |
| multi_actor create 100 | **22.8 ms** | 171.8 ms |
| multi_actor send 10k across 100 | **277.8 ms** | 370.8 ms |
| multi_actor run-all 100x100 | **113.6 ms** (88,052 ev/s) | 333.5 ms (29,981 ev/s) |
| notes_10k data dir | 300,800 B | 300,811 B |

Binaries: Linux `hemera` 1,198,496 B + `hemepool` 16,960 B + `hemesandbox` 40,416 B; Windows `hemera.exe` 1,164,288 B + `hemepool.exe` 142,336 B + `hemesandbox.exe`.

Verification: Linux integration **149/149**, crash **117/117**, bench **49/49**, sandbox **130/130**, adapter **17/17**, `blood test` **26/26**; Windows suite **27/27** (direct-spawn mode to preserve its zero-leftover-process assertion; pool behavior covered by benchmark + manual cold/warm/cleanup checks); all 10k scenarios correct on both platforms.

### Still open after Update 4 (honest)

1. **F2/F3 memory snapshots**: not implemented (fidelity memory/process degrades or fails by contract).
2. **TLS/auth/OIDC / multi-node / HA**: not implemented; local UDS peer-UID check (Unix), loopback TCP + per-daemon token (Windows), single-node daemon.
3. **Streaming replies**: JSON-line replies capped at 16 MiB; no chunked streaming API.
4. **Isolation**: Linux Landlock write-jail (host-wide reads by default; no read-jail flag yet), cgroup memory/pids, namespaces/seccomp/rlimits; no OCI images/network policy/volumes. Windows Job Object without filesystem jail/AppContainer/restricted token. macOS compatibility mode only (unsandboxed, untested on Apple hardware).
5. **State dedupe**: no content-addressed blobs; state remains ~2.1x (meta snapshot + workspace file).
6. **Timers**: firing is request-driven (`tick_timers` on each daemon RPC plus explicit `hemera tick`); there is no background wall-clock scheduler waking an idle daemon.

---

## Update 5 - F2 fidelity, auth/OIDC, streaming replies, read-jail, blob dedupe, background timers, replication

Implemented and verified in this round (`scripts/test_advanced.sh` 21/21, `c/test_read_jail.sh` 8/8):

- **F2 cooperative process fidelity**: `fidelity process` is now supported without degrade for builtins and AAP cooperative process adapters (full serializable state through quiesce/restore + workspace); verified on builtin counter and Python adapter across `kill -9` + restart (state and reply preserved). **F3 memory** remains explicitly unavailable/refused because no CRIU/root/VM backend exists in this environment (`fidelity memory` fails with `E_ADAPTER` and clear message, or degrades with notify/workspace).
- **Auth / OIDC**: `<root>/auth.token` static bearer token and `<root>/auth.oidc.json` (`iss`, `aud`, `public_key_hex`) EdDSA (Ed25519) JWT validation (alg, iss, aud, exp, signature) enforced on every RPC (`E_AUTH` otherwise); CLI reads `HEMERA_AUTH_TOKEN` or `<root>/auth.token`. Verified valid/static/JWT, wrong token, raw UDS no-token, wrong aud and expired tokens. (No RS256/JWKS HTTPS discovery.)
- **Multi-node replication + manual failover**: `<root>/replica.addr` activates durable `repl.log` on mutating RPCs; the broker forwarder tails `repl.log` and replays requests to the standby daemon (`repl.ack` tracks offset; `replica status` RPC/CLI). Verified primary->standby state/reply sync (pending 0) and manual failover (kill primary, standby accepts writes). No automatic leader election/quorum on split-brain.
- **Streaming replies**: replies >256 KiB are transmitted as `__HEMERA_CHUNKED__ <chunks> <bytes>` header + base64 chunk lines (48 KiB raw each) and reassembled by the client; verified with a 300 KB notes reply. Request lines remain capped at 4 MiB.
- **Linux read-jail**: `hemesandbox --read-jail --read-allow PATH` restricts Landlock reads/execution to the allowlist + workspace + /dev/null (file allowlist supported); runtime enables it by default on Linux (`HEMERA_READ_JAIL=0` opts out) and adds system dirs + adapter script dir ancestors; pool broker applies the same flags. `c/test_read_jail.sh` 8/8.
- **Content-addressed state dedupe**: states >4096 bytes are stored once in `<root>/blobs/<sha256>` and referenced by `state_blob` in `meta.json`/journal; identical states across actors share one blob. notes_10k data dir **282,412 B** (~2.0x state incl. 140 KB workspace file; journal 1.5 KB, meta 746 B) vs 622 KB initially. No blob GC yet (old versions remain until root cleanup).
- **Background timer scheduler**: the broker's timer thread scans actors/timers.json and sends `actors.tick` to the daemon when due, so an idle daemon fires timers with zero client requests; verified mailbox event + empty timers.json after idle sleep. CLI `tick` remains.

### Final 10k numbers (all `correct=true`)

| Scenario | Linux final | Windows final |
| --- | ---: | ---: |
| counter_10k run / send | **8.0 ms** (1,248,197 ev/s) / 13.3 ms | 20.9 ms (478,799 ev/s) / 35.9 ms |
| notes_10k run / send | **9.5 ms** (1,050,889 ev/s) / 15.3 ms | 22.3 ms (448,426 ev/s) / 34.3 ms |
| counter_10k_crash restart | 10.1 ms · correct | 24.5 ms · correct |
| adapter_10k cold / warm second 10k | **120.8 ms** (82.8k ev/s) / **57.4 ms** (174.2k ev/s) | 205.4 ms (48.7k) / 94.4 ms (105.9k) |
| multi create 100 / send 10k / run-all | **22.2 / 267.6 / 100.3 ms** (99.7k ev/s) | 166.0 / 382.4 / 326.8 ms |
| notes_10k data dir | **282,412 B** | ~282 KB |

Binaries: Linux `hemera` 1,403,296 B + `hemepool` 16,960 B + `hemesandbox` 40,544 B; Windows `hemera.exe` 1,390,592 B + `hemepool.exe` 142,336 B.

Verification: Linux integration **149/149**, crash **117/117**, bench **49/49**, sandbox **130/130**, adapter **17/17**, `blood test` **26/26**, read-jail **8/8**, advanced **21/21**; Windows **27/27**; 10k correct both platforms.

### Remaining gaps after Update 5 (honest)

1. **F3 full memory snapshots** (heap/fds/sockets): requires CRIU/root or VM/gVisor backend; environment has no CRIU, no sudo, no gVisor. F2 cooperative works; F3 is explicitly refused/degraded.
2. **Windows filesystem jail / AppContainer**: still Job Objects only (memory/process limits + kill-on-close); no FS read/write jail or restricted token.
3. **macOS**: compatibility path only (UDS + direct spawn, unsandboxed); no Apple hardware to test.
4. **OCI images, network policy, volumes, full read-jail for arbitrary workflows**: not implemented (Linux read-jail is path allowlist based).
5. **HA automation**: async primary->standby replication + manual failover only; no automatic leader election, quorum or split-brain fencing.
6. **OIDC completeness**: EdDSA local-config JWT only; no RS256, JWKS discovery/rotation over HTTPS.
7. **Blob GC**: no reference-counted garbage collection of old state blobs.
8. **Streaming requests**: chunking is for replies; requests remain single lines capped at 4 MiB.

---

## Update 6 - request streaming, TLS, OIDC RS256/JWKS, Windows AppContainer

- **Streaming requests**: client chunks requests >256 KiB (`__HEMERA_CHUNKED__` + base64 lines); Unix and TCP readers reassemble up to 256 MiB (bounded). Verified by 300 KB notes add over plaintext and over TLS, plus chunked response (`scripts/test_tls_oidc.sh` 9/9, `scripts/test_advanced.sh` 21/21).
- **TLS front**: optional `<root>/tls.json` (`bind`, `port`, `cert`, `key`) starts a TLS listener in the broker (TLS 1.2+, writes `<root>/tls.addr`), terminating TLS and proxying RPC to the local daemon over UDS/TCP (token injected on Windows). Verified with self-signed CA (`cafile` + hostname check) ping and 300 KB chunked request/response.
- **OIDC RS256 + JWKS**: `auth.oidc.json` accepts `jwks_uri`; broker fetches JWKS (http/https via urllib with system CA store) into `<root>/auth.jwks.json`; daemon verifies RS256 (PKCS#1 v1.5 + SHA-256) using `std.bigint` modpow alongside EdDSA, checking alg/kid/iss/aud/exp/signature. Verified valid RS256 accepted, wrong-aud/unknown-kid/tampered rejected, and mutating RPC authorized.
- **Windows AppContainer filesystem jail**: `hemesandbox_win.exe --appcontainer` creates/uses AppContainer profile `HemeraSandbox`, grants the workspace full access and program/argument absolute parents RX via `TreeSetNamedSecurityInfo`, launches the child with `PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES`. `c/test_appcontainer_win.ps1` 5/5 (write inside allowed, write/read outside denied, default mode unchanged). Opt-in in runtime via `HEMERA_WIN_APP_CONTAINER=1`; note Python adapters require the Python install dir to be readable by the AppContainer SID (requires admin/ACL; cmd/System32 binaries work out of the box).
- **Network isolation note**: Linux `hemesandbox` already unshares `CLONE_NEWNET` (no external interfaces); OCI images/volumes/network policy remain unimplemented.
- **Final 10k numbers** (all `correct=true`): Linux counter 8.5 ms (1.17M ev/s), notes 9.9 ms (1.01M), crash 10.5 ms, adapter cold 132.7 ms / warm 57.1 ms (175k ev/s), multi create 21.7 / send 270.8 / run 103.5 ms (96.6k), notes dir 282,411 B. Windows counter 25.2 ms, notes 32.7 ms, crash 21.3 ms, adapter cold 211.6 ms / warm 89.4 ms (111.9k ev/s), multi create 183.7 / send 410.1 / run 326.2 ms.
- **Binaries**: Linux `hemera` 1,460,640 B, `hemesandbox` 40,544 B, `hemepool` 16,960 B; Windows `hemera.exe` 1,448,960 B, `hemesandbox.exe` 150,528 B, `hemepool.exe` 142,336 B.
- **Verification**: Linux 149/149, 117/117, 49/49, sandbox 130/130, adapter 17/17, blood test 26/26, read-jail 8/8, advanced 21/21, TLS/OIDC 9/9; Windows test_windows 27/27, test_sandbox_win 28/28, test_appcontainer_win 5/5; 10k correct both platforms.

### Still blocked / not implemented
1. **F3 full memory snapshot**: requires CRIU/root or VM/gVisor backend; no CRIU, no sudo, no gVisor in environment. F2 cooperative verified.
2. **macOS**: compatibility mode only; no Apple hardware to verify sandbox.
3. **OCI images/volumes/network policy**: not implemented (Linux has user/mount/pid/net/uts/ipc namespaces + Landlock + cgroup).
4. **HA automation**: async replication + manual failover only (no leader election/quorum/fencing).
5. **Blob GC**: old state blobs not garbage-collected.

---

## Update 7 - volumes, blob GC, HA leader lease + fencing

- **Volumes (Linux Landlock)**: `hemesandbox --volume PATH` grants full read/write access to an additional path; `--volume-ro PATH` grants read/execute only. Runtime/broker wire them from `HEMERA_VOLUMES` (comma list, optional `:rw`/`:ro`). `c/test_read_jail.sh` now **14/14** (volume write allowed, read-only write denied, volume content intact).
- **Blob GC**: `store_gc_blobs` scans meta.json + journal lines for `state_blob` references and removes unreferenced files in `<root>/blobs`; CLI `hemera gc`, RPC `admin.gc`. Large-state runs now truncate the journal after snapshot so superseded blobs become collectable. Verified two 80 KB note versions -> 2 blobs -> GC removes 1 -> state still readable (`scripts/test_advanced.sh`).
- **HA leader election + fencing**: `<root>/ha.json` `{lease_path}` lets the broker hold an exclusive POSIX file lock (`flock LOCK_EX|LOCK_NB`) as leader lease; leader writes `<root>/leader.active` with a monotonic fencing term at `<lease>.term`, standby polls and auto-promotes when the lock is released by leader death. Daemon rejects mutating RPCs with `E_NOT_LEADER` unless `leader.active` exists; replicated requests carry `replica=1` and are allowed on standby. `replica status` reports `leader`. Verified in `scripts/test_advanced.sh` (31/31): primary acquires lease, standby rejects mutations, applies replicated state, auto-promotes after `kill -9` of primary, accepts writes, restarted old primary is fenced (no lease -> E_NOT_LEADER), fencing term >= 2. (POSIX/Linux verified; Windows HA lease not implemented.)
- **OCI/network**: Linux sandbox already unshares user/mount/pid/net/uts/ipc namespaces (network namespace isolation) + Landlock + cgroup. OCI images/volumes (container image pull/unpack/overlay) remain **not implemented and blocked** in this environment: no docker/podman/runc/buildah/ctr/nerdctl on PATH, uid 1000, no passwordless sudo, no root for bind mounts/overlayfs.
- **Final 10k**: Linux counter 8.4 ms (1.19M ev/s), notes 11.7 ms, adapter cold 126.1 ms / warm 57.4 ms (174k ev/s), multi run 102.0 ms (98k ev/s), notes dir 280,877 B; all correct. Windows counter 20.2 ms, notes 24.0 ms, adapter 211.5/93.1 ms, multi 338.3 ms; all correct.
- **Binaries**: Linux `hemera` 1,472,928 B, `hemesandbox` 40,544 B, `hemepool` 16,960 B; Windows `hemera.exe` 1,461,248 B, `hemesandbox.exe` 150,528 B, `hemepool.exe` 142,336 B.
- **Verification**: Linux 149/149, 117/117, 49/49, sandbox 130/130, adapter 17/17, blood test 26/26, read-jail 14/14, advanced 31/31, TLS/OIDC 9/9; Windows test_windows 27/27, sandbox_win 28/28, appcontainer_win 5/5; 10k correct both platforms.

### Remaining blockers
1. F3 memory snapshot (needs CRIU/root or VM/gVisor).
2. macOS hardware verification.
3. OCI images/volumes (no container runtime/root/overlayfs).
4. HA lease/election verified on POSIX only (Windows HA lease not implemented); async replication remains best-effort without distributed consensus.

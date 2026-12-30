# 09 — Performance Hypotheses and Benchmark Methodology

**Rule zero:** nothing in this document is a marketing claim. Everything marked **[H]** is a hypothesis with a falsification condition. Nothing is published without a reproducible harness, raw data, machine fingerprint and commit SHA.

---

## 1. What was already measured (probe only — not publishable)

From `03` / `research/blood-probe/` on WSL2, 14 vCPU, 15 GiB RAM, kernel 6.6.87.2, Blood 0.0.27:

| Measurement | Value | Caveat |
|---|---|---|
| Hello build cold / warm | 1.27 s / 0.87 s | compiler cache warm state unknown; 130 MB / 70 MB RSS |
| Hello binary size | 154 KB | dynamic libc only |
| Process start-to-exit | ~0.50 ms | 500 runs in a loop |
| Hello peak RSS | 1.4 MB | `/usr/bin/time -v` |
| JSON encode/decode of 10,000 actors × ~84 bytes | 1.0–1.1 ms / 1.0–2.0 ms | `std.json`; 840 KB payload |
| Non-fsync write of 840 KB / read | 5.3–7.2 ms / 0.13–0.33 ms | page cache effects |
| `posix_spawn` + wait `/bin/true` | 314–591 µs | two runs, WSL scheduling noise |
| 8-way `fork` compute vs single | 2.5–4.3× speedup | dependency-chain integer loop; 14 vCPU |
| Probe RSS with 10k actors in memory | 5.8 MB | includes JSON string + actors |

**Interpretation for design (not for publication):**
- A native actor wake that costs only RPC + store lookup + state decode + handler call has a credible path to **single-digit milliseconds p50**, because its component costs are sub-millisecond (process start 0.5 ms, decode 10k actors in 1 ms, JSON encode in 1 ms).
- `posix_spawn` at 0.3–0.6 ms means per-activation process creation is affordable, and a warm cell pool should push add-on latency lower.
- 84 bytes/actor JSON for trivial state shows that F0 storage for 1M idle actors is measurable in tens to hundreds of MB, not TB. Workspace and F3 snapshots are what dominate cost.

---

## 2. Metric definitions (exact)

All latency timestamps are taken with a monotonic clock (`CLOCK_MONOTONIC`) inside the daemon; client-observed numbers are reported separately.

| Metric | Start event | End event | Notes |
|---|---|---|---|
| **Actor create latency** | `actor create` RPC received | response sent (record + revision committed) | report p50/p95/p99; batch variant for 1k actors |
| **Send latency** | `actor send` RPC received | durable commit + ack sent | includes group-commit fsync amortisation; report concurrency 1 and 64 |
| **Queue latency** | durable commit | lease granted to a cell | scheduler wait; should be ~0 when capacity is free |
| **Worker allocation latency** | lease grant decision | warm cell ready to receive `RUN` | ~0 if warm pool hit; cold spawn reported separately |
| **Cold start latency** | lease grant for a non-pooled cell | first handler instruction executes | includes sandbox setup and process exec |
| **Wake / resume latency** | lease grant (event present) | first handler instruction executes | **headline metric**; broken down by fidelity F0/F1/F3, state size, warm/cold cell |
| **Checkpoint latency** | quiesce begins | COMMIT returns | phases reported separately: quiesce, state encode, workspace capture, blob write/fsync, SQL commit |
| **Workspace snapshot throughput** | capture begins | manifest committed | MB/s and ms; cold/warm page cache separated |
| **Memory overhead per actor** | — | — | (a) suspended: metadata bytes in store + blob bytes; (b) active: RSS of cell − baseline cell RSS; (c) daemon RSS divided by registered idle actors |
| **CPU utilisation** | — | — | node CPU busy fraction during steady workload; per-actor cgroup `cpu.stat` usage |
| **Throughput** | — | — | durable events/s, wake/s, checkpoints/s, handler executions/s |
| **Concurrent actor capacity** | — | — | largest N of actors in mixed state (idle/active) meeting latency SLO on reference node |
| **Recovery time (RTO)** | daemon restart signal sent | first actor resumed & serving (plus: time to `READY` with N suspended actors) | separate for daemon crash, host reboot, actor crash |
| **Cost per active actor-hour** | — | — | (CPU-seconds × cpu rate + peak/avg memory GB-s × mem rate + storage) / actor-hours |
| **Cost per idle actor-month** | — | — | storage bytes × storage rate + metadata overhead; compute is zero by design |
| **Effect replay latency** | resume starts | journaled effect result returned | proves no external call |
| **Degradation rate** | — | — | fraction of resumes below required fidelity |

---

## 3. Hypotheses and targets

Reference machine for targets: single bare-metal/cloud VM, 8 vCPU (modern x86-64), 32 GiB RAM, local NVMe, Ubuntu 24.04, kernel 6.8, no other load; Blood 0.0.27 (or the pinned release at test time).

| ID | Hypothesis | Target (pass) | Falsifier (fail) |
|---|---|---|---|
| H1 | Actor create is metadata-bound | p50 ≤ 2 ms, p95 ≤ 10 ms; 1,000 creates ≤ 1 s | p95 > 25 ms or 1k > 3 s |
| H2 | Warm cell allocation is negligible | p95 ≤ 5 ms | p95 > 20 ms |
| H3 | Native F0 wake (≤ 4 KB state, warm cell) | p50 ≤ 10 ms, p95 ≤ 50 ms | p50 > 25 ms or p95 > 150 ms |
| H4 | Native F1 wake (≤ 64 KB state + unchanged workspace, warm cell) | p50 ≤ 20 ms, p95 ≤ 100 ms | p50 > 50 ms or p95 > 300 ms |
| H5 | F0 checkpoint (≤ 64 KB state) | p95 ≤ 5 ms unbatched; 2,000/s batched | p95 > 20 ms or < 500/s batched |
| H6 | Workspace snapshot + restore, 10 MB / 100 MB | 10 MB: p95 ≤ 250 ms; 100 MB: ≤ 1.5 s warm; restore ≤ 500 ms / 2 s | 2× slower than target |
| H7 | Durable event enqueue | p95 ≤ 10 ms at concurrency 1; ≥ 5,000 events/s with batch commit at concurrency 64 | p95 > 30 ms or < 1,000 events/s |
| H8 | Idle density | 100,000 suspended F0 actors (≤ 4 KB state) on 32 GiB node: daemon RSS ≤ 512 MB, disk ≤ 1 GB, 0 CPU at idle | RSS > 1 GiB or disk > 4 GB |
| H9 | Daemon restart with N suspended actors | READY for 10,000 actors ≤ 1 s; first resume ≤ 100 ms after request | READY > 5 s or first resume > 500 ms |
| H10 | Crash recovery correctness | 10,000 fault-injected runs, zero lost acks, zero duplicate applied transitions, zero orphan cells | any violation |
| H11 | Single-actor streaming throughput (in-process, F0, no persistence per event) | ≥ 50,000 events/s | < 10,000 events/s |
| H12 | F3 gVisor restore (≤ 512 MiB RSS, warm page cache) | p95 ≤ 500 ms (parity with Substrate's public claim); ≤ 2 s cold from local object store | p95 > 1 s warm |
| H13 | F3 snapshot pause cost | ≤ 1.5 s per GiB RSS (better than E2B's reported ~4 s/GiB) | > 4 s/GiB |
| H14 | Idle cost | F0/F1 10 KB actor: ≤ $0.0001/actor-month storage; F3 256 MiB snapshot: ≥ 100× F1 cost | F0 metadata > 1 KB/actor |
| H15 | Control-plane overhead | `hemerad` steady RSS ≤ 15 MB + ≤ 2 KB per registered actor | > 2× target |

**Why these numbers are plausible:**
- H3/H4: probe components are 0.1–0.6 ms each (Wire, store lookup, decode, process start). p95 allows for WSL/VM jitter and fsync.
- H5/H7: SQLite WAL group commit on NVMe typically sustains thousands of commits/s; 2,000/s is conservative [H].
- H8: SQLite rows + mailbox index at ≤ 1 KB per idle actor → 100 MB for 100k; daemon heap should hold only runnable/active actors, not suspended ones [H].
- H12/H13: gVisor's published November 2026 numbers (2 GiB restore 939 ms disk / 71 ms page cache) set the order of magnitude; 512 MiB should be well under 500 ms warm if integration overhead is small [H].
- H14: see cost model §6.

**What would falsify the design (not just a target miss):**
- If F1 wake exceeds a cold Docker container start by less than 3× while costing more complexity, the lightweight path is not worth it for non-MCP workloads.
- If idle density (H8) is dominated by SQLite index overhead above 4 KB/actor, move mailbox/actor records to a log-structured format.
- If F3 restore cannot get within 2× of Agent Substrate's public claims, do not offer F3 in-house; integrate an external backend.

---

## 4. Workloads

Every benchmark is a scripted workload with a fixed seed and reproducible trace. Workloads live in `bench/` in the Hemera repo (to be created in Phase 1).

| ID | Workload | What it isolates |
|---|---|---|
| W1 **Null ping** | One actor, `noop` event, warm cell, no state change | Pure control-plane + IPC overhead |
| W2 **State ping** | Event increments a counter in state of size 1 KB / 16 KB / 64 KB / 1 MB; checkpoint every event or every N | Serialisation + commit cost |
| W3 **Workspace touch** | Event writes/modifies files of 1 KB / 1 MB / 10 MB / 100 MB in workspace; suspend captures | Overlay capture, chunking, restore |
| W4 **MCP server** | Real MCP stdio server (notes/filesystem) behind adapter; alternating `tools/list` and `tools/call` with idle gaps | Adapter overhead, realistic tool latency |
| W5 **Framework agent** | Stub LLM + tool harness (Python) with 2 tool calls and one human-approval wait; adapter checkpoint | F0 adapter path vs native |
| W6 **Burst wake** | 1,000 actors suspended; one event each sent simultaneously | Scheduler + cell pool + queue fairness |
| W7 **Idle density** | 10k / 100k actors created with small state, left idle for 1 h; monitor daemon RSS, fd count, SQLite size, CPU | H8, H15, leaks |
| W8 **Mixed steady** | Trace replay: 80% short tool calls, 15% waits with 10 s–1 h idle, 5% workspace-heavy tasks | Realistic SLO under load |
| W9 **Crash loop** | Actor killed mid-event at random; daemon `kill -9` at fault points; host reboot | Correctness + RTO |
| W10 **Soak** | W8 at 10% capacity for 24 h / 7 days with periodic suspend/resume of every actor | Leaks, fragmentation, GC |
| W11 **F3 parity** | gVisor microVM-ish workload (512 MiB RSS) suspend/resume warm and cold | H12/H13 vs public numbers |

---

## 5. Methodology

### 5.1 Harness

- `hemera bench run --workload Wx --config bench/configs/Wx.toml --out results/<id>.json`; the harness lives in the repo, drives the real daemon over the same API as users, and injects timers via trace instrumentation compiled into `hemerad` (feature flag `--bench-instrument`).
- Each result file records: Hemera commit, Blood version + compiler hash, kernel, distro, CPU model/governor, core count, RAM, disk model/filesystem/mount options, cgroup driver, isolation class, workload parameters, seed, warm/cold state, concurrency, repetitions, and raw per-sample latencies (not just summaries).
- CI regression gate: nightly run of W1, W2, W6, W7 on a dedicated runner; a >15% regression in p95 on any tracked metric fails the job and opens an issue with the result diff.

### 5.2 Statistical protocol

- Minimum 30 samples for latency microbenchmarks (prefer 1,000); 5 repetitions of full runs for throughput; report **median, p95, p99, min, max, n** and bootstrap 95% CI for the median/p95.
- Warm-up: discard first 10% or 20 s (whichever is longer); report warm and cold separately. "Warm" means page cache + daemon caches populated; "cold" means `drop_caches` or fresh boot.
- Throughput runs: ≥ 30 s steady state; exclude ramp-up; report mean ± standard deviation and coefficient of variation (flag if CV > 10%).
- Never report a single run. Never compare numbers from different machines, kernels, filesystems or cache states.
- Pin CPU frequency governor to `performance`, disable background services on the benchmark host, record whether the host is a VM (and nested virtualisation) — prefer bare metal for publishable results.
- Latency benchmarks on WSL2/VMs are labelled "dev" and excluded from marketing.

### 5.3 Baselines (like-for-like)

| Baseline | What it tells | Fairness notes |
|---|---|---|
| Raw `fork`/`exec` of a trivial native binary (Blood hello) | Absolute floor for process-based cells | Probe: ~0.5 ms |
| Docker `run` + `exec` (runc) | Standard container dev experience | Use warm image and same resource limits |
| Systemd transient unit start | System daemon baseline | — |
| Agent Substrate 1.0 single-node (kind, gVisor + microVM pools) | Closest architectural competitor for F3 | Same host, ≥16 GB RAM, kind cluster; report setup time separately from steady-state |
| E2B / Modal / Daytona / Fly (public APIs, same region as client) | Hosted sandbox resume baselines | Report network RTT separately; note provider-side cache unknown |
| Rivet Actors self-hosted | Actor-state runtime baseline | Same machine, SQLite-backed actors |
| Temporal / Restate single node (optional) | Durable execution baseline for F0 workflows | Not directly comparable for F3; compare orchestration overhead only |

Publish the harness so third parties can reproduce and so vendors can correct any number.

### 5.4 Cost model

For an actor with persisted state `S` bytes (state + metadata + workspace compressed) and active resource profile (vCPU-seconds `C_a`, memory GB-seconds `M_a` per active hour), and prices `p_storage` ($/GB-month), `p_cpu` ($/vCPU-hour), `p_mem` ($/GB-hour):

```
storage_month   = (S / 1e9) * p_storage                         # GB-month
active_hour     = C_a * p_cpu + M_a * p_mem
idle_month      = storage_month                                  # compute = 0 while suspended
monthly(actor)  = idle_month + active_hours * active_hour
```

Illustrative unit economics (using round example prices, not vendor quotes: `p_storage = $0.10/GB-month`, `p_mem = $3/GB-month`, `p_cpu = $0.05/vCPU-hour`; 730 h/month):

| Actor profile | Persisted size | Idle cost / month | Always-on equivalent / month | Ratio |
|---|---:|---:|---:|---:|
| Native F0, small state | 10 KB | $0.000001 | — (no resident copy needed) | — |
| Native F1, workspace | 10 MB | $0.001 | 512 MiB resident memory: ~$1.50 | ~1,500× |
| F1, large workspace | 1 GB | $0.10 | — | — |
| F3 microVM snapshot | 256 MiB (≈ 50% of 512 MiB RSS) | $0.0256 | 512 MiB resident: ~$1.50 + idle CPU | ~60× |
| F3 with 2 GiB snapshot | 1 GiB | $0.10 | 2 GiB resident: ~$6.00 | ~60× |

The table makes the strategic point quantitative: **F3 storage is ~25,000× more expensive per idle actor than F0**, and ~100× more than a modest F1 workspace. That is the economic reason the fidelity ladder matters: most idle actors do not need F3.

Also measure and report per-actor **object-store request costs** and **network egress** for F3 cold restores if a remote store is used (out of v1 scope, in Phase 3 comparison).

---

## 6. Latency budget for a native F1 wake (to be validated)

| Step | Budget p50 | Budget p95 | Evidence/hypothesis |
|---|---:|---:|---|
| RPC receive + decode + lookup in SQLite | 0.2 ms | 1 ms | SQLite point query; probe JSON decode 10k actors in 1 ms [H] |
| Scheduler placement + lease issue | 0.1 ms | 1 ms | in-memory queues [H] |
| Cell handoff (warm cell, socketpair + state blob) | 0.3 ms | 2 ms | IPC + state decode; probe process start 0.5 ms [H] |
| Workspace materialise (overlay upper from manifest, unchanged = hardlinks / no copy) | 1 ms | 15 ms | overlayfs metadata ops [H] |
| Handler first instruction (runtime init) | 0.5 ms | 5 ms | Blood runtime start measured 0.5 ms [V] |
| **Total** | **≈ 2–5 ms** | **≤ 25–50 ms** | target H4 allows generous headroom |

If measurements exceed the budget, the phase breakdown instrumentation will show which step violates it.

---

## 7. Reporting and ethics

- Reports contain: hypothesis ID, pass/fail, raw result file link, machine fingerprint, date, commit, deviations, negative findings.
- Competitor numbers are cited with source and date and labelled "vendor claim" or "third-party"; we never present a competitor's numbers as our own measurement. When we run a competitor, we use the same host and workload and publish the harness.
- No "up to" or best-case-only numbers. Headline = p50 and p95 with n.
- Benchmark results are versioned artifacts under `bench/results/`; marketing pages link to the raw file.
- If a hypothesis fails, the design changes or the target is revised publicly with an explanation — never quietly.

---

## 8. Benchmark backlog by phase

| Phase | Benchmarks to build/run |
|---|---|
| 0 | Micro: store commit throughput/crash latency (bsqlite vs kv vs SQLite), process spawn, JSON/Pack encode sizes, namespace+seccomp cell setup time (cold) |
| 1 | W1, W2, W6 (functional numbers, not published), W7 (1k actors) |
| 2 | W2 full matrix, W3, W5, W9 crash-injection stats, H10 |
| 3 | W4, W8, W10 soak, gVisor F3 W11, H12/H13/H14 |
| 4 | Multi-node equivalents only if Phase 4 approved; competitor re-runs on identical hardware |

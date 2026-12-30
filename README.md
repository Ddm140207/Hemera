# Hemera

<p align="center">
  <img src="assets/logo-banner.svg" alt="Hemera — Persistent Actor Runtime for Agents" width="100%">
</p>

<p align="center">
  <a href="#-head-to-head-why-hemera-wins"><img alt="Head to Head" src="https://img.shields.io/badge/HEAD--TO--HEAD-45%C3%97%20faster%20than%20Docker-8B5CF6?style=for-the-badge"></a>
  <a href="#-the-numbers-in-color"><img alt="10k events" src="https://img.shields.io/badge/10k%20durable%20events-8.4%20ms-22D3EE?style=for-the-badge"></a>
  <img alt="Checks" src="https://img.shields.io/badge/602-checks%20green-34D399?style=for-the-badge">
  <img alt="Status" src="https://img.shields.io/badge/0.1-open%20source-FBBF24?style=for-the-badge">
</p>

### The runtime where agents never lose the thread.

AI agents are brilliant — until the process dies. Then they forget. Hemera makes persistent state a **first-class runtime primitive**, so your agents, tools and workflows survive restarts, pauses and `kill -9` without dragging a database, a queue, a scheduler and a container platform behind them.

**One tiny binary. Millisecond actors. Durable by default. Open source.**

---

## 🏆 Head-to-Head: why Hemera wins

<p align="center">
  <img src="assets/head-to-head.svg" alt="Hemera head-to-head comparison" width="100%">
</p>

| Matchup | Simple result | What it means for your product |
|---|---|---|
| **Hemera vs Docker** | **~45× faster per run** — 8.4 ms vs 373.8 ms | You don't pay 370 ms of container boot for every actor task |
| **Hemera vs Node.js** | **~4.3× faster end-to-end** — 8.4 ms vs 35.8 ms | A warm, durable runtime beats spawning a fresh process per task |
| **Hemera vs Python-in-Docker** | **3.3× faster cold start** (Linux), **2.0×** (Windows) | Polyglot workers without container cold-start tax |
| **Hemera vs cold workers** | **126 → 57 ms** for 10k Python events | Warm pool makes the second run dramatically cheaper |
| **Hemera vs 100 processes** | **102 ms** to run 100 actors | One RPC scales to an entire fleet of small actors |

> **The bottom line:** Hemera is engineered for the workload where other runtimes charge the most — *many small, durable, long-lived actors*. It removes the two taxes everyone else pays: **one disk commit per event** and **one process/container per task**.

---

## 🎨 The numbers in color

<p align="center">
  <img src="assets/hero-benchmark.svg" alt="10k durable events benchmark" width="100%">
</p>

**Read the chart:** 10,000 durable events in **8.4 ms** on Linux and **20.2 ms** on Windows — including durable mailbox, `fsync`, atomic snapshot and recovery-ready state. A warm Docker container takes **362 ms just to start**, before doing any work.

<p align="center">
  <img src="assets/terminal-benchmark.svg" alt="Colored benchmark terminal" width="100%">
</p>

### More proof, one glance each

<p align="center">
  <img src="assets/adapter-pool.svg" alt="Polyglot cold vs warm pool" width="100%">
</p>

<p align="center">
  <img src="assets/multi-actor.svg" alt="Multi-actor scale" width="100%">
</p>

| 10k-event scenario | Linux | Windows |
|---|---:|---:|
| Counter actor — run / send | **8.4 ms** / 16.9 ms | 20.2 ms / 37.9 ms |
| Notes actor (140 KB state) — run / send | **11.7 ms** / 19.2 ms | 24.0 ms / 42.4 ms |
| Crash & restart — recovery time | **10.5 ms** | 22.4 ms |
| Sandboxed Python worker — cold / warm | **126.1 / 57.4 ms** | 211.5 / 93.1 ms |
| 100 actors — create / send / run | **21.7 / 270.8 / 102.0 ms** | 170.6 / 387.1 / 338.3 ms |
| Disk used by 10k notes | **281 KB** | ~282 KB |

**Throughput:** **1.19M events/s** durable actor runs on Linux · **174k events/s** warm sandboxed Python worker · **98k events/s** running 100 actors at once.

<details>
<summary><b>Methodology & honest caveats</b> (click to expand)</summary>

- Host: Intel Core Ultra 7 155U, 14 logical CPUs; Linux numbers from WSL2 Ubuntu 24.04; Windows from Windows 11.
- Docker measured on the Windows host with Docker Desktop (WSL2 backend) using warm images, `--network none`, and **ephemeral state without a host volume** — this favors Docker. Cross-host comparison is directional.
- Node.js is a single-process kernel (same workload: parse + state + JSON + journal + fsync + atomic snapshot), not a persistent actor runtime; “outer” includes process startup.
- Every Hemera 10k run verifies its resulting state; benchmark scripts are in `hemera/scripts/bench_10k.py`, `bench_node_runtimes.py`, `bench_docker_windows.py`.
- Detailed reports: [`hemera/tests/HEMERA_VS_NODE_DOCKER.md`](hemera/tests/HEMERA_VS_NODE_DOCKER.md) and [`hemera/tests/BENCHMARK_10K.md`](hemera/tests/BENCHMARK_10K.md).
</details>

---

## 💡 What Hemera lets you build

Hemera is a **local-first persistent actor runtime** for things that need to remember what they were doing:

| You want to build… | Hemera gives you… | Example |
|---|---|---|
| **Long-running AI agents** | State, workspace and progress that survive restarts and human review | A coding agent working on a repo for days without losing its plan |
| **MCP servers & tool servers** | Hundreds of isolated, cheap actors with their own state and metrics | 100 MCP tools as actors, sleeping with almost-zero cost |
| **Local-first workflows** | One binary — no Kubernetes, no Redis, no Postgres | Laptop or edge box running ingestion + enrichment + alerts |
| **Sandboxed polyglot tools** | Python/C/Go/Node workers behind an allowed-process sandbox + warm pool | Python ML worker with memory/PID limits, 174k ev/s warm |
| **Timers, webhooks & retries** | Durable timers, outbox with retries and dead-letter queue | Reminders, deferred jobs, reliable webhooks without cron |
| **Continuity & failover** | Async replica + leader lease + fencing + automatic lease failover | Standby box takes over if the primary dies |

### Why teams pick Hemera instead of assembling a stack

```text
WITHOUT HEMERA                         WITH HEMERA
─────────────────────────────────      ─────────────────────────────────
Agent state in RAM / loose scripts     Durable actor state, crash-safe
DB + queue + scheduler + container     One ~1.5 MB binary + local data dir
~370 ms container boot per task        8.4 ms for 10,000 durable events
Manual retries / duplicate effects     seq replay + outbox + DLQ built in
Custom auth / TLS / metrics glue       OIDC + TLS + Prometheus + doctor
```

### When NOT to use Hemera (yet)

- **Untrusted multi-tenant workloads needing OCI images / rootfs isolation** → use Docker/Kata/Firecracker/gVisor. Hemera is *process-class* isolation.
- **Full memory snapshots (heap, open files, sockets)** → Hemera supports F0–F2; F3 needs CRIU/root or microVMs.
- **Strong multi-machine consensus** → async replication + POSIX leader lease/fencing exist; Raft/Paxos does not.
- **Massively parallel CPU-bound compute** → the daemon serializes actor runs; use native worker pools.

---

## 🧠 How it works — in one picture

<p align="center">
  <img src="assets/architecture.svg" alt="How Hemera works" width="100%">
</p>

1. **Send events to an actor** → stored durably in its mailbox with a monotonic sequence.
2. **Run the actor** → Hemera restores its state, applies the whole batch in one pass, and commits.
3. **One durable checkpoint per run** → one journal `fsync` + one atomic snapshot (not one commit per event).
4. **Crash? No drama** → on restart, events after the last processed sequence replay automatically. No lost work, no duplicates.
5. **Big state is deduplicated** → stored once by SHA-256, shared across actors, cleaned up with `hemera gc`.

<details>
<summary><b>Built for operators: architecture, isolation, and runtime internals</b> (click to expand)</summary>

### Runtime capabilities

- **Actors:** `create/list/inspect/send/send-batch/run/resume/suspend/delete`, `run-all`, batch create/send across actors.
- **Durability:** atomic `meta.json`, append-only `journal.log` with `fsync`, durable mailbox, `seq` dedupe, crash recovery.
- **Builtins:** `notes`, `counter`, `echo`; O(N) batch apply.
- **Polyglot workers:** AAP v1 over stdio (JSON lines), batch delivery (`deliver_batch`/`ack_batch`), `emit` → outbox, warm pool with native shims on Linux and Windows.
- **Coordination:** durable timers fired in the background, outbox effects, dead-letter queue.
- **Networking & security:** JSON-RPC over Unix socket (peer UID) or TCP loopback + token; optional TLS 1.2+ front; static token, EdDSA JWT, or RS256 with JWKS discovery; streaming chunked requests/replies (>256 KiB).
- **Scale-out:** async primary→standby replication (`replica.addr`) and POSIX `flock` leader lease with fencing term, auto-promotion and `E_NOT_LEADER` write gate (`ha.json`).
- **Isolation:**
  - Linux: user/mount/PID/net/UTS/IPC namespaces, `no_new_privs`, capability drop, seccomp allowlist, rlimits, Landlock write-jail + read-jail allowlist, read-write/read-only volumes, cgroup v2 memory/PIDs, parent-death signal.
  - Windows: Job Objects (memory/process/CPU limits, kill-on-close, watchdog) + opt-in AppContainer filesystem jail (`--appcontainer`).
  - macOS: compatibility path only (no sandbox, not verified on Apple hardware).
- **Observability:** Prometheus/JSON `metrics`, `workers list`, `doctor`.

### Fidelity ladder

| Level | What survives | Status |
|---|---|---|
| **F0 logical** | Serialized actor state | ✅ |
| **F1 workspace** | F0 + workspace files | ✅ |
| **F2 process** | F1 + serializable process state via `quiesce/restore` | ✅ cooperative (no heap/fds) |
| **F3 memory** | Heap, file descriptors, sockets, in-flight work | ❌ needs CRIU/root or VM/gVisor |

</details>

---

## 🚀 Quickstart: first actor in 60 seconds

```bash
cd hemera
bash scripts/build.sh                 # Linux/WSL: hemera + bin/hemesandbox + bin/hemepool
# Windows: pwsh -File scripts/build_windows.ps1 -BloodDir <dir> -LlvmBin <dir>

./hemera --root /tmp/demo init
./hemera --root /tmp/demo daemon &
./hemera --root /tmp/demo actor create notes --adapter builtin:notes

printf 'add\t{"text":"hello hemera"}\n' > /tmp/ev.tsv
./hemera --root /tmp/demo actor send-batch notes --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run notes --json
```

```bash
# 100 actors in one call
./hemera --root /tmp/demo actors create-batch worker --count 100 --adapter builtin:counter
./hemera --root /tmp/demo actors send-batch eventos-multi.tsv   # actor<TAB>kind<TAB>payload
./hemera --root /tmp/demo run-all --json

# Sandboxed Python worker
./hemera --root /tmp/demo actor create py --adapter process \
  --command "python3 $PWD/adapters/python_adapter.py" --fidelity process
./hemera --root /tmp/demo actor send-batch py --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run py --json
```

Requirements: Linux (WSL2 Ubuntu 24.04 tested) or Windows 11 with Visual Studio Build Tools + LLVM/Clang. No runtime dependencies beyond libc and the bundled C helpers.

---

## ✅ Trust: 602 checks green

| Area | Checks |
|---|---:|
| Linux integration · crash/replay · QA bench | **149 · 117 · 49** |
| Linux sandbox · read-jail/volumes · advanced · TLS/OIDC | **130 · 14 · 31 · 9** |
| Python adapter · core unit tests | **17 · 26** |
| Windows core · sandbox helper · AppContainer jail | **27 · 28 · 5** |
| **Total** | **602 green** |

Every 10k benchmark is verified `correct=true` on both Linux and Windows. Kill the daemon mid-run with `kill -9`: state recovers, pending events replay, no duplicates for deterministic actors.

---

## 🧭 Honest limits

1. **F3 full memory snapshots** need CRIU with root or a microVM/gVisor backend — not available in this environment.
2. **macOS** has no sandbox and has not been verified on Apple hardware.
3. **OCI images / container volumes** are not implemented; Hemera volumes are Landlock path allowlists (`--volume` / `--volume-ro`).
4. **HA** covers async replication + POSIX lease/fencing + auto-promotion; no multi-machine consensus or Windows HA lease yet.
5. **Windows AppContainer** is opt-in and requires ACL setup for interpreters like Python.
6. **Version 0.1** is an open-source prototype on a pre-alpha native toolchain — not hardened production yet.

---

## 📚 Docs & links

| Resource | What's inside |
|---|---|
| [`hemera/README.md`](hemera/README.md) | Full technical guide, CLI, manifests, architecture, limits |
| [`hemera/docs/REFERENCE.md`](hemera/docs/REFERENCE.md) | CLI flags, RPC methods, AAP protocol, storage layout, errors |
| [`hemera/tests/BENCHMARK_10K.md`](hemera/tests/BENCHMARK_10K.md) | Detailed 10k benchmarks and iterations |
| [`hemera/tests/HEMERA_VS_NODE_DOCKER.md`](hemera/tests/HEMERA_VS_NODE_DOCKER.md) | Full Hemera vs Node.js vs Docker report |
| [`hemera/tests/COMPARISON.md`](hemera/tests/COMPARISON.md) | Comparisons vs SQLite, Python and Docker baselines |
| [`hemera/tests/PLATFORM_BENCHMARKS.md`](hemera/tests/PLATFORM_BENCHMARKS.md) | Linux vs Windows vs macOS IR |
| [`docs/13-implementation-report.md`](docs/13-implementation-report.md) | Requirements traceability and engineering log |
| [`docs/14-code-review.md`](docs/14-code-review.md) | Adversarial code review |

```text
HEMERA/
├─ README.md                 ← this page
├─ assets/                   ← colored benchmark & architecture graphics (SVG)
├─ scripts/gen_readme_assets.py  ← regenerates every graphic
├─ docs/                     ← research, implementation report, review
└─ hemera/                   ← runtime: core, adapters, sandbox helpers, tests, benches
```

---

<p align="center">
  <b>Hemera 0.1</b> — stop operating a distributed stack to remember what your agents were doing.<br>
  <i>Persistent actor runtime · open source · built to outlive the process.</i><br><br>
  <a href="https://github.com/Ddm140207/Hemera">github.com/Ddm140207/Hemera</a>
</p>

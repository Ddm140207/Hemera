# Hemera

### The runtime where agents never lose the thread.

**10,000 durable events in 8.4 ms. Actor wake-up in 0.27 ms. State that survives `kill -9`.**

One native binary · crash-safe state · isolated polyglot workers · timers, outbox, DLQ & replication built in · open source.

![Runtime](https://img.shields.io/badge/runtime-persistent%20actors-blueviolet?style=for-the-badge)
![Speed](https://img.shields.io/badge/10k%20durable%20events-8.4%20ms-00c853?style=for-the-badge)
![Throughput](https://img.shields.io/badge/throughput-1.19M%20events%2Fs-00c853?style=for-the-badge)
![Checks](https://img.shields.io/badge/verification-602%20checks%20green-success?style=for-the-badge)
![Binary](https://img.shields.io/badge/binary-~1.5%20MB-blue?style=for-the-badge)
![Platforms](https://img.shields.io/badge/Linux%20%7C%20Windows%20%7C%20macOS%20(compat)-lightgrey?style=for-the-badge)
![Status](https://img.shields.io/badge/0.1-open%20source%20prototype-orange?style=for-the-badge)

---

## The 30-second pitch

AI agents are brilliant until the process dies. Then they forget. The usual fix is an empire of infrastructure — a database, a queue, a scheduler, a container platform — to protect what should be a primitive: **durable actor state**.

**Hemera makes persistent actors a first-class runtime primitive.**

- **One binary.** No Kubernetes, no Redis, no Postgres, no sidecar mesh. CLI + JSON-RPC daemon over UDS/TCP/TLS.
- **Durable by construction.** Each actor owns a mailbox, journal, atomic snapshot, workspace, timers, outbox and dead-letter queue.
- **Fast where it matters.** A 10k-event durable run finishes in **8.4 ms** — about **45× faster than a Docker container-per-run baseline** and **~4.3× faster end-to-end than spawning Node.js** for the same workload.
- **Polyglot without paying the startup tax.** Sandboxed Python workers stay warm at **174k events/s**; cold starts are **3.3× faster than Python-in-Docker** on Linux.
- **Crash recovery you can audit.** Killed mid-run with `kill -9`? Replay resumes exactly at `seq > last_processed_seq` — no lost events, no duplicates for deterministic actors.

> **If you are building long-lived agents, MCP tool servers, local-first workflows or stateful automations, Hemera is the runtime engineered to make them fast, durable and boring to operate.**

---

## 01 · Benchmark first: the receipts

> **Why Hemera is the best runtime for persistent agents?** Because it removes the two costs everyone else pays: *one durable commit per event* and *one process/container per task*.

### The chart that tells the whole story

**Wall time for 10,000 durable events** — includes durable mailbox, batch execution, journal `fsync`, atomic snapshot and recovery-ready state. Lower is better.

```mermaid
xychart-beta
    title "10,000 durable events — wall time p50 (ms)"
    x-axis ["Hemera Linux", "Hemera Windows", "Node.js (outer)", "Docker (durable run)"]
    y-axis "milliseconds" 0 --> 400
    bar [8.4, 20.2, 35.75, 373.8]
```

```text
10,000 durable events · wall time p50
──────────────────────────────────────────────────────────────────────
Hemera Linux      ▌ 8.4 ms         ████████████████████████████████ 1.19M ev/s
Hemera Windows    █ 20.2 ms        ████████████████████████████████ 496k ev/s
Node.js (outer)   ██ 35.8 ms       ████████████████████████████████ 280k ev/s effective
Docker durable    ████████████████████████████████████████████████ 373.8 ms (~45× slower)
──────────────────────────────────────────────────────────────────────
```

**Read it again:** a warm Docker container takes **362 ms just to start** — more time than Hemera needs to complete **43 full 10,000-event durable runs**.

### Where the 8.4 ms go: inside a Hemera run

| Run phase (10k events, Linux) | Time | What actually happens |
|---|---:|---|
| Enqueue (`send-batch`) | 16.9 ms | durable mailbox append + `fsync` + monotonic sequences |
| **Execute (`run`)** | **8.4 ms** | restore → batch apply → journal `fsync` → atomic snapshot |
| ├─ actor wake-up | **0.267 ms** | no process spawn, no container boot |
| ├─ process 10,000 events | ~5 ms | builtin one-pass `apply_batch` in O(N) |
| └─ durable checkpoint | ~3.0 ms | one journal `fsync` + atomic `meta.json` |
| Effective throughput | **1,194,675 ev/s** | with a 140 KB state for `notes` |
| On-disk footprint (`notes` 10k) | **281 KB** | 140 KB deduplicated blob + 140 KB workspace |

No benchmarks tricks: every run commits durably to `journal.log` with `fsync` and publishes an atomic snapshot. Hemera simply turns **N synchronous commits into one**, while the mailbox itself is already durable.

### Curve #2: sandboxed polyglot workers wake up warm

```mermaid
xychart-beta
    title "Real Python adapter — 10k mixed events (ms, lower is better)"
    x-axis ["Linux cold", "Linux warm", "Windows cold", "Windows warm"]
    y-axis "ms" 0 --> 230
    bar [126.1, 57.4, 211.5, 93.1]
```

| Sandboxed Python worker | Cold | **Warm pool** | Warm throughput |
|---|---:|---:|---:|
| Linux | 126.1 ms | **57.4 ms** | **174,218 ev/s** |
| Windows | 211.5 ms | **93.1 ms** | **107,463 ev/s** |
| Python-in-Docker (cold reference) | 416.7 ms | — | Hemera is **3.3× / 2.0× faster** |

First event pays startup. Every next event hits a warm, already-isolated worker: **~1.5 ms wake on Linux**, **~15–18 ms on Windows**. Same sandbox flags, zero re-spawn tax.

### Curve #3: multi-actor scale without multiplying processes

```mermaid
xychart-beta
    title "100 actors × 100 events = 10,000 durable events (ms)"
    x-axis ["Create 100", "Send 10k", "Run-all 100"]
    y-axis "ms" 0 --> 300
    bar [21.7, 270.8, 102.0]
```

| Operation | Linux | Windows |
|---|---:|---:|
| Create 100 actors in one RPC | **21.7 ms** | 170.6 ms |
| Enqueue 10k events across 100 actors in one RPC | **270.8 ms** | 387.1 ms |
| Run all 100 actors in one RPC | **102.0 ms** (98k ev/s) | 338.3 ms (30k ev/s) |

**One RPC per phase.** No orchestration scripts, no 100 CLI forks, no per-actor process storms.

### Full 10k benchmark scoreboard

| Scenario | Linux | Windows |
|---|---:|---:|
| counter run / send | **8.4 ms** / 16.9 ms | 20.2 ms / 37.9 ms |
| notes 140 KB run / send | **11.7 ms** / 19.2 ms | 24.0 ms / 42.4 ms |
| crash restart (`kill -9` + recovery) | **10.5 ms** | 22.4 ms |
| Python adapter cold / warm | **126.1 / 57.4 ms** | 211.5 / 93.1 ms |
| multi-actor create / send / run | **21.7 / 270.8 / 102.0 ms** | 170.6 / 387.1 / 338.3 ms |
| `notes` data directory | **281 KB** | ~282 KB |

### Head-to-head verdict

| Matchup | Result | Why it matters |
|---|---|---|
| **Hemera vs Docker** | **~45× faster per durable run** (8.4 ms vs 373.8 ms) | Container-per-task is economically and technically absurd for small durable actors |
| **Hemera vs Node.js kernel** | **~4.3× faster end-to-end** (8.4 ms vs 35.8 ms outer wall) | Hemera adds a daemon, RPC, mailbox, recovery and snapshots — and still wins wall time |
| **Hemera vs Python-in-Docker** | **3.3× faster cold start on Linux, 2.0× on Windows** | Polyglot workers without cold container tax |
| **Hemera vs itself, cold → warm** | **126 → 57 ms** for 10k Python events | The warm pool turns startup into near-zero marginal cost |

> **Reproduce it:** `hemera/scripts/bench_10k.py`, `bench_node_runtimes.py`, `bench_docker_windows.py`.
> **Deep dives:** [`hemera/tests/HEMERA_VS_NODE_DOCKER.md`](hemera/tests/HEMERA_VS_NODE_DOCKER.md), [`hemera/tests/BENCHMARK_10K.md`](hemera/tests/BENCHMARK_10K.md).
> **Methodology caveat:** measurements from a shared Intel Core Ultra 7 155U host (WSL2 Ubuntu 24.04 / Windows 11). Docker was measured on the Windows host with Docker Desktop (WSL2 backend) using ephemeral container state and no host volume — a setup that *favors* Docker. Treat numbers as directional, not a formal publication.

---

## 02 · Why now: the persistent agent problem

Agents are becoming long-running coworkers: they plan for hours, wait for human review, call tools, retry, resume. Yet most agent state still lives in RAM, ad-hoc scripts or ephemeral containers. When the process dies or the turn ends, context evaporates. Fixing that today means assembling a distributed stack for something that should be built in.

**Hemera turns “persistent agent state” into an operating-system primitive.**

| Without Hemera | With Hemera |
|---|---|
| State in RAM or loose files | Per-actor `meta.json` + `journal.log` + `mailbox.log`, atomic and recoverable |
| One container/VM per task (~370 ms) | **8.4 ms** for 10,000 durable events |
| Manual retries, duplicated effects | Durable `seq` + replay with no loss/duplicates |
| Cron + queue + DB + orchestrator | Timers, outbox, DLQ and metrics in the same binary |
| Expensive interpreter startup per run | Warm pool of sandboxed workers (57 ms / 10k warm) |
| No crash story | `kill -9` tested: 117/117 crash checks green |

### Built for these jobs

| Use case | Why Hemera fits | Concrete example |
|---|---|---|
| **Long-lived coding agents** | Survives daemon restarts, human review pauses and context changes; owns a workspace | Agent editing a repo for days while keeping plan and progress |
| **MCP servers & tool agents** | Each tool is a cheap actor; thousands fit in MiB of RSS | 100 MCP tools with isolated counters, queues and metrics |
| **Local-first / edge workflows** | Single binary, no K8s/Redis/Postgres; laptop, small VM or air-gapped on-prem | Local ingestion + enrichment + notification pipeline |
| **Sandboxed polyglot workers** | Python/C/Go/Node speak AAP v1 over stdio inside real OS isolation | Python ML/enrichment worker with memory/PID limits and warm pool |
| **Timers, effects & retries** | Durable timers, outbox at-least-once and DLQ without external cron | Reminders, webhooks with retries, deferred jobs |
| **Local continuity / failover** | Async primary→standby replication + POSIX lease/fencing + auto-promotion | Primary box fails; standby takes over with fenced writes |

### When NOT to use Hemera (yet)

- **Hostile multi-tenant workloads needing OCI images/rootfs isolation** — use Docker/Kata/Firecracker/gVisor; Hemera is *process-class* isolation.
- **Full process-memory snapshots (heap, fds, sockets)** — Hemera covers cooperative F0–F2; F3 needs CRIU/root or microVMs.
- **Strong multi-machine consensus** — async replication + POSIX lease/fencing + failover exist; Raft/Paxos does not (yet).
- **Massively parallel CPU-bound compute** — the daemon serializes actor runs; use native worker pools for that.

---

## 03 · How it is built: DevOps-grade engineering

### Architecture at a glance

```mermaid
flowchart LR
    subgraph Clients["Consumers"]
        CLI["hemera CLI"]
        APPS["Apps via JSON-RPC\nUDS / TCP+TLS"]
        STANDBY["Standby / replica"]
    end

    subgraph Hemera["Hemera daemon — single binary"]
        RPC["RPC + streaming\npeer-UID / token / TLS"]
        AUTH["Auth\nstatic · EdDSA · RS256+JWKS"]
        HA["HA gate\nlease + fencing + replication"]
        LIFE["Actor kernel\nrun · run-all · batch\ntimers"]
        FID["Fidelity gate\nF0 · F1 · F2"]
    end

    subgraph Execution["Isolated execution"]
        BUILT["Builtins\nnotes · counter · echo"]
        BOX["hemesandbox\nLinux: ns+seccomp+Landlock+cgroup\nWindows: Job + AppContainer"]
        ADP["Process adapter\nAAP v1 (any language)"]
        POOL["Broker\nwarm pool · timers\ntimers · JWKS · TLS · replica"]
    end

    subgraph Storage["Durable state per actor"]
        META["meta.json\natomic snapshot"]
        JOURNAL["journal.log\ncommit + fsync"]
        MAILBOX["mailbox.log\nevents + seq"]
        BLOBS["blobs/<sha256>\ndedupe + GC"]
        AUX["workspace\ntimers · outbox · dlq"]
    end

    CLI --> RPC
    APPS --> RPC
    STANDBY --> RPC
    RPC --> AUTH --> HA --> LIFE --> FID
    FID --> BUILT
    FID --> BOX --> ADP
    FID -.-> POOL
    LIFE --> META & JOURNAL & MAILBOX & BLOBS & AUX
```

### One run, step by step

```mermaid
sequenceDiagram
    participant C as Client
    participant D as hemerad
    participant A as Actor
    participant S as Durable store

    C->>D: actor.send-batch (10,000 events)
    D->>S: mailbox.log + next_seq + fsync
    D-->>C: queued 10000
    C->>D: actor.run --json
    D->>S: load meta.json + mailbox
    D->>A: restore(state) + deliver_batch
    A-->>D: ack_batch(state, reply, effects)
    D->>S: journal.log commit + fsync (1 per run)
    D->>S: atomic meta.json + SHA-256 blobs
    D-->>C: RunResult { processed, wake, checkpoint, reply }
```

**The design decision that changes everything:** a run performs **one journal `fsync` and one atomic snapshot**, not one synchronous commit per event. The mailbox is already durable; if the daemon dies mid-run, restart replays exactly `seq > last_processed_seq`. Large state is stored once in `blobs/<sha256>` and referenced by hash.

### Actor lifecycle

```mermaid
stateDiagram-v2
    [*] --> SUSPENDED: actor.create
    SUSPENDED --> RUNNING: run / resume / run-all
    RUNNING --> SUSPENDED: checkpoint (generation+1)
    RUNNING --> SUSPENDED: adapter error (event stays pending)
    SUSPENDED --> SUSPENDED: suspend / inspect / outbox / dlq
    SUSPENDED --> [*]: actor.delete

    note right of SUSPENDED
      Events with seq > last_processed_seq
      replay on the next run.
      A crash mid-run recovers when
      the daemon starts again.
    end note
```

### Storage anatomy

```text
<root>/
├─ hemerad.sock / hemerad.addr       local transport (UDS / TCP+token)
├─ adapter-pool.sock / .addr         warm-pool broker
├─ tls.addr                          optional TLS front
├─ replica.addr · repl.log · repl.ack  async primary→standby replication
├─ ha.json · leader.active           POSIX lease/fencing
├─ auth.token / auth.oidc.json      static auth / OIDC JWT
├─ blobs/<sha256>                    deduplicated state (GC via `hemera gc`)
└─ actors/<name>/
   ├─ meta.json                      atomic ActorMeta snapshot
   ├─ journal.log                    append-only commits + fsync
   ├─ mailbox.log                    durable events (monotonic seq)
   ├─ timers.json · outbox.log · dlq.log
   └─ workspace/                     actor files
```

### Isolation without container weight

```mermaid
flowchart TB
    P["Process adapter"] -->|write workspace| OK1["✅ allowed"]
    P -->|write outside| NO1["❌ denied"]
    P -->|read allowlist / read-jail| OK2["✅ allowed"]
    P -->|read outside| NO2["❌ denied"]
    P -->|write rw volume| OK3["✅ allowed"]
    P -->|write ro volume| NO3["❌ denied"]
    P -->|exceed memory / pids| KILL["💥 throttled / killed"]
```

| Platform | Mechanism | Guarantees |
|---|---|---|
| **Linux** | `hemesandbox` | user/mount/pid/net/uts/ipc namespaces, `no_new_privs`, caps drop, seccomp allowlist, rlimits, Landlock write-jail + read-jail allowlist, `--volume` / `--volume-ro`, cgroup v2 memory/pids, `PDEATHSIG` |
| **Windows** | `hemesandbox.exe` | Job Objects (job/process memory, active processes, CPU time, kill-on-close, parent watchdog); opt-in `--appcontainer` with AppContainer profile + workspace ACL + `SECURITY_CAPABILITIES` |
| **macOS** | direct spawn | Compatibility path (UDS + child process); no sandbox, not verified on Apple hardware |

---

## 04 · Everything in the box

| Capability | Status | What you get |
|---|---|---|
| **Durable actors** | ✅ | `create/list/inspect/send/send-batch/run/resume/suspend/delete`, `run-all`, `actors create-batch/send-batch` |
| **Crash recovery** | ✅ | Lossless replay, exactly-once state for deterministic handlers (117/117 `kill -9` checks) |
| **Native builtins** | ✅ | `notes`, `counter`, `echo`; O(N) `apply_batch` |
| **Polyglot adapters** | ✅ | AAP v1 (JSON-lines over stdio), `hello`/`deliver_batch`/`ack_batch`, `emit` → outbox |
| **Warm pool** | ✅ | Linux/Windows broker + native shim; sandboxed workers reused across runs |
| **Durable timers** | ✅ | `actor schedule`, `timers.json`, `tick`, background firing while the daemon is idle |
| **Outbox / effects** | ✅ | Durable at-least-once effects with monotonic ids (`actor outbox`) |
| **Dead-letter queue** | ✅ | `actor deadletter` + `actor dlq` for failed events |
| **Streaming RPC** | ✅ | Requests & replies >256 KiB chunked (`__HEMERA_CHUNKED__`), 300 KB verified |
| **Auth / OIDC** | ✅ | Static token, EdDSA JWT, RS256 with JWKS discovery (`jwks_uri`) |
| **TLS** | ✅ | Optional TLS 1.2+ front (`tls.json`) proxying to the local daemon |
| **Dedupe + GC** | ✅ | Content-addressed SHA-256 blobs; `hemera gc` removes unreferenced blobs |
| **Replication / HA** | ✅ POSIX | Async replica, `flock` leader lease, fencing term, auto-promotion, `E_NOT_LEADER` |
| **Observability** | ✅ | Prometheus/JSON `metrics`, `workers list`, `doctor` |

### Fidelity ladder: how far back can an actor come?

| Level | What survives | Hemera 0.1 |
|---|---|---|
| **F0 logical** | Serialized actor state | ✅ builtins & adapters |
| **F1 workspace** | F0 + workspace files | ✅ |
| **F2 process** | F1 + serializable process state via `quiesce/restore` | ✅ builtins & cooperative adapters (no heap/fds) |
| **F3 memory** | Heap, file descriptors, sockets, in-flight work | ❌ blocked (needs CRIU/root or VM/gVisor) |

---

## 05 · Quickstart: zero to first actor in 60 seconds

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
# Sandboxed Python adapter (AAP)
./hemera --root /tmp/demo actor create py --adapter process \
  --command "python3 $PWD/adapters/python_adapter.py" --fidelity process
./hemera --root /tmp/demo actor send-batch py --file /tmp/ev.tsv
./hemera --root /tmp/demo actor run py --json

# 100 actors in one call
./hemera --root /tmp/demo actors create-batch worker --count 100 --adapter builtin:counter
./hemera --root /tmp/demo actors send-batch eventos-multi.tsv   # actor<TAB>kind<TAB>payload
./hemera --root /tmp/demo run-all --json

# Timers, outbox, DLQ, GC, ops
./hemera --root /tmp/demo actor schedule notas --delay-ms 500 --kind tick --payload '{}'
./hemera --root /tmp/demo tick --run
./hemera --root /tmp/demo actor outbox notas [--clear]
./hemera --root /tmp/demo actor deadletter notas && ./hemera --root /tmp/demo actor dlq notas
./hemera --root /tmp/demo gc && ./hemera --root /tmp/demo doctor
```

Requirements: Linux (WSL2 Ubuntu 24.04 tested) or Windows 11 with Visual Studio Build Tools + LLVM/Clang; native toolchain at `~/blood`. No runtime dependencies beyond libc and the bundled C helpers.

---

## 06 · Verification: measured trust, not marketing trust

| Suite | Result | Coverage |
|---|---:|---|
| Linux integration | **149 / 149** | CLI, RPC, lifecycle, batch, metrics, errors |
| Crash/replay (`kill -9`, exactly-once) | **117 / 117** | mid-run kills, recovery, leases |
| Bench QA Linux | **49 / 49** | latency, throughput, RSS |
| Sandbox Linux | **130 / 130** | namespaces, seccomp, Landlock, cgroups, rlimits |
| Read-jail + volumes | **14 / 14** | read allowlist, `--volume` rw/ro |
| Advanced | **31 / 31** | timers, F2/F3, dedupe, streaming, auth, HA, GC |
| TLS + OIDC RS256/JWKS | **9 / 9** | token validity, aud/exp/kid/signature, TLS + chunked RPC |
| Python AAP adapter | **17 / 17** | protocol, batch, errors, EOF |
| Core unit tests | **26 / 26** | actor logic and utilities |
| Windows core | **27 / 27** | CLI, TCP RPC, security, persistence |
| Windows sandbox helper | **28 / 28** | Job Objects, limits, watchdog |
| Windows AppContainer jail | **5 / 5** | write inside allowed, outside denied |

**602 green checks** across Linux + Windows, plus correct 10k benchmarks on both platforms.

---

## 07 · Radical transparency: limits & blockers

1. **F3 full memory snapshots** — requires CRIU with root or microVM/gVisor; not available in this environment. Cooperative F2 is implemented and verified.
2. **macOS** — no sandbox and no Apple hardware verification; compatibility path only.
3. **OCI images / container volumes** — not implemented (no OCI runtime/root in the environment). Hemera volumes are Landlock path allowlists (`--volume` / `--volume-ro`).
4. **HA** — async replica + POSIX lease + fencing + auto-promotion verified; no multi-machine consensus or Windows HA lease.
5. **Windows AppContainer** — opt-in (`HEMERA_WIN_APP_CONTAINER=1`); interpreters like Python need read/execute ACL for the AppContainer SID.
6. **Prototype 0.1** — built on a pre-alpha native toolchain; not hardened production yet.

---

## 08 · Docs & project map

```text
HEMERA/
├─ README.md                       ← this launch page
├─ docs/
│  ├─ 01–12                        ← Phase 0 research & design
│  ├─ 13-implementation-report.md  ← implementation report (§1–21)
│  └─ 14-code-review.md            ← adversarial code review
└─ hemera/                         ← full runtime
   ├─ src/                         ← daemon, runtime, store, actors, RPC
   ├─ adapters/                    ← Python AAP adapter + warm-pool broker
   ├─ c/                           ← Linux/Windows hemesandbox, hemepool shims, tests
   ├─ scripts/                     ← build, tests, benchmarks
   ├─ tests/                       ← reports and benchmark JSONs
   ├─ comparisons/                 ← comparison kernels
   ├─ docs/REFERENCE.md            ← CLI/RPC/AAP/storage reference
   └─ README.md                    ← detailed engineering guide
```

| Document | What is inside |
|---|---|
| [`hemera/README.md`](hemera/README.md) | Technical guide, CLI, manifests, architecture, limits |
| [`hemera/docs/REFERENCE.md`](hemera/docs/REFERENCE.md) | Flags, RPC methods, AAP v1, storage layout, error codes |
| [`hemera/tests/BENCHMARK_10K.md`](hemera/tests/BENCHMARK_10K.md) | Detailed 10k benchmarks by round (Updates 1–7) |
| [`hemera/tests/HEMERA_VS_NODE_DOCKER.md`](hemera/tests/HEMERA_VS_NODE_DOCKER.md) | Hemera vs Node.js v22 vs Docker |
| [`hemera/tests/COMPARISON.md`](hemera/tests/COMPARISON.md) | Comparisons vs SQLite/Python/Docker |
| [`hemera/tests/PLATFORM_BENCHMARKS.md`](hemera/tests/PLATFORM_BENCHMARKS.md) | Linux vs Windows vs macOS IR |
| [`docs/13-implementation-report.md`](docs/13-implementation-report.md) | Requirements mapping and evolution |
| [`docs/14-code-review.md`](docs/14-code-review.md) | Adversarial review |

---

### Hemera 0.1

**Stop operating a distributed stack to remember what your agents were doing.**

*Persistent actor runtime · open source · built to outlive the process.*

**https://github.com/Ddm140207/Hemera**

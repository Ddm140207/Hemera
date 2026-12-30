# 06 — Proposed Architecture

This document specifies Hemera's single-node architecture (v1) and the extension points for later phases. It reflects the repositioning in `05`: **a portable, fidelity-aware actor kernel, single binary, Linux-first, Blood-native control plane, pluggable isolation backends.**

Every significant choice carries its justification. Choices that were rejected are listed in §15.

---

## 1. Design principles

1. **Correctness of the actor contract before throughput.** At-least-once delivery + idempotent state transitions + explicit effect outcomes beat raw event rate. A fast runtime that double-charges a card is worthless.
2. **The cheapest mechanism that honours the declared fidelity.** Never wake a microVM to deliver a 200-byte event to an actor that only needs logical state.
3. **The kernel is the only language runtime.** Blood owns control-plane logic; isolation is kernel/gVisor/microVM; crypto/TLS is audited external code. No trust is placed in Blood's ownership checker across a security boundary.
4. **Single binary, single data root, single node first.** No external services in v1. Every new external dependency must pay for itself with a measurable requirement.
5. **Explicit degradation over silent weakening.** A guarantee is either met, or the actor stays pending, or the operator opted into a declared fallback that is recorded in the audit log.
6. **Language-neutral contract.** Actor manifest, adapter protocol, checkpoint envelope and wire RPC are specified independently of Blood. The kernel is replaceable.
7. **Observable by default.** Every lifecycle transition, delivery attempt, checkpoint and policy decision emits a metric, a structured log line and (optionally) a trace span.
8. **Fail closed on security; fail visible on availability.**

---

## 2. System context

```
                              ┌────────────────────────────────────────────────────────────┐
  developer / operator        │                         SINGLE LINUX NODE                    │
  ────────────────────        │                                                            │
  hemera CLI / SDK ───┐       │   ┌──────────────────────── hemerad (Blood) ───────────┐  │
  adapters, tools ────┼─ UDS ─┼──▶│ API ─ Registry/Lifecycle ─ Flow (scheduler)          │  │
  HTTP (later) ──▶ proxy      │   │        │            │              │                 │  │
                              │   │   Mailbox/Log   State Engine   Worker Manager          │  │
                              │   │   (SQLite WAL)  (blobs+manif.)  (cells, warm pool)     │  │
                              │   │        │            │              │                 │  │
                              │   │   Effect Journal  Policy/Secrets  Telemetry           │  │
                              │   └────────┼────────────┼──────────────┼─────────────────┘  │
                              │            │            │              │                    │
                              │       ┌────▼────────────▼──┐    ┌──────▼───────┐            │
                              │       │ data root          │    │ cell (hemecell)│  F1/F0  │
                              │       │ hemera.db         │    │ namespaces     │           │
                              │       │ objects/ logs/    │    │ cgroups        │           │
                              │       └────────────────────┘    │ seccomp        │           │
                              │                                 │ rootfs(ro)+ws  │           │
                              │                                 └──────┬─────────┘           │
                              │                                        │ optional F3         │
                              │                              ┌─────────▼─────────┐           │
                              │                              │ gVisor runsc /    │           │
                              │                              │ microVM backend   │           │
                              │                              └───────────────────┘           │
                              └────────────────────────────────────────────────────────────┘
```

**v1 target platform:** Linux x86-64 (kernel ≥ 5.15 for cgroup v2 + `pidfd`; ≥ 6.x recommended), then Linux arm64. macOS/Windows are explicitly out of scope until after 0.2.

---

## 3. Components and boundaries

| Component | Package (proposed) | Language | Owns | Must never |
|---|---|---|---|---|
| **CLI** `hemera` | `pkg/cli` | Blood | Argument parsing, output formatting, client calls, `init` scaffolding | Contain runtime logic or touch the store directly |
| **Wire protocol** | `pkg/wire` | Blood | Framing, request/response envelopes, error codes, version negotiation | Leak Blood types across the boundary |
| **Daemon** `hemerad` | `pkg/daemon` | Blood | Lifecycle, composition of all daemon modules, signal handling, startup recovery | Execute actor code in its own address space (except trusted in-process dev mode) |
| **Actor Registry & Lifecycle** | `pkg/core` | Blood | Actor records, manifest validation, state machine transitions, generation/fencing counter | Perform I/O directly; call scheduler synchronously without persistence |
| **Scheduler (Flow)** | `pkg/flow` | Blood | Runnable queues, priority/fair-share, placement by capability, admission, idle-suspend policy | Trust actor wall-clock estimates; starve low-priority classes |
| **Mailbox & Event Log** | `pkg/mail` | Blood | Durable enqueue, delivery leases, dedupe, DLQ, timers | Deliver an event before its enqueue is durable |
| **State Engine (Memory)** | `pkg/memory` | Blood | Checkpoint manifests, content-addressed blobs, workspace snapshot/restore, GC, integrity | Overwrite an immutable blob; commit without fsync barrier |
| **Worker/Cell Manager** | `pkg/cells` | Blood | Warm pool, cell spawn/reap, sealing, scrubbing, backpressure, accounting | Share a cell between two actors simultaneously |
| **Shield** | `pkg/shield` + `c/shield_shim.c` | Blood + C | Isolation backend trait: `prepare`, `spawn`, `freeze`, `capture`, `release`, `restore` | Implement isolation in Blood or hide backend limits from the scheduler |
| **Policy & Capabilities** | `pkg/policy` | Blood | Manifest capability validation, grants, egress/secret decisions, audit | Let an actor grant itself capabilities |
| **Secret Broker** | `pkg/secrets` | Blood + audited lib | Short-lived credential issuance and injection outside cells | Persist plaintext secrets into actor snapshots |
| **In-sandbox supervisor** `hemecell` | `pkg/cellrt` | Blood (static-ish) | Speaks the actor/adapter protocol inside the cell, launches the actor process, reports quiesce readiness | Hold secrets it wasn't granted; survive its actor as a trusted authority |
| **Adapters** | `pkg/adapters/*` | Python/JS/Blood | Translate a harness/framework into the Actor Adapter Protocol | Become part of the runtime core |
| **SDK** | `sdk/blood` + C ABI header | Blood / C | Actor authoring API (`step`, `Ctx`, effects, timers), local test harness | Expose raw stores or bypass policy |
| **Telemetry** | `pkg/telemetry` | Blood | Prometheus text, structured logs, OTel spans | Block the hot path |

### Package dependency direction (acyclic)

```
wire ─┬─▶ cli
      └─▶ daemon ─┬─▶ core ─┬─▶ mail
                  │         ├─▶ memory ─▶ store(blobs + sqlite)
                  │         └─▶ policy
                  ├─▶ flow ─────▶ core, cells (interface only)
                  ├─▶ cells ────▶ shield (trait), core
                  ├─▶ memory
                  ├─▶ secrets
                  └─▶ telemetry
sdk/blood ─▶ wire, core (types only)        adapters ─▶ adapter protocol spec
```

`pkg/core` defines pure data types and transition functions. `pkg/daemon` wires effects. This makes the lifecycle testable under `blood test --engine vm` without files, processes or sockets.

---

## 4. The Actor Contract

### 4.1 Manifest (`actor.hemera`, TOML subset or Blood data literal; TOML for language neutrality)

```toml
schema = 1

[actor]
name        = "research-agent"        # unique per namespace
runtime     = "blood"                 # "blood" | "process" | "oci" | "wasm" (wasm later)
entry       = "agent.main"            # Blood entry, or command for process/oci
namespace   = "default"

[isolation]
class       = "process"               # "process" (v1) | "gvisor" | "microvm" (later) | "inproc" (trusted dev only)

[fidelity]
require     = "workspace"             # logical | workspace | process | memory
prefer      = "memory"                # optional
fallback    = "workspace"             # optional; must be <= require
on_degrade  = "notify"                # fail | notify | silent

[resources]
cpu_millis      = 500                 # cgroup cpu.max quota
memory_bytes    = 268435456           # 256 MiB
pids_max        = 128
wall_time_s     = 300                 # max contiguous execution before forced yield/checkpoint

[lifecycle]
idle_timeout    = "10m"               # suspend after this with no pending events
max_generations = 8                   # checkpoints retained (GC)

[capabilities]
fs.read         = ["/workspace"]      # paths relative to actor workspace; read-only
fs.write        = ["/workspace"]
net.egress      = ["api.example.com:443", "mcp.internal:8443"]
secrets         = ["EXAMPLE_API_KEY"] # names only; material never enters the cell by default
tools           = ["shell", "http"]

[checkpoint]
protocol        = "hemera.v1"         # for adapter actors
workspace       = "auto"              # auto | manual | none
max_state_bytes = 4194304
```

**Validation rules** (enforced at `actor create`):
- `fallback` cannot exceed `require`; `on_degrade = "silent"` requires `fallback` explicitly present.
- `class = "inproc"` is accepted only with `--allow-trusted` and marks the actor `TRUSTED` in metrics/logs.
- `require = "memory"` with `fallback = "workspace"` is allowed; the degradation event is recorded on every resume where it occurs.
- Unknown keys are rejected (`deny_unknown_fields`), so manifests are forward-compatible only through `schema` bumps.
- The manifest is hashed (`config_digest`); changing it creates a new **revision** of the actor. Running actors keep their old revision until restarted; compatibility of state across revisions is the actor's responsibility (a `state_version` field in the checkpoint envelope).

### 4.2 Actor kinds

| Kind | What executes | Fidelity floor | Adapter needed |
|---|---|---|---|
| **Native Blood actor** | `step(state, event, ctx)` compiled into the `hemecell` binary or a dynamically loaded actor object | F0/F1 (+F3 if hosted in gVisor and snapshot-supported) | No |
| **Process adapter actor** | Arbitrary executable speaking the Actor Adapter Protocol on stdio | F0/F1 | Thin generic adapter or SDK |
| **Framework actor** | Python/JS harness wrapped by an adapter (OpenAI Agents SDK, LangGraph, Claude Agent SDK, MCP server) | F0 (framework checkpoint) / F1 | Yes |
| **OCI actor** (later) | Container image + injected `hemecell` supervisor | F1/F3 | Yes |
| **Wasm actor** (later) | WASI module | F0/F1 | Runtime support |

### 4.3 Native actor programming model (Blood SDK)

```blood
// Illustrative SDK shape, not final syntax.
namespace agent

@derive(std.Json, Copy)
struct State { turns: u64, pending_reply: str }

enum Event { .UserMessage { text: str }, .ToolResult { id: str, body: str }, .Timer { id: str } }

pub fn step(move s: State, ev: Event, mut ctx: Ctx) -> State fails { StepError } {
    match ev {
        .UserMessage { text } => {
            let call = ctx.effect("llm-${s.turns}", ToolCall { tool: "chat", input: text })?  // journaled
            s.turns += 1u64
            s.pending_reply = call.id.clone()
            ctx.emit("tool-request", call)?
            s
        },
        .ToolResult { id, body } => {
            if id == s.pending_reply { s.pending_reply = ""; s.turns += 1u64 }
            s
        },
        .Timer { .. } => s,
    }
}
```

Properties the SDK enforces:
- **State is pure data** (`std.Json` or `bind.Pack`), versioned by `state_version`.
- **No ambient I/O in `step`.** The compiler's `needs` rows forbid file, network, clock and randomness services inside the handler; all non-determinism goes through `ctx.effect`, `ctx.timer`, `ctx.emit`, `ctx.log`. This is enforceable at compile time because Blood tracks services in `needs` clauses.
- **Effects are recorded** with an idempotency key before their result is visible to the handler.
- **Emitted events and resulting state commit atomically** (outbox in the same SQLite transaction as the checkpoint).
- **Hot-path allocations bounded** by `@budget` where practical; linear types for handles inside the SDK.

---

## 5. Storage model and commit protocol

### 5.1 On-disk layout

```
$HEMERA_HOME/  (default ~/.hemera for dev profile, /var/lib/hemera for system profile)
├── meta/
│   ├── hemera.db            # SQLite (WAL, synchronous=FULL): actors, revisions, generations,
│   │                        #   mailboxes, timers, effects, workers, leases, audit
│   └── node.key             # 0600 node identity for local auth tokens (Phase 4: node certs)
├── objects/
│   └── <2 hex>/<2 hex>/<64-hex digest>   # immutable blobs: state, workspace chunks/manifests
├── tmp/                     # staging for blobs and snapshots; cleared on startup
├── cells/                   # ephemeral per-cell dirs: rootfs (ro), upper (workspace), work, run
├── logs/
│   ├── hemerad.jsonl        # structured daemon log (rotating)
│   └── actors/<id>.jsonl    # optional per-actor audit journal (events, transitions, policy)
└── run/
    ├── hemerad.sock         # UDS API
    └── hemerad.pid
```

### 5.2 Why SQLite for metadata and mailbox (v1)

- Single-node v1 has one writer (the daemon); SQLite in WAL mode with `synchronous=FULL` gives atomic multi-row transactions, crash safety with decades of adversarial testing, and no external server.
- One transaction can atomically update: actor record, generation pointer, `last_processed_seq`, outbox rows, timers and mailbox acknowledgements. That is exactly the atomicity the commit protocol needs.
- Implementation options in Blood: `bsqlite` (pure-Blood SQLite reimplementation), `pkg/kv` (pure-Blood LSM), or linking system SQLite via FFI. **Decision deferred to Phase-0 spike #2** with a uniform crash-injection suite; the architecture only requires ACID + WAL + group commit. If `bsqlite` passes, prefer it (no C dependency, Blood-native); if not, system SQLite via FFI is the conservative fallback.
- Throughput: group commit batches concurrent commits into one fsync. Target: ≥ 2,000 durable commits/s on NVMe with 1–5 ms commit latency [H, benchmark in Phase 1]. Events per transaction amortise fsync further.

### 5.3 Blob store

- Immutable, content-addressed (`digest = H(bytes)`), write-temp → fsync → rename → fsync(dir). Blobs are never modified; deletion is GC-only.
- Hash choice: SHA-256 via an audited native library, or BLAKE3 if `std.crypto`/native BLAKE3 is accepted for non-secret integrity uses. **Do not use unaudited Blood implementations for integrity against hostile input.** Hashing is host-side.
- Dedupe is scoped per actor by default (workspace chunks keyed under the actor namespace) to avoid cross-tenant existence side channels; a tenant-level dedupe mode is opt-in.
- Workspace capture (F1): the actor works in an overlay upper dir. At quiesce the host walks the upper dir, chunks files with content-defined chunking (avg 64 KiB), writes new chunks, then writes a **workspace manifest** (`path → [chunk digests], mode, mtime`) as a blob. Incremental snapshots only store new chunks; unchanged files reuse digests. Deletions are represented by the manifest. Sparse files, hard links and xattrs are documented limits in v1 (preserved: mode/owner-in-sandbox/mtime; hard links flattened unless `preserve_links`).
- Restore: materialise the manifest into a fresh upper dir before the cell starts (lazy on first access is a later optimisation).

### 5.4 Checkpoint commit protocol

A checkpoint is a two-phase operation with a single atomic commit point.

```
QUIESCE      actor is frozen (handler idle after event, or cgroup.freeze after wall_time_s)
CAPTURE      snapshot state bytes + workspace manifest; compute digests
WRITE BLOBS  write any new blobs to objects/, fsync each, fsync parent dirs      (pre-commit)
COMMIT       BEGIN IMMEDIATE;
               UPDATE actors SET committed_gen = G, state_digest=…, ws_digest=…, state_version=…
                 WHERE id=? AND committed_gen = G-1;           -- compare-and-swap (fencing)
               INSERT INTO outbox …; UPDATE mailbox/effects/timers …;
               INSERT INTO generations (actor_id, gen, …);
             COMMIT;                                             -- single durability point
RELEASE      release/freeze-kill cell; return it to pool after scrub; emit event
```

- A crash **before COMMIT** leaves generation `G-1` as the committed truth. Orphan blobs are unreachable and later GC'd. The actor recovers at `G-1`; events not reflected in `G-1` are re-delivered.
- A crash **after COMMIT** makes `G` visible; on restart the actor resumes from `G`.
- **No acknowledgement of "suspended" or "event processed" is returned before COMMIT returns.**
- Cooperative actors yield at event boundaries. If a handler exceeds `wall_time_s`, the daemon freezes the cell via `cgroup.freeze` (kernel-level stop) and checkpoints at the boundary; if the actor cannot be quiesced mid-event, the in-flight event is not committed and is re-delivered on resume (at-least-once, dedupe by `event_id`).
- **Fencing:** every worker lease carries `(actor_id, lease_epoch)`. Store writes verify the lease epoch and generation in the same transaction. A stale or partitioned worker cannot commit after a new epoch has been issued.

### 5.5 Generations, retention and GC

- Each committed checkpoint creates generation `G` pointing to `(state_digest, workspace_digest, config_digest, state_version, backend_fingerprint)`.
- Retention: last `max_generations` per actor (default 8) + pinned generations for snapshots/forks.
- GC: mark from reachable manifests and SQLite pointers, sweep unreferenced blobs; runs in the background with a byte budget; never blocks commits.
- Optional encryption at rest (Phase 3): per-actor data key wrapped by a node key from a KMS/TPM or operator-provided key file; uses audited native crypto.

---

## 6. Mailbox, events and timers

**Semantics**

| Property | Guarantee |
|---|---|
| Delivery | At-least-once per actor; handler-level dedupe by `event_id` using the persisted `last_processed_seq` (or adapter-provided dedupe set) |
| Ordering | FIFO per `(src_actor, dst_actor)` and per client connection; no global order guarantee; events carry a monotonically increasing per-actor sequence for diagnostics |
| Enqueue durability | `send` returns success only after the durability point (group commit). An event is never acked before it is on disk |
| Dedupe on send | Optional `idempotency_key` per sender; duplicate keys within the retention window are ignored and return the original event id |
| Backpressure | Per-actor mailbox limits (`max_events`, `max_bytes`); `send` policy: `fail` (default), `block(timeout)`, or `dead_letter`; per-tenant quotas |
| Failure handling | After `max_attempts` (default 5) with exponential backoff, the event moves to the actor's dead-letter queue; `hemera actor dlq` lists/replays/purges |
| Poison isolation | A repeatedly failing event does not block later events unless the actor declares strict FIFO; default is per-event retry with a paused actor flag after N consecutive handler failures |
| Timers | Stored in SQLite (`actor_id, timer_id, fire_at, payload`), fired once at `fire_at`, deduped by `timer_id`; catch-up after downtime fires overdue timers once in `fire_at` order |

**Event envelope** (canonical packed encoding, versioned):

```
Event { event_id, actor_id, seq, kind, payload, src, correlation_id, reply_to,
        created_at, attempt, idempotency_key?, trace_context? }
```

**Actor-to-actor messaging** is host-mediated: `ctx.emit(target, kind, payload)` writes an outbox row inside the same transaction as the actor's state commit. A dispatcher delivers outbox rows to target mailboxes after commit (at-least-once). Self-messages are allowed and are the idiomatic way to continue long work across checkpoint boundaries (yield points).

**Why not a broker:** one node, one writer, SQLite gives durable queues with transactions and no extra process; a general broker would add a dependency, a second durability domain and an operation surface (see non-negotiable #2).

---

## 7. Effects and the effect journal

Tool-using agents perform side effects. Hemera's rule: **effects go through the runtime when they are recorded.**

```
ctx.effect(key, request) -> Result<Response, EffectError>
```

Lifecycle of an effect record:

```
PENDING ──▶ DISPATCHED ──▶ COMPLETED { response_digest }
   │              │
   │              ├──▶ FAILED { error }            (definitive: not executed)
   │              └──▶ UNKNOWN                       (crash/timeout after dispatch, before result)
   └──▶ (replayed from journal if COMPLETED)
```

- Before dispatch, the intent is persisted with the actor's state commit (or immediately before dispatch if the handler yields on it).
- On resume, `COMPLETED` effects are replayed from the journal without external execution. `FAILED` effects return the recorded error. `UNKNOWN` effects are surfaced to the handler through `ctx.unknown_effects()`; the handler chooses: resolve manually, retry with the same idempotency key, or fail the step. The runtime never silently retries an `UNKNOWN` effect.
- The idempotency key is derived from `(actor_id, event_id, effect_index)` unless the handler supplies one; downstream services that honour idempotency keys turn retry into exactly-once.
- For adapter actors (frameworks), effect interception is **opt-in** via SDK shims; the default is the framework's own checkpoint plus workspace. The runtime still exposes `UNKNOWN` semantics to adapters that want them.

---

## 8. Actor lifecycle state machine

```
                 create                       schedule (worker ready)
   ┌─────────┐  ──────▶  ┌──────────┐  ───────────────────────▶  ┌─────────┐
   │ CREATED │           │ RESTORING│ ◀── resume requested ───  │ RUNNING │
   └─────────┘           └────┬─────┘                           └────┬────┘
        │                     │ restore ok                           │ idle_timeout / explicit / pressure
        │ fail                ▼                                      ▼
        │               ┌──────────┐   checkpoint commit    ┌──────────────┐
        └──────────────▶│ FAILED   │◀───────────────────────│  QUIESCING   │
                        └────┬─────┘   quiesce failure      └──────┬───────┘
                             │ retry / delete                     │ capture + commit ok
                             ▼                                    ▼
                        (RESTORING)                          ┌───────────┐
                                                             │ SUSPENDED │◀── RETIRED (tombstone)
                                                             └───────────┘
```

Stable states: `CREATED`, `RUNNING`, `SUSPENDED`, `FAILED`, `RETIRED`.
Transient states: `RESTORING`, `QUIESCING`, `COMMITTING` (never observable as settled; recovered on restart).

**Invariants** (to be model-checked with `pkg/verify`):
- I1: At most one non-expired lease exists per actor (single writer).
- I2: `committed_gen` never decreases and only changes inside a successful COMMIT with a matching lease epoch.
- I3: An actor in `SUSPENDED` has no live cell.
- I4: Every event in `DELIVERED` or `PROCESSING` state without a committed `last_processed_seq` is re-deliverable.
- I5: An actor never resumes on a backend whose fingerprint does not satisfy its declared fidelity policy.
- I6: `RETIRED` actors' blobs and secrets are unreachable and queued for deletion.

**Startup recovery on `hemerad` boot:**
1. Acquire exclusive lock on `$HEMERA_HOME` (single daemon per data root).
2. Kill any surviving cell processes in the `hemerad` cgroup subtree and wait for them (`cgroup.kill`), guaranteeing no orphan writers.
3. Clear `tmp/`.
4. Load actors in transient states: `RESTORING`/`RUNNING` → treat as `SUSPENDED` at `committed_gen` (events re-delivered); `QUIESCING`/`COMMITTING` → `SUSPENDED` at `committed_gen` (the previous commit is the truth); `FAILED` stays for operator action.
5. Rebuild in-memory queues from mailbox rows; reschedule timers; expose readiness.
Recovery is O(actors in transient states) because suspended actors are not touched until an event arrives (lazy).

---

## 9. Scheduler (Hemera Flow)

Single-node scheduling problem: choose which runnable actors execute on which free cells, and which running actors to suspend.

**Inputs:** runnable actors (mailbox non-empty), free/warm cells by isolation class & fidelity capability, per-actor resource requests, priority class (`interactive`, `normal`, `batch`), tenant weights, memory budget, per-tenant concurrency caps, active reservations, last-active time.

**v1 algorithm:**
1. **Admission on wake:** an actor with pending events enters its tenant's runnable queue. If the tenant's active budget or node memory budget is full, the scheduler first suspends the least-recently-active `normal`/`batch` actor (checkpointing if dirty), then admits.
2. **Placement:** pick a compatible worker by `(isolation class, fidelity capability, runtime fingerprint, workspace locality)`. Prefer a warm cell of the exact class; otherwise spawn one if under the class's max cells; otherwise wait or degrade per policy.
3. **Dispatch:** issue a lease `(actor, cell)`; cell restores and processes events until its event batch is empty or `wall_time_s` is reached, then yields.
4. **Fairness:** within a tenant, weighted fair queuing across actors (round-robin over actors with a deficit counter, burst bounded by `quantum` events); across tenants, weighted round-robin by `weight`. Aging prevents starvation of `batch` under sustained `interactive` load (tunable).
5. **Suspend:** background policy checks every tick (e.g. 1 s): actors idle longer than `idle_timeout`, or chosen under memory pressure, are quiesced and committed. Hysteresis: a minimum resident time (`min_resident = 2× idleness threshold or 10 s`) avoids wake/suspend thrash.
6. **Preemption:** only at event boundaries for cooperative actors; `cgroup.freeze` as a backstop when `wall_time_s` expires. Frozen actors are checkpointed only if their fidelity allows a clean boundary; otherwise they are killed and resumed from the last commit (at-least-once).

**v1 deliberately omits:** cross-node placement, global fair-share, GPU scheduling, predictive pre-warming, and gang scheduling. The scheduler interface (`Flow`) is pure enough to test deterministically with virtual time under `blood test --engine vm`.

---

## 10. Cells and the Worker Manager

### 10.1 Cell types

| Cell type | What it is | Isolation | Fidelity | When |
|---|---|---|---|---|
| **Process cell (default)** | One actor execution in a child process inside Linux namespaces, cgroup v2, seccomp | Kernel container boundary (shared kernel) | F0/F1 | v1 |
| **Trusted in-process** | Native Blood actor running on a daemon-owned thread pool | None (same process) | F0 | Dev mode only (`--allow-trusted`), never for untrusted code |
| **gVisor cell** | `runsc` sandbox running `hemecell` + actor | User-space kernel | F0/F1/F3 (snapshot via `runsc checkpoint`) | Phase 2/3 adapter |
| **MicroVM cell** | Kata/Cloud Hypervisor or Firecracker VM | Hardware virtualisation | F1/F3 | Phase 4 adapter, not built by Hemera |

### 10.2 Process-cell sandbox recipe (Linux)

Executed by `shield_shim.c` (clone/fork path; `std.sys.Process` cannot enter namespaces before exec):

1. `clone(CLONE_NEWUSER)` child; parent writes `uid_map`/`gid_map` mapping container uid 0 → host subordinate UID (or daemon-selected unprivileged UID).
2. In child: `unshare(CLONE_NEWNS|CLONE_NEWPID|CLONE_NEWNET|CLONE_NEWUTS|CLONE_NEWIPC|CLONE_NEWCGROUP)`; mount propagation `MS_PRIVATE`.
3. Mount minimal root: read-only bind of actor runtime root (toolchain/rootfs) + fresh `tmpfs` for `/tmp` (`nosuid,nodev,noexec`) + `/dev` minimal (null, zero, urandom, tty) + fresh overlay (`lowerdir=rootfs,upperdir=ws-upper,workdir=ws-work`) for `/workspace` and writable paths; `pivot_root`; unmount old root.
4. `fork()` so the child joins the new PID namespace as PID 1; set `PR_SET_PDEATHSIG(SIGKILL)`; drop all capabilities from bounding/ambient sets; `setresuid/gid` to mapped unprivileged ids; `PR_SET_NO_NEW_PRIVS`.
5. Install seccomp-bpf allowlist (per runtime profile: `native`, `python`, `node`, `shell`), return `ENOSYS`/`EPERM` trap for others; `rlimit` backstops (`NOFILE`, `NPROC`, `CORE=0`, `FSIZE`).
6. Parent moves child PID into `hemerad.slice/cells.slice/<cell>.scope` cgroup with `memory.max`, `memory.swap.max=0`, `cpu.max`, `pids.max`, `io.max` (if available) and `memory.oom.group=1`.
7. `execve` `hemecell` (or the actor's entry) with the control fd (`SCM_RIGHTS` socketpair) inherited; the daemon records `(pid, pidfd, cgroup path, lease_epoch)`.
8. Warm pool: cells are pre-created up to a per-class low watermark, parked on `read(control_fd)`; assignment sends a `RESTORE/RUN` frame over the fd with the state blob attached (via memfd or shared memory) and the workspace upper dir already materialised.

**Networking:** default v1 has no network interface in the cell beyond loopback. External I/O is brokered by the daemon over the control protocol (HTTP proxy over UDS, DNS via daemon) or a veth pair to a per-node egress proxy in Phase 2. This keeps credential injection and egress policy in one place.

**Accounting:** after each run, read `cpu.stat`, `memory.peak`, `pids.peak`, `io.stat`; reset peak on reuse. `cgroup.freeze` provides atomic quiesce for the backstop.

**Scrubbing between actors:** a cell is never reused across actors without a fresh mount namespace, fresh overlay upper, fresh tmpfs, and (preferably) a re-forked process from a pristine template. Cheapest safe policy: **one cell process = one actor activation**; pre-forked, sandbox-initialised processes are the warm pool, not reused sandboxes. The fork itself is sub-millisecond; namespace/mount setup happens before forking the warm pool, and per-assignment work is a fresh rootfs/overlay bind. (Phase-3 optimisation: pooled sandbox templates with `clone3` + fresh namespaces; benchmark before adopting.)

### 10.3 Cell protocol (`hemecell` ↔ `hemerad`)

Length-prefixed JSON frames (v1; bind.Pack in v2) over a `SOCK_SEQPACKET` socketpair:

```
DAEMON → CELL:  HELLO {proto, actor_id, lease_epoch, state_digest, ws_manifest, caps, limits}
CELL → DAEMON:  READY {runtime, fingerprint} | ERROR {...}
DAEMON → CELL:  RUN {events:[…], deadline_ms}
CELL → DAEMON:  CHECKPOINT_REQ {gen, state_len, ws_dirty}      (cooperative yield)
DAEMON → CELL:  CHECKPOINT_OK {gen} | CHECKPOINT_RETRY
CELL → DAEMON:  YIELD {processed_seq, state_bytes, outbox:[…]}  (cell is idle → daemon captures)
CELL → DAEMON:  EFFECT {key, request}      (native actors only; daemon journals + executes or forwards)
DAEMON → CELL:  EFFECT_RESULT {status, body}
DAEMON → CELL:  FREEZE                        (cgroup.freeze applied by daemon; not a protocol message)
CELL → DAEMON:  IDLE | FAILED {code,msg} | EXITED {code}
```

The cell never talks to the store or object directory directly. It receives its workspace already materialised and its state blob passed in memory; on yield it returns state bytes over the socket, and the daemon performs the commit.

---

## 11. Security architecture (Hemera Shield)

### 11.1 Trust boundaries

| Boundary | Trusted side | Untrusted side | Enforcement |
|---|---|---|---|
| Host kernel ↔ cell | Kernel, `hemerad` | All actor code, its tools, adapter processes | namespaces, cgroups, seccomp, capability drop, Landlock (optional) |
| Daemon ↔ store | `hemerad` | — (only daemon opens the data root) | file permissions `0700` on `$HEMERA_HOME`; UDS peer credentials |
| Cell ↔ network | Daemon egress broker / proxy | Cell | no NIC by default; policy-checked broker; DNS pinned |
| Cell ↔ secrets | Secret broker | Cell | credentials never inside cell by default; injected host-side into approved requests; otherwise short-lived tokens via memfd, never checkpointed |
| Actor ↔ actor | — | — | no shared workspace, no shared memory, no lateral network; messaging only through the durable mailbox with policy checks |
| Operator ↔ daemon | Operator | — | UDS peer UID check in v1; mTLS/OIDC for remote API in Phase 4 via external proxy |

### 11.2 Isolation classes and what they promise

| Class | Protects against | Does **not** protect against | Recommended for |
|---|---|---|---|
| `inproc` | Bugs in other actors (separate state); not memory safety | Anything: actor code shares the daemon | Local dev with first-party Blood code only; loudly marked trusted |
| `process` | Misbehaving tools, runaway resources, casual filesystem/network access, privilege escalation attempts inside the container boundary | Targeted kernel exploits, side channels, hostile multi-tenant co-residency on the same kernel | Single-operator servers, on-prem with trusted-ish workloads, dev |
| `gvisor` | Kernel attack surface (user-space kernel), syscall-level isolation | Hardware side channels; extremely niche syscalls | Shared hosts, untrusted model-generated code, F3 needs |
| `microvm` | Kernel exploits (hardware virtualisation), DMA-ish isolation | Firmware/hypervisor bugs; physical side channels | Hostile multi-tenant clouds |

**We will not claim that `process` isolation is safe for hostile multi-tenant workloads.** The docs, CLI output and manifest linter will say so.

### 11.3 Secrets

- The default is **zero secret material in the cell**. Tools that call authenticated APIs go through the egress broker: the actor sends an HTTP request to the broker over the control fd; the broker attaches the credential after policy check; the response returns. This mirrors Agent Substrate's credential-injection design and is the only F3-safe model, because memory snapshots capture everything inside the cell.
- Opt-in `allow_secret_material = true` (for tools that insist on reading a token) delivers a short-lived secret through a memfd at wake, marks the actor **ineligible for F3**, records the decision in the audit log, and redacts it from logs.
- Secrets are never persisted in blobs; the broker stores only secret *names* and resolves material from the operating system's secret service, environment of `hemerad`, or an operator-provided `secrets.toml` with `0600` permissions (dev profile).

### 11.4 Cryptography and TLS policy

- No Blood `std.crypto`/TLS in any path that protects data or authenticates a peer.
- v1 API is local UDS only.
- Remote API (Phase 4): terminate TLS in Caddy/Envoy in front of `hemerad`, or link `libsodium`/`rustls` through a thin audited FFI wrapper. Tokens are random 256-bit values from the OS CSPRNG, hashed at rest with an audited library.

### 11.5 Audit

Append-only audit rows: create/delete, revision change, policy decision (allow/deny with rule id), secret access (name, reason), checkpoint commit, degrade events, DLQ moves, operator overrides. Exportable as JSONL; never contains secret values.

---

## 12. API surface

### 12.1 CLI (v1)

| Command | Behaviour | Exit codes |
|---|---|---|
| `hemera init [--dev] [--root DIR]` | Create `$HEMERA_HOME`, config, example actor; start daemon in dev mode if requested | 0 / 1 |
| `hemera daemon [--foreground]` | Run `hemerad` (systemd unit also provided) | 0 / 1 |
| `hemera actor create <name> [-f actor.hemera]` | Validate manifest, register actor revision (`CREATED`) | 0 / 1 (validation error) / 2 (already exists) |
| `hemera actor run <name> [-e EVENT]` | With no event: run pending work to quiescence. With event: durable send, then wait/timeout | 0 / 1 |
| `hemera actor send <name> -k <kind> [-p JSON]` | Enqueue event, print event id | 0 / 1 |
| `hemera actor suspend <name>` | Request suspend; returns after COMMIT | 0 / 1 |
| `hemera actor resume <name>` | Restore and run pending events; optional `--wait` | 0 / 1 |
| `hemera actor inspect <name> [--json]` | State, generation, fidelity actual vs required, mailbox depth, resource history, last error | 0 / 1 |
| `hemera actor logs <name> [-f]` | Audit/event log stream | 0 / 1 |
| `hemera actor dlq <name> [list\\|replay <id>\\|purge]` | Dead-letter operations | 0 / 1 |
| `hemera actor delete <name>` | Retire, tombstone, purge after GC | 0 / 1 |
| `hemera actor snapshot <name>` / `restore <name> <snap>` | Point-in-time fork/clone (Phase 2) | 0 / 1 |
| `hemera workers list` | Cells: class, state, current actor, resources | 0 / 1 |
| `hemera metrics [--json]` | Fetch Prometheus exposition or JSON snapshot from daemon | 0 / 1 |
| `hemera status` / `hemera doctor` | Node health, kernel features (cgroup v2, userns, seccomp, overlayfs), store integrity | 0 / 1 |
| `hemera state export <name>` / `import` | Portable F0/F1 bundle for moving actors between machines (Phase 2) | 0 / 1 |

All commands support `--json`. Errors are machine-readable (`code`, `message`, `hint`).

### 12.2 RPC (UDS, JSON-RPC 2.0 over newline-delimited frames; versioned)

Core methods: `hemera.version`, `actor.create`, `actor.get`, `actor.list`, `actor.send`, `actor.run`, `actor.suspend`, `actor.resume`, `actor.delete`, `actor.dlq.list`, `actor.dlq.replay`, `actor.snapshot`, `actor.restore`, `workers.list`, `metrics.get`, `doctor.check`, `events.subscribe` (server push for logs/metrics). Every mutating call takes an optional `idempotency_key`. Protocol version negotiated in `hemera.version`; mismatches fail with `E_PROTOCOL_VERSION`.

### 12.3 Actor Adapter Protocol (AAP v1)

For non-Blood harnesses running inside a cell. The adapter is the actor process itself (started by `hemecell`), speaking length-prefixed JSON over stdin/stdout:

```
RUNTIME → ADAPTER   {"t":"hello","protocol":1,"actor_id":…,"state_version":…}
ADAPTER → RUNTIME   {"t":"ready","name":"openai-agents-python","state_version":3}
RUNTIME → ADAPTER   {"t":"deliver","event":{…}}
ADAPTER → RUNTIME   {"t":"ack","event_id":…,"outbox":[…],"timers":[…]}
RUNTIME → ADAPTER   {"t":"quiesce"}                    # no more events will be delivered
ADAPTER → RUNTIME   {"t":"checkpoint","state_b64":"…","state_version":3}
RUNTIME → ADAPTER   {"t":"restore","state_b64":"…"}
ADAPTER → RUNTIME   {"t":"restored"} | {"t":"error","code":…,"msg":…}
RUNTIME → ADAPTER   {"t":"shutdown"}                   # save nothing further; cell will be reaped
```

- The adapter owns all framework-specific logic (agent loop, LLM calls, tool execution).
- The runtime owns workspace materialisation (F1) and the lifecycle; the adapter's `checkpoint` covers F0 framework state.
- Unknown message types are ignored with a warning for forward compatibility; `protocol` is strictly checked.
- Reference adapters planned: `mcp` (wraps an MCP stdio server; state = workspace + optional serialized sessions), `process` (generic JSON-lines), `python` (helper library for custom agents), `openai-agents` / `langgraph` examples in docs.

---

## 13. Observability and testability

**Metrics (Prometheus text, prefix `hemera_`):** `actor_state{state}` gauge; `actor_transitions_total{from,to}`; `wake_duration_seconds{backend,fidelity}` histogram; `checkpoint_duration_seconds{phase}`; `checkpoint_bytes`; `mailbox_depth{actor}` (optional top-k); `mailbox_enqueue_total{result}`; `events_delivered_total`, `events_deduplicated_total`, `events_dlq_total`; `effects_total{status}`; `effects_unknown`; `cells{state,class}`; `cell_spawn_duration_seconds`; `store_commit_duration_seconds`; `blob_gc_bytes`; `degrade_total{actor,from,to}`; `audit_denials_total{rule}`.

**Logs:** JSONL, one event per line, with `ts`, `level`, `component`, `actor_id`, `event_id`, `trace_id`. Per-actor audit log is separate and append-only.

**Traces:** OpenTelemetry spans (daemon-internal and per wake/checkpoint) exported via `pkg/otel` when configured; disabled by default.

**Deterministic testing:**
- `pkg/core`, `pkg/flow`, `pkg/mail`, `pkg/memory` are written as pure state machines over injected services (clock, fs, ids) so they run under `blood test --engine vm` with virtual time and fibers.
- `pkg/verify` models the lifecycle state machine and commit protocol; invariants I1–I6 from §8 are checked over every reachable state.
- Crash injection: a test-only environment variable (`HEMERA_FAULT=<point>:<n>`) makes the daemon `_exit(9)` at numbered durability points (before/after blob write, before/after COMMIT, before ack). A harness runs the same workload across all points and asserts recovery properties.
- The probe already confirmed that Blood packages can compile with a C shim and run deterministic tests; the VM engine ran the generated package's test without Clang.

---

## 14. Deployment topologies

| Profile | How | Backends | Intended use |
|---|---|---|---|
| **Dev (laptop)** | `hemera init --dev && hemera daemon --dev` | `process` or `inproc` (trusted) | Development, tests, demos |
| **Single server** | systemd unit `hemerad.service` with `Delegate=yes` cgroup delegation, data root `/var/lib/hemera`, CLI over UDS (operators in `hemera` group) | `process` (default), `gvisor` optional | Small teams, on-prem, VPS, edge |
| **Hardened node** | Same daemon with `gvisor` as the minimum class policy; kernel lockdown optional; disk encryption | gVisor (F3 capable) | Untrusted model-generated code on shared hosts |
| **Cluster (Phase 4+)** | Multiple `hemerad` nodes behind a sharded router; actor ownership by consistent hashing; leases in a replicated store or etcd/Postgres option | Any registered backend | Only after gates in `10` |

**Node requirements for v1:** cgroup v2 mounted rw with delegated subtree, user namespaces enabled (for rootless) or root daemon, overlayfs or equivalent, `pidfd_open`, seccomp-bpf, kernel ≥ 5.15. `hemera doctor` checks and reports each.

---

## 15. Rejected alternatives and justifications

| Rejected option | Why rejected |
|---|---|
| Build our own hypervisor / container runtime | Mature, far better funded (Firecracker, Cloud Hypervisor, Kata, gVisor). Non-negotiable #3 |
| Build memory snapshotting into Blood | Requires copying/restoring an entire address space, stacks, allocator state, libc/TLS state, fds and sockets. Unsafe across versions, incompatible with FFI and external libraries, and would cap fidelity at what Blood owns. F3 belongs to gVisor/microVM backends |
| Build a memory snapshot using CRIU directly | CRIU restore is fragile across kernels/fds; Agent Substrate needed gVisor or Cloud Hypervisor specifically to get reliable snapshot/restore. CRIU is a forensic tool, not a multi-tenant suspend engine |
| Kubernetes as the v1 control plane | Contradicts the single-binary thesis and repeats Substrate's operational floor; K8s adds seconds-to-minutes latency for actor events |
| gRPC/protobuf between CLI and daemon | Overkill for local UDS; JSON-RPC is debuggable with `nc`/`jq`; binary codec can be added later without breaking semantics |
| A general-purpose message broker (Kafka/NATS/RabbitMQ) | Adds a process, a durability domain and ops burden; SQLite outbox covers single-node needs. Specialised embedded mailbox is sufficient (brief §2F) |
| Pure in-process actor runtime (like atria/pulse) | Cannot isolate untrusted tool execution, cannot reclaim memory transparently, and disappears on daemon crash. Useful only as a trusted dev mode |
| Pure Wasm runtime (Wasmtime/WASI) | Arbitrary agent tools are native binaries/Python/browsers; Wasm has no live-instance snapshot; WASI 0.3 async does not solve persistence |
| Workflow DSL à la Temporal | Competing with mature engines; agents need live tool processes, not deterministic workflows. Effect journal inside actors is sufficient |
| Multiple database options from day one | One store chosen by crash bake-off keeps commit logic and recovery simple; pluggable store is a later refactor if ever needed |
| Microservices for the daemon | Single binary, single writer, single commit domain; split only when a measured bottleneck demands it |

---

## 16. Explicit non-guarantees and documented limits (v1)

- F2 is reserved and has **no backend** in v1. `require = "process"` actors remain pending unless an operator registers a capable backend.
- Workspace snapshot is not atomic with respect to external processes the actor spawns outside its cgroup; all tools must run inside the cell's cgroup.
- `UNKNOWN` effects can occur on crash between external execution and result journaling; the runtime reports them and never hides them.
- At-least-once delivery is the default and only delivery guarantee; exactly-once end-to-end requires idempotent receivers or the built-in effect broker.
- Process isolation is not a hostile multi-tenant boundary.
- No HA in v1: if the node's disk dies, actors die with it unless the operator takes backups of the data root (`hemera backup`, Phase 2).
- Secrets with `allow_secret_material` can appear in memory snapshots; such actors are barred from F3.

---

## 17. Evolution boundaries (what stays stable vs what may change)

| Contract | Stability expectation |
|---|---|
| Actor manifest schema | Versioned (`schema = 1`), additive changes only within a major schema |
| Actor Adapter Protocol | Versioned; strict handshake; backward-compatible within v1 |
| Checkpoint envelope header | Stable: `{format_version, state_version, codec, actor_revision, fidelity, backend_fingerprint}` |
| CLI commands & `--json` shapes | Stable after 0.2, with deprecation windows |
| State store schema | Internal; migratable; not a public contract |
| Wire transport | Internal; public SDK wraps it |
| Scheduler policy | Tunable; not a contract |

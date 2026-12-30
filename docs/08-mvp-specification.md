# 08 — Realistic MVP Specification

**Name:** Hemera 0.1 "Lamp" (first light)
**Scope:** single-node, Linux x86-64, Blood-native actor runtime with process isolation, app+workspace checkpoints (F0/F1), suspend/resume, crash recovery, CLI and metrics. No cluster, no memory snapshots, no TLS, no GUI.
**Why this scope:** it is the smallest build that demonstrates the repositioned differentiation (fidelity contract, single binary, polyglot adapter, honest recovery) and falsifies the biggest risks (Blood viability, crash consistency, usability) in ~3 months with 2–3 engineers.

---

## 1. Target user and jobs

| User | Job to be done | MVP evidence it works |
|---|---|---|
| **MCP server operator** (primary) | "Run a dozen MCP servers on one small box; they should be idle at zero cost, wake on a tool call, keep their files, and come back after reboot" | `examples/mcp-hub`: 10 MCP servers registered as actors; `hemera actor send files.read ...` wakes one in <100 ms; kill daemon → all still registered after restart |
| **Developer building a Blood agent** (primary) | "Write an agent as a state machine; I want it to survive crashes and laptop sleep without writing persistence code" | `hemera init` template; `blood test` runs the actor locally; `hemera actor run`; kill -9 daemon; `hemera actor resume` continues |
| **Solo operator / small team** (primary) | "One binary, one directory, systemd unit; no Docker daemon, no Kubernetes, no Postgres" | Install tarball, `hemera init`, `systemctl start hemerad`; `ldd hemerad` shows only libc |
| **Evaluator / contributor** (secondary) | "Show me this is real" | Public repo, reproducible demo script, benchmark script, crash-injection report |

---

## 2. Functional requirements and acceptance criteria

Each requirement is testable. "MUST" is release-blocking; "SHOULD" is expected; "MAY" is stretch.

### 2.1 Installation and lifecycle

| ID | Requirement | Acceptance test |
|---|---|---|
| FR-1 | `hemera` and `hemerad` ship as one archive (two binaries) for Linux x86-64; no runtime dependencies beyond libc and the kernel | Fresh Ubuntu 24.04 container: extract, `./hemera doctor` reports ready; `ldd` shows only libc/ld |
| FR-2 | `hemera init [--dev]` creates a data root (`~/.hemera` or `--root`) with config, store and an example actor | `hemera init && hemera actor list` shows the sample; second run is idempotent |
| FR-3 | `hemerad` runs in foreground or as a systemd `Type=simple` unit with `Delegate=yes`; exclusive data-root lock prevents two daemons | Starting a second daemon fails with `E_LOCKED`; `systemctl start/stop` clean |
| FR-4 | Graceful shutdown on SIGTERM: stop admitting, quiesce/commit or safely abandon running actors at last commit, exit within 5 s | Test: `kill -TERM` while 50 actors run; all are `SUSPENDED` or recoverable at last commit; exit 0 |

### 2.2 Actor definition and CLI

| ID | Requirement | Acceptance test |
|---|---|---|
| FR-5 | `hemera actor create <name> -f actor.hemera` validates manifest, registers revision, returns `CREATED` | Invalid field → exit 1 with field path; unknown key rejected; duplicate name → exit 2 |
| FR-6 | Actors are addressable by human name within namespace; internal id is 128-bit random (ULID-like) | `inspect` shows both; rename not supported in MVP |
| FR-7 | `hemera actor run <name> [--event kind --payload JSON] [--wait]` runs pending work to quiescence; with `--event` enqueues durably and wakes | Returns after events processed and actor idle; exit 0; event visible in `inspect` |
| FR-8 | `hemera actor send <name> --kind K --payload JSON` enqueues durably (after fsync) and returns event id | `kill -9` immediately after send returns; after restart event is delivered exactly once at handler level |
| FR-9 | `hemera actor suspend <name>` returns only after checkpoint commit; no cell remains | `inspect` → `SUSPENDED`, generation increased if state/workspace changed; `workers list` shows no actor |
| FR-10 | `hemera actor resume <name> [--wait]` restores from committed generation and processes pending events | State observed equals checkpoint; pending events delivered |
| FR-11 | `hemera actor inspect <name> [--json]` shows state, required/actual fidelity, generation, mailbox depth, timers, last error, resource totals | JSON matches schema in docs; includes `fidelity.required`, `fidelity.actual`, `fidelity.degraded_count` |
| FR-12 | `hemera workers list [--json]` shows cells: type, state, actor, cpu/memory limits | During active actor: one busy cell; after suspend: none busy |
| FR-13 | `hemera metrics [--json]` returns Prometheus text with the metric set in `06` §13 | `curl`-free; parseable by a Prometheus text parser |
| FR-14 | `hemera actor logs <name>` shows audit/event history; `hemera actor dlq` lists/replays/purges dead letters | Poison event after N attempts appears in DLQ; replay works |
| FR-15 | `hemera actor delete <name>` retires; state/workspace blobs become unreachable and are deleted by GC | `inspect` → `RETIRED`; after GC `objects/` no longer contains its digests |

### 2.3 Actor runtime semantics

| ID | Requirement | Acceptance test |
|---|---|---|
| FR-16 | Native Blood actors implement `step(state, event, ctx)`; state is JSON or Pack serialisable; SDK compiles under Blood 0.0.27 | Template actor builds with pinned toolchain; `hemera actor run` executes it |
| FR-17 | Handlers cannot perform ambient I/O: file, network, clock, randomness come only through `ctx`; enforced by Blood `needs` rows in the SDK API | Compile-fail test: using `std.sys.Fs` inside `step` is rejected |
| FR-18 | **Durable events:** at-least-once delivery; persisted `last_processed_seq` suppresses redelivery of already-processed events after recovery | Fault injection: deliver, crash before checkpoint, resume → handler sees event, state transition applied once due to dedupe rule; test documents exact semantics |
| FR-19 | **Per-actor FIFO:** events from the same sender/client are processed in order; per-actor single-writer | Two senders × 1,000 events; per-sender order preserved; no concurrent handler for one actor |
| FR-20 | **Atomic outbox:** events emitted by a handler are sent only if the handler's state commit succeeds | Crash before commit: emitted event not delivered; after commit: delivered |
| FR-21 | **Timers:** `ctx.timer(id, fire_at, payload)` durable, fires once, survives restart; overdue timers fire after recovery | Set timer 2 s ahead, suspend, restart, wait → event delivered once |
| FR-22 | **Idle auto-suspend:** actor with no pending events suspends after `idle_timeout`; default 10 min, configurable, `0` disables | With 2 s timeout: state moves RUNNING → SUSPENDED; cell released; CPU zero |
| FR-23 | **Effect journal:** `ctx.effect(key, request)` persists intent/result; completed results replay without re-execution; unknown outcome surfaced | Mock tool: crash after external call before result recorded → on resume `ctx.unknown_effects()` includes it; no silent retry |
| FR-24 | **Fidelity declaration and degradation:** manifest `require`/`fallback`/`on_degrade` enforced; actual level shown in `inspect` | Request `memory` with no F3 backend: `fail` stays pending with error; `notify` runs at `workspace` and increments `degrade_total` |
| FR-25 | **Limits:** `cpu_millis`, `memory_bytes`, `pids_max`, `wall_time_s` enforced; exceeding memory kills cell (OOM) and actor recovers per policy; runaway handler frozen and killed at wall limit | Allocate 2× memory limit → cell OOM, actor `FAILED`/retried, daemon healthy; infinite loop hits wall limit |

### 2.4 Adapters and polyglot execution

| ID | Requirement | Acceptance test |
|---|---|---|
| FR-26 | Generic **process adapter**: any executable speaking AAP v1 (JSON-lines over stdio) runs as an actor with F0 (adapter checkpoint) + F1 (workspace) | Python example adapter (≈150 lines) echoes events, checkpoints a counter, survives suspend/resume |
| FR-27 (SHOULD) | **MCP adapter**: launch an MCP stdio server; each MCP `tools/call` maps to an event and returns the result; server process is suspended with the actor | Real open-source MCP server (e.g. a filesystem or notes server) runs, suspends, wakes, answers tool call |
| FR-28 (MAY) | OpenAPI/HTTP ingress for sending events (local UDS only in v0.1; TCP behind reverse proxy later) | Not required for 0.1 gate |

### 2.5 Security baseline

| ID | Requirement | Acceptance test |
|---|---|---|
| FR-29 | Process cells run in user, mount, PID, net, UTS, IPC namespaces; cgroup v2 limits; all capabilities dropped; `no_new_privs`; seccomp allowlist; read-only rootfs; writable workspace only | `cat /proc/self/status` inside cell shows Seccomp=2, CapEff=0; writing outside workspace fails; `unshare`/`mount`/`ptrace` blocked; network absent |
| FR-30 | Each cell uses a distinct unprivileged host UID mapping; actors cannot read another actor's workspace or state files | Attempt from cell A to read cell B's host files fails (permissions + mount namespace) |
| FR-31 | Secrets are not present in cells by default; egress is denied by default; `hemera doctor --security` reports the active profile honestly | Cell cannot open external sockets; manifest `net.egress` alone does not open a raw socket in 0.1 (brokered HTTP MAY be deferred) |
| FR-32 | `--allow-trusted`/`class=inproc` is clearly marked and excluded from default paths | `inproc` manifest without flag is rejected; `inspect` shows TRUSTED badge |

### 2.6 Durability and recovery

| ID | Requirement | Acceptance test |
|---|---|---|
| FR-33 | **Actor crash** (handler exits/traps): in-flight event retried up to `max_attempts`; state from last commit; daemon unaffected | Kill actor cell mid-handler ×100 → daemon healthy, actor recovers, no lost committed state |
| FR-34 | **Daemon crash** (`kill -9`): no orphan cells survive; on restart every actor is recovered at its committed generation; no acked event lost | Crash-injection harness across durability points; after restart: all acked events either reflected in state or still queued; zero duplicate applied transitions |
| FR-35 | **Host reboot** (clean or hard): same as daemon crash after restart; store passes integrity check | `hemera doctor` after reboot; workload continues |
| FR-36 | **Backup/export** (SHOULD): `hemera state export <name>` writes a portable bundle (manifest + state + workspace manifest/blobs); `import` recreates actor | Export on node A, import on node B (same arch), actor resumes |

### 2.7 Developer experience

| ID | Requirement | Acceptance test |
|---|---|---|
| FR-37 | `hemera init --dev` scaffolds an example native actor with a test; `blood test` runs the actor's step logic without a daemon | New user follows README and reaches a passing test in < 60 s |
| FR-38 | Errors are actionable: stable `code`, message, hint; `--json` shape documented | Snapshot tests for the 20 most common errors |
| FR-39 | Docs: README, quickstart, CLI reference, manifest reference, adapter protocol spec, threat model, "what fidelity means" page | Docs build; every CLI command in docs exists (`hemera --help` drift test) |
| FR-40 | `examples/` includes: notes MCP server actor, Blood counter agent, Python adapter agent, crash-recovery demo | All examples run in CI on Linux x86-64 |

---

## 3. Non-functional requirements (MVP targets — hypotheses validated in `09`)

| Area | Target (single node, reference machine: 8 vCPU, 32 GB, NVMe, Ubuntu 24.04, kernel 6.8) |
|---|---|
| Idle overhead | Suspended actor: 0 CPU, no cell; metadata ≤ 1 KB + state; daemon steady RSS ≤ 15 MB + ≤ 2 KB per idle actor registered |
| Native F0/F1 wake | p50 ≤ 20 ms, p95 ≤ 100 ms for ≤ 64 KB state, warm cell; ≤ 250 ms p95 with 1 MB state |
| Checkpoint | ≤ 10 ms p95 for ≤ 64 KB state, no workspace changes; workspace 10 MB ≤ 250 ms p95 warm |
| Throughput | ≥ 1,000 durable events/s and ≥ 500 wake/s simple native actor, batched; single sustained actor ≥ 10k events/s in-process |
| Capacity | 10,000 registered actors on 8 GB node; 100,000 on 32 GB with ≤ 64 KB state each (idle) |
| Recovery | Daemon restart with 10,000 suspended actors: ready ≤ 1 s; first wake ≤ 100 ms; no eager restore |
| Build | Cold build of Hemera release from clean checkout on pinned Blood ≤ 5 min (probe: Hello 1.3 s, full project unknown) |
| Binary size | `hemerad` + `hemera` ≤ 15 MB total stripped (probe: 154 KB hello + std pulled in; expected a few MB) |

---

## 4. Explicitly out of scope for 0.1

- Multi-node scheduling, replication, HA, consensus, remote workers.
- F2 process checkpoint, F3 memory snapshots, gVisor/microVM backends (interface exists; no implementation required to ship 0.1).
- OCI image building/pulling, Kubernetes integration, HTTP/TCP public API, TLS, OIDC, RBAC beyond UDS peer UID.
- Windows/macOS, arm64 packaging (code must compile for arm64 in CI; release optional).
- Wasm actors, GPU actors, browser actors.
- Encryption at rest, per-tenant dedupe, quota billing.
- A web UI, TUI, hosted service, marketplace.
- Egress proxy with credential injection (design exists; 0.1 enforces default-deny network and documents that authenticated tools must run with `--allow-egress` in dev mode or wait for 0.2).
- Framework adapters beyond the generic process adapter and MCP (OpenAI Agents SDK, LangGraph, Claude examples are post-0.1).

---

## 5. Demo script (the MVP must make this boring)

```bash
# 1. Install (tarball) and initialise
tar -xzf hemera-0.1.0-linux-x86_64.tar.gz && export PATH="$PWD/hemera/bin:$PATH"
hemera init --dev && cd my-agents

# 2. A native Blood actor
cat > actors/notes.hemera <<'EOF'
schema = 1
[actor]
name = "notes"
runtime = "blood"
entry = "notes.main"
[fidelity]
require = "workspace"
on_degrade = "fail"
[lifecycle]
idle_timeout = "5s"
EOF
hemera actor create notes -f actors/notes.hemera

# 3. Send work, watch state and generation
hemera actor send notes --kind add --payload '{"text":"remember the milk"}'
hemera actor send notes --kind add --payload '{"text":"buy blood oranges"}'
hemera actor run notes --wait
hemera actor inspect notes
#   state: {"notes":[...]}  generation: 3  status: SUSPENDED  fidelity: required=workspace actual=workspace

# 4. Kill the daemon hard; bring it back
pkill -9 hemerad; hemera daemon &
hemera actor inspect notes          # still SUSPENDED, generation 3
hemera actor send notes --kind list --payload '{}'
hemera actor run notes --wait        # prints both notes; workspace files intact

# 5. Polyglot adapter (Python MCP-like server) — suspend and wake on call
hemera actor create py-adapter -f examples/python/agent.hemera
hemera actor send py-adapter --kind tool_call --payload '{"name":"counter","args":{"add":7}}'
hemera actor suspend py-adapter && hemera actor resume py-adapter --wait
```

A recorded terminal cast and a `demo.sh` script are release artifacts.

---

## 6. Release criteria (0.1 gate)

**Must all be true:**
1. FR-1..FR-25, FR-29..FR-35 pass in CI on Ubuntu 24.04 (kernel 6.8 and 6.14) and in a container-based VM harness.
2. Crash-injection suite: 10,000 runs across all durability points with zero violations of the invariants in `06` §8.
3. Lifecycle model passes `pkg/verify` exhaustive/model-checked checks.
4. Reference-machine performance report published with raw data; targets in §3 met or deviations documented in the release notes.
5. Two external design partners (not project authors) complete the quickstart unaided and run one non-trivial actor for a week.
6. Threat model, "what fidelity means", and "process isolation is not hardened multi-tenancy" docs published.
7. No open severity-1 security findings; C shim passes ASan/UBSan and its confinement test suite.
8. `hemera doctor` honestly reports disabled kernel features and `hemerad` refuses to start without required isolation primitives (fails closed).

**Nice to have (not blocking):** MCP adapter (FR-27), export/import (FR-36), arm64 release, egress broker prototype.

---

## 7. Delivery plan (summary; details in `10`)

| Milestone | Weeks | Content |
|---|---|---|
| M0 Phase 0 completion | 1–2 | Blood spikes (store bake-off, sandbox shim, daemon skeleton, deterministic tests) → go/no-go |
| M1 Skeleton | 3–4 | wire + CLI + daemon + store + manifest validation + create/list/inspect |
| M2 Execution | 5–7 | cells + sandbox shim + native actor SDK + events/mailbox + run/send |
| M3 Durability | 8–10 | checkpoints F0/F1, workspace snapshots, suspend/resume, commit protocol, fencing, recovery |
| M4 Recovery & hardening | 11–12 | crash injection, timers, DLQ, effects, auto-suspend, limits, metrics, docs |
| M5 0.1 release | 13 | design-partner validation, benchmark report, public launch |

---

## 8. What we deliberately postpone even if asked

| Request | Response | Earliest phase |
|---|---|---|
| "Run this Docker image" | Use the process adapter inside a prepared rootfs in 0.1; OCI images later | Phase 3 |
| "Resume this Python process with its heap" | Use framework checkpoint + workspace (F1); F3 via gVisor adapter | Phase 3 |
| "Run on 20 servers" | One bigger server; distributed work gated | Phase 4 |
| "Expose an HTTP API to the internet" | UDS only in 0.1; reverse-proxy sidecar or wait | Phase 2/4 |
| "Run untrusted customer code from hostile tenants" | Use `gvisor` class when available; `process` class is documented as not hardened for that | Phase 3 |
| "Windows/macOS support" | Linux only | post-0.2 |

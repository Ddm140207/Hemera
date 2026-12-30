# 10 — Implementation Roadmap

Assumptions: **2–3 engineers** (one systems/Blood lead, one runtime/storage engineer, one product/DX/adapter engineer, ideally one of them fluent in kernel primitives) plus part-time design/security advice. Calendar ranges are estimates with medium confidence; gates, not dates, authorise the next phase. Every phase ends with a written decision note.

The brief's phases map one-to-one; the content is re-sequenced so that the differentiators (fidelity contract, single binary, crash-safe F0/F1) land before any distributed work.

---

## Phase 0 — Technical validation (2 weeks, partly complete)

**Goal:** prove or disprove that Blood can host a crash-safe single-node actor kernel, and lock the sandbox recipe.

| Work item | Output | Status in this package |
|---|---|---|
| P0.0 Competitive & feasibility research | This blueprint (`01`–`11`) | **Done** |
| P0.1 Blood toolchain pinned; hello/probe build with stock Clang | CI job building `hemera-probe` on Ubuntu 24.04 with pinned Blood 0.0.27 | Partly done (probe built with user-space sysroot; stock clang needs verifying) |
| P0.2 Store bake-off: `bsqlite` vs `pkg/kv` vs system SQLite via FFI under `kill -9` ×10k | Decision note with crash tests, throughput, recovery time | **Open** |
| P0.3 Sandbox shim v0: clone/unshare/uid_map/pivot_root/cgroup/seccomp/exec | `c/shield_shim.c` + confinement test suite; `hemecell` stub | **Open** (probe shows namespaces work; strict seccomp test needs revisiting) |
| P0.4 Daemon skeleton: UDS JSON-RPC, 1k connections, clean restart | `hemera-probe-daemon` benchmark | **Open** (probe shows FFI/threads/JSON work) |
| P0.5 Deterministic test scaffolding: `pkg/verify` lifecycle model; `--engine vm` run | Model file + test harness | **Open** |
| P0.6 Freeze/workspace spike: `cgroup.freeze` + overlay upper capture of 10 MB/100 MB | Numbers for H5/H6; fidelity feasibility | **Open** |
| P0.7 Adapter framing spike: Python process speaking AAP v1 | 100-line echo/checkpoint adapter | **Open** |
| P0.8 Go/No-Go review | Written memo: Blood kernel, store choice, shim design, risk re-score | **Gate A** |

**Gate A criteria:**
- Store bake-off passes crash tests with zero lost committed records and recovery ≤ 100 ms on 100 MB.
- Sandbox shim runs a process inside namespaces + cgroups + seccomp, with confinement tests green.
- Daemon skeleton survives 24 h soak and restart.
- No Blood blocker that cannot be worked around or forked within 4 weeks.

**If Gate A fails on Blood:** continue with Rust for `hemerad` behind the same Actor Contract; keep Blood for CLI/SDK if it still builds cleanly. Do not burn more than 4 weeks on workarounds.

---

## Phase 1 — Minimal runtime (6 weeks)

**Goal:** the 60-second demo exists: create an actor, execute it, suspend it without losing identity, resume it.

| Work item | Deliverable |
|---|---|
| P1.1 Wire + CLI + config | `hemera init/daemon/actor create/list/inspect/run/suspend/resume/workers/metrics` |
| P1.2 Store integration + actor registry | SQLite schema, migrations, generation pointers, manifest validation, revisions |
| P1.3 Cell manager + warm pool | process cells per `06` §10, cgroup accounting, OOM/wall-time handling, cell scrub |
| P1.4 Native Blood actor SDK v0 | `step(state, event, ctx)`; `emit`, `timer`, `log`; JSON state codec; template project |
| P1.5 Mailbox + durable send + per-actor FIFO + DLQ | SQLite-backed queue with group commit; `send/run` semantics; retries |
| P1.6 Basic persistence | F0 state checkpoint at yield/suspend; F1 workspace upper capture (full, non-incremental) |
| P1.7 Metrics + logs | Prometheus text endpoint, JSONL logs, per-actor audit log |
| P1.8 Example actors | notes/agent demo, Python generic adapter (AAP v1), MCP adapter first cut |
| P1.9 Design-partner programme | 5–10 MCP/coding-agent/Blood developers using weekly builds |

**Gate B (end of Phase 1):**
- Demo from `08` §5 runs end-to-end on a clean Ubuntu 24.04 machine.
- `blood test` suite + deterministic lifecycle model green; C shim confinement tests green.
- 5 external design partners have created at least one actor; time-to-first-actor < 60 s (median, observed).
- Blood bump lane has absorbed at least one upstream release without > 2 days of work.

---

## Phase 2 — Persistence and recovery (6 weeks)

**Goal:** Hemera keeps its promises under crashes. This is the trust-making phase.

| Work item | Deliverable |
|---|---|
| P2.1 Commit protocol final form | Two-phase checkpoint, generation CAS, lease epochs, fencing; startup recovery + orphan-cell kill |
| P2.2 Incremental workspace snapshots | Content-defined chunking, manifests, dedupe per actor, restore verification |
| P2.3 Effect journal | `ctx.effect` durable records, replay, `UNKNOWN` surfacing, `ctx.unknown_effects()`; idempotency keys |
| P2.4 Atomic outbox | Outbox rows in same transaction; dispatcher with at-least-once delivery + dedupe |
| P2.5 Timers + durable timer wheel | Catch-up after downtime, dedupe by timer id |
| P2.6 Crash-injection harness | Fault points across blob write, fsync, SQL COMMIT, ack; 10,000-run matrix in CI |
| P2.7 Export/import + backup | Portable actor bundle (`state export/import`), `hemera backup` for the data root |
| P2.8 Retention + GC | `max_generations`, mark/sweep with budget, GC metrics |
| P2.9 Fault-injection report | Public, reproducible correctness report |

**Gate C (end of Phase 2):**
- H10: 10,000 fault-injected runs, zero lost acked events, zero duplicate committed transitions, zero orphan cells.
- Export on machine A → import on machine B → actor resumes from state.
- One design partner runs a non-trivial actor in daily use for two consecutive weeks with at least one real reboot and reports no data loss.
- Security self-review of shim + secrets completed; external review booked for Phase 3.

---

## Phase 3 — Resource efficiency and hardening (5 weeks)

**Goal:** the economics and the isolation story become real.

| Work item | Deliverable |
|---|---|
| P3.1 Scheduler v1 | Runnable queues, priority classes, tenant weights, aging, admission by memory budget, LRU suspend under pressure, hysteresis |
| P3.2 Auto-suspend + warm-pool tuning | Idle policies, pool low/high watermarks per isolation class, cold-start measurements |
| P3.3 Density work | Registration of 100k suspended actors, lazy loading of mailbox/actor records, daemon memory audit; H8/H15 |
| P3.4 Shelter: gVisor backend adapter (optional, evidence-driven) | `isolation = "gvisor"` process adapter invoking `runsc` without snapshot first; then F3 `MEMORY` checkpoint/restore if users pull; backend fingerprint validation; degradation tests |
| P3.5 Shield hardening | seccomp profiles per runtime, Landlock optional, UID mapping isolation, secret broker v1 (host-side injection), egress broker design/prototype |
| P3.6 External security review | Scope: C shim, cell recipe, secret handling, store parsers; publish summary |
| P3.7 Benchmark report v1 | H1–H9, H14, H15 with raw data; baseline comparisons on identical hardware |
| P3.8 Soak + soak-fix | 24 h and 7-day W10 runs; leak/fragmentation fixes |
| P3.9 Public 0.1 release | Install archive, docs site, examples, demo video, changelog, signed checksums |

**Gate D (end of Phase 3):**
- Density: 100k idle actors on 32 GiB node within H8/H15 targets (or documented deviation).
- Benchmark report published with reproducible harness.
- Security review findings resolved or explicitly accepted with documentation.
- ≥ 10 external users (not counting authors) running Hemera weekly for ≥ 4 weeks.
- **Decision point on F3:** only if ≥ 3 users require it and gVisor adapter meets H12 within 2×, keep building F3; otherwise document Substrate/E2B as recommended F3 backends and stay F0/F1.

---

## Phase 4 — Production architecture / distribution (8+ weeks, conditional)

**Explicit precondition (non-negotiable #5):** Gate D met, plus at least 3 users with a concrete multi-node requirement that a bigger single node cannot satisfy, plus a written distributed design reviewed against the "no premature distributed architecture" principle.

| Work item | Deliverable |
|---|---|
| P4.1 Distributed design document | Ownership model, placement, actor directory, lease/fencing across nodes, failure detectors, storage replication options; rejected alternatives recorded |
| P4.2 Multi-node control plane | Nodes register; actors owned by a node (consistent hashing / range leases); router resolves or forwards actor requests; actor migration via export/import or shared object store |
| P4.3 Network isolation + egress gateway | Per-actor network policy, DNS pinning, credential-injecting egress proxy, audit |
| P4.4 AuthN/AuthZ | Remote API via mTLS/OIDC behind audited proxy; per-namespace RBAC; token hashing |
| P4.5 Observability | OTel traces/metrics/logs export; SLO dashboards; alert rules |
| P4.6 Fault tolerance | Node failure → actors reassigned from last committed generation; split-brain fencing; chaos tests |
| P4.7 Security audit | Full threat-model audit before any "production" label |
| P4.8 Kubernetes integration (optional) | Helm chart / operator for node provisioning only; no dependency for single-node users |
| P4.9 F3 backends as users require | Cloud Hypervisor/Kata or Firecracker adapter; possibly an Agent Substrate adapter |

**Gate E:** multi-node correctness under partition/duplicate-lease fault injection; no actor gets two live writers; documented RPO/RTO; security audit passed.

---

## Phase 5 — Ecosystem adoption (continuous from Phase 1)

| Work item | Deliverable | Start |
|---|---|---|
| P5.1 Blood SDK ergonomics | `hemera` package on Blood package index; templates; `hemera dev` watch/reload loop | Phase 1 |
| P5.2 Adapter SDKs | Python (`hemera-adapter` pip package), JS/TS, Go (later); AAP v1 conformance test suite | Phase 2 |
| P5.3 Framework examples | OpenAI Agents SDK, LangGraph, Claude Agent SDK, MCP, custom Python/JS, Wasm actor example | Phase 2–3 |
| P5.4 Docs and guides | "What fidelity means", "From crontab to actor", "Hosting MCP servers on one box", "Migrating from X", architecture explained | Phase 2+ |
| P5.5 Reproducible benchmarks + comparison pages | Harness, raw data, honest comparisons vs Substrate, E2B, Rivet, Docker | Phase 3 |
| P5.6 Community | GitHub Discussions, issue labels, good-first-issues, ADR log, monthly community call; RFC process for Actor Contract changes | Phase 1+ |
| P5.7 Distribution | Signed tarballs, install script, Homebrew/AUR packages (community), Docker image for demo, systemd unit, deb/rpm | Phase 3 |
| P5.8 Governance | Public roadmap, CONTRIBUTING, security policy, code of conduct; later a foundation donation decision | Phase 3+ |

---

## Timeline summary

| Month | Phase | Milestone |
|---|---|---|
| 1 (weeks 1–2) | 0 | Gate A: store choice, shim, skeleton, Blood Go/No-Go |
| 1–2 (weeks 3–8) | 1 | Gate B: demo + design partners |
| 3 (weeks 9–14) | 2 | Gate C: crash-consistency proven |
| 4 (weeks 15–19) | 3 | Gate D: public 0.1, density, benchmark report, security review |
| 5–6 (weeks 20–27+) | 4 (conditional) | Gate E: multi-node, auth, audit |
| Continuous | 5 | ecosystem, docs, releases |

**Slip rules:** if Phase 0 > 3 weeks or Phase 2 > 8 weeks, cut scope (drop export/import, drop MCP adapter, drop gVisor) rather than skip crash tests or the security review. Never move Gate C criteria.

---

## Staffing and work split (suggested)

| Role | Phase 0 | Phase 1–2 | Phase 3+ |
|---|---|---|---|
| Systems/Blood lead | Store bake-off, daemon skeleton, lifecycle model | Commit protocol, fencing, recovery, store, shim | Scheduler, density, gVisor adapter, multi-node design |
| Runtime/storage engineer | Sandbox shim, cgroup/freeze spike | Workspace snapshots, GC, crash harness, effect journal | Benchmarks, soak, F3 backends |
| Product/DX engineer | Adapter spike, CLI ergonomics | CLI, SDK, templates, docs, MCP/Python adapters, design partners | Examples, docs, distribution, community, comparisons |
| Security advisor (part-time) | Threat-model review of design | Review of shim/secrets | External audit scope and follow-up |

---

## What is explicitly *not* scheduled

- A hosted SaaS, marketplace or billing system.
- A custom hypervisor, container runtime, image builder or message broker.
- Windows/macOS support (revisit after 0.2).
- A workflow DSL, visual builder or model integration layer.
- "Millions of agents" cluster claims or a Kubernetes operator in 2026–early 2027.
- GPU actor scheduling (revisit only on explicit user pull; CUDA checkpoint is a distinct research problem).

---

## Status ledger (what this assignment delivered)

| Brief item | Status |
|---|---|
| 1. Exhaustive competitive landscape | Delivered (`01`, `02`) — ~35 systems/categories, 4-bucket classification |
| 2. Blood feasibility | Delivered (`03`) with hands-on probe (`research/blood-probe/`) |
| 3. Problem statement | Delivered (`04`) |
| 4. Differentiation | Delivered (`05`) — original thesis audited; repositioned |
| 5. Architecture | Delivered (`06`) |
| 6. Risk assessment | Delivered (`07`) |
| 7. MVP specification | Delivered (`08`) |
| 8. Performance hypotheses + methodology | Delivered (`09`) |
| 9. Roadmap | This document |
| 10. OSS adoption strategy | Delivered (`11`) |

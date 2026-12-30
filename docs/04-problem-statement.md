# 04 — Precise Problem Statement

## 1. One paragraph

Autonomous agents are **bursty, long-lived, tool-using processes that spend most of their life waiting** — on a model, a human, a timer, a CI job, a remote API — yet today's execution options force a bad choice: keep a sandbox or container resident and pay for idle compute, or keep only application-level workflow state and lose the live process, browser, sockets and native heap that make tool-using agents useful. Full memory snapshot solves the second problem only inside heavyweight, backend-specific sandboxes (Kubernetes + gVisor/microVM, or a hosted API), while durable-execution systems solve the first problem only for state that can be serialised at application boundaries. There is no portable, self-contained runtime in which an actor declares **what must survive a wait**, is suspended at zero compute cost, and is resumed on demand on whatever worker can honour that contract.

## 2. Definitions

| Term | Definition used in this package |
|---|---|
| **Actor** | A logical agent entity: `A = (id, S, W, Q, P, H)` where `id` is a globally unique identity, `S` its durable application state, `W` its workspace (filesystem and mounts), `Q` its ordered mailbox/event log, `P` its policy (capabilities, resource limits, credentials bindings, fidelity requirement), and `H` its execution history (checkpoint generations, effect journal, audit events). |
| **Worker / cell** | A disposable execution context — an in-process task, a process, a gVisor sandbox or a microVM — allocated to run an actor's handler. A worker has no durable identity that an actor depends on. |
| **Logical liveness** | An actor exists and accepts events regardless of whether any worker currently holds its state in memory. |
| **Suspend** | Quiesce the actor's execution, persist the subset of `(S, W, H)` required by its fidelity contract, commit, and release the worker. |
| **Resume** | Allocate a compatible worker, restore the committed state, reattach the mailbox, and continue processing the next event. |
| **Fidelity** | The highest layer of runtime state that must survive suspension: `F0` logical/event state, `F1` + workspace, `F2` + live process state via cooperative checkpoint, `F3` + full memory and kernel state. |
| **Effect** | Any externally visible action (model call, HTTP request, shell command, payment, file export) whose repetition or loss matters. |
| **Idle cost** | Resources consumed by an actor while it is not executing a handler. |

## 3. The workload facts that create the problem

1. **Duty cycle is tiny.** A support agent waiting for a human, a coding agent waiting on CI, an MCP server used a few times an hour, a scheduled or webhook-driven assistant: active time is typically seconds to a few minutes per event against idle periods of minutes, hours or days. Hosted-agent vendors and Google's Agent Substrate documentation all build their product thesis on this observation. Keeping a 512 MiB–4 GiB sandbox resident for a 2% duty cycle wastes 98% of the memory and most of the CPU reservation.
2. **The state that matters is heterogeneous.** Four layers:
   - *Conversation/plan state*: messages, tool results, scratchpads — serialisable.
   - *Workspace*: cloned repo, installed dependencies, generated files, browser profile, local database — filesystem.
   - *Live process state*: Python/Node interpreter heap, loaded native libraries, browser tabs and DOM, open REPLs, long-running test watchers, sockets, PTYs — memory and kernel objects.
   - *External state*: a model streaming a response, a CI job running, an HTTP request in flight, a human about to reply, money moved.
   Durable-execution systems handle layer 1 and, with effort, layer 2. Layer 3 is exactly what makes coding/browser/tool agents different from plain chatbots, and it is what is lost when a process dies.
3. **Recovery today is either coarse or expensive.**
   - *State-only recovery (F0)*: cheap, fast, portable; loses layer 3 and often produces the classic failure mode where a tool call was issued, the process died before recording its result, and no one knows whether the side effect happened.
   - *Full memory snapshot (F3)*: faithful; requires KVM or gVisor, large snapshot storage, runtime-version lock-in, and a cluster or hosted API. Pausing costs roughly seconds per GiB of RAM and snapshots are class-locked.
4. **The deployment envelope is bimodal.** Cloud-native teams get hosted APIs (E2B, Modal, Daytona, Fly, Cloudflare, Vercel). Kubernetes platform teams get Agent Substrate / Agent Sandbox. Everyone else — individual developers, small teams, on-prem/regulated companies, air-gapped environments, edge devices, the Blood ecosystem — gets a library that cannot suspend a process, or nothing.
5. **The long tail of agent tools is polyglot.** Python today, TypeScript tomorrow, a browser or a native binary next week, Wasm tools later. A runtime tied to one harness or one language excludes most real agents.
6. **Trust is uneven.** Some actors are the operator's own Blood code; some are generated Python running `bash`; some are third-party MCP servers. One isolation policy for all of them either over-pays for trusted actors or under-protects against hostile ones.

## 4. Formal statement

Let an actor `A` with fidelity requirement `f ∈ {F0, F1, F2, F3}` receive an event `e` while suspended. A runtime `R` solves the **persistent actor execution problem** if it satisfies:

1. **Identity persistence** — `A.id` and its mailbox ordering remain valid across any number of suspends, worker crashes, daemon restarts and (where supported) host reboots.
2. **Fidelity guarantee** — after resume, the state observable by `A`'s handler contains at least every component implied by `f`, or the runtime refused to suspend at `f` and either kept the actor resident or reported a declared degradation *before* the suspend committed.
3. **Zero idle compute** — a suspended actor consumes no CPU and no worker memory; its idle cost is bounded by its persisted state plus `O(1)` metadata.
4. **Event safety** — every accepted event is delivered at least once; duplicate deliveries are suppressed at the handler boundary by event id; a committed checkpoint never loses an acknowledged event and never acknowledges an uncommitted one.
5. **Effect integrity** — for any effect recorded through the runtime, either its outcome is known and replayed identically after recovery, or it is explicitly classified `UNKNOWN` and surfaced to the handler/policy; silent double execution never happens for effects carrying an idempotency key.
6. **Isolation contract** — actor code executes within the boundary declared in its manifest; no actor can read or write another actor's state, workspace, secrets or network without an explicit policy grant.
7. **Placement by capability** — the scheduler assigns an actor only to a worker whose isolation backend and runtime can honour the actor's fidelity and policy; if no such worker exists the actor waits in a visible `UNAVAILABLE` state rather than running with silently reduced guarantees.

The problem Hemera chooses to solve is **items 1–7 with the cheapest mechanism that satisfies `f`**, in a **single self-contained runtime**, for **polyglot actors**, with **single-node as the primary envelope** and optional scale-out.

## 5. Why existing solutions do not solve this

| Approach | What it satisfies | What it fails |
|---|---|---|
| Keep every agent in a resident container/VM (status quo, naive K8s, always-on VMs) | identity, fidelity | idle cost, density, cold-start on scale-out |
| Durable execution / workflow engines (Temporal, Restate, DBOS, Inngest, Trigger.dev) | F0, effect journal | live process/workspace state; restart still needed; history limits; harness must be rewritten as deterministic workflow code |
| Framework checkpointers (LangGraph, OpenAI Agents SDK sessions) | conversation state between nodes | anything mid-node; no process isolation, scheduling, or multi-tenant story; `InMemorySaver` loses everything on restart |
| Actor state libraries (Rivet, Blade, Blood actor libraries) | F0/F1 in SQLite, fast wakes | no OS sandbox, no memory state, limited or no polyglot OCI harness support; Rivet's in-actor VM is per-actor, not a density-oriented scheduler |
| Cluster sandbox runtimes (Agent Substrate, Agent Sandbox) | F1/F3 at Kubernetes scale, strong zero-trust | K8s/Postgres/object-store required; OCI-only; fidelity class locked; nothing at single-node/laptop/on-prem scale; F0 actors overpay |
| Hosted sandbox APIs (E2B, Modal, Daytona, Fly, Cloudflare, Vercel, Blaxel) | F1/F3 on demand, great DX | hosted only, per-provider lock-in, no on-prem/air-gap, snapshot storage billing, coarse-grained and backend-specific fidelity |
| Plain isolation substrates (Firecracker, gVisor, CRIU, Wasmtime/WASIX) | the boundary itself | no actor lifecycle, identity, mailbox, placement, or persistent-state semantics; Hemera should consume these |

The gap is therefore **not** "no one can snapshot a sandbox" and **not** "no one has durable workflow state". The gap is the **middle**: a portable, lightweight actor kernel that (a) treats fidelity as a contract, (b) chooses the cheapest mechanism that satisfies it, (c) runs single-binary outside Kubernetes, and (d) hosts any harness through an adapter rather than absorbing frameworks into the runtime.

## 6. Who has this problem (initial customer hypotheses)

| Segment | Pain today | Evidence of demand | Fit with Hemera |
|---|---|---|---|
| **Developers building MCP servers** | Each server is a long-lived, mostly-idle process with session state, OAuth tokens and local files; hosting many is costly and cold starts hurt | MCP is now a multi-vendor standard; Blood ships `pkg/mcp`; thousands of servers exist | **Beachhead.** Adapter actor, F1 workspace + F0 state, tiny idle footprint, per-actor egress and secret policy |
| **Local coding-agent users and small teams** | Agents run for hours with long waits (CI, review, model), tie up laptops/servers, lose browser/REPL state on restart | Coding agents are the dominant agent workload of 2026; hosted options raise data-residency concerns | Strong: single binary, Linux, workspace snapshots, F3 optional via gVisor |
| **On-prem / regulated / air-gapped enterprises** | Cannot send agent state to hosted sandboxes; K8s + Substrate is heavy and needs skill | Regulated industries adopting agents slowly; sovereignty requirements | Strong for the single-node + optional cluster story; must pass security review, which requires honest boundaries and audits |
| **AI companies running many long-lived user agents** | Cost of thousands of idle sandboxes; wanting more control than hosted APIs offer | Agent Substrate's 250-on-8 demo is targeted at them; Rivet and E2B are selling to them | Medium: they may prefer Substrate or hosted APIs; Hemera can win on cost of F0/F1 actors rather than F3 |
| **Blood ecosystem developers (1.7k repos in 18 days)** | Building agents, tools and MCP servers in Blood with no native runtime; libraries are in-process only | Visible daily project launches (Blade, atria, pulse, blood-agents, etc.) | High early-adopter value and low cost to serve; small absolute market, strong mindshare |

## 7. Scope boundaries (what the problem is *not*)

- **Not model orchestration or prompt management.** Hemera has no opinions about LLM providers, prompts, evaluation or tool schemas.
- **Not a workflow DSL.** Durable execution inside an actor is provided through an effect journal and deterministic replay for Blood-native actors, and delegated to the framework adapter for others. Hemera does not compete with Temporal on workflow graphs.
- **Not a container runtime or hypervisor.** Isolation is delegated to the kernel and pluggable backends.
- **Not a cluster scheduler in v1.** Single-node first; multi-node only if Phase 3 metrics and external adoption justify it (non-negotiable #5).
- **Not a hosted service.** The core is self-hostable and offline-capable; any future commercial offering must not withhold core capabilities.

## 8. Success criteria (problem is solved when)

1. A developer goes from install to a suspended-and-resumed actor in **under 60 seconds** on a single Linux machine with no Kubernetes, Docker daemon, or database server.
2. An idle actor costs **zero CPU**, no worker memory, and disk proportional to its declared fidelity state (target: ≤ 1 KB metadata + state for native F0/F1 actors).
3. An F0/F1 native actor resumes on a warm node in **tens of milliseconds p50**; a clear, documented, monotonic cost ladder separates F1, F2 and F3.
4. A crash at any point — actor kill, daemon `kill -9`, host reboot — loses no committed event and no committed checkpoint, executes no recorded effect twice without an idempotency key, and surfaces `UNKNOWN` effects explicitly.
5. The same actor manifest runs on a laptop and on a server; moving between isolation backends changes the `isolation` field, not the actor.
6. A polyglot adapter (at least Python and a Node/JS subprocess) can be written in **a few hundred lines** and tested without modifying Hemera.
7. For actors that need it, an F3 backend (gVisor) is selectable through configuration and honours the same actor lifecycle — without Hemera reimplementing gVisor.

## 9. Questions the problem statement commits us to answering with evidence

- What fraction of real agent workloads need F2/F3 versus F0/F1? *(Instrument via traces; hypothesis: ≥ 80% of idle time is at F0/F1; F3 is concentrated in browser/coding/REPL actors.)*
- What is the actual p95 cost of a workspace snapshot at 10 MB / 100 MB / 1 GB on local NVMe? *(Probe in Phase 0/2.)*
- How fast can an F0 actor wake on a warm daemon versus an in-process call? *(Target < 10 ms p50.)*
- What density does a single 8-core/32 GB node achieve for 100k idle native actors? *(Target: resident daemon RSS ≤ 512 MB, ≤ 2 KB per idle actor.)*
- How often do frameworks already serialise enough state that F1 (state + workspace) is indistinguishable from F3 for the user? *(Adapter case studies.)*

# 01 — Competitive Landscape

Research date: 29–30 December 2026. Sources are linked inline. Evidence labels: **[V]** verified from source repository/docs, **[R]** reported by vendor/third party and not independently reproduced, **[U]** unverified or inferred.

---

## 1. Method and taxonomy

The market is confusing because five different kinds of product all say "agent sandbox", "persistent agent" or "durable execution". This survey separates them by **what layer of the stack they own**:

| Layer | Question it answers | Representative systems |
|---|---|---|
| **L0 — Kernel / isolation substrate** | What is the security and execution boundary? | Linux namespaces/cgroups/seccomp/Landlock, Firecracker, Cloud Hypervisor + Kata, gVisor, CRIU, Wasmtime, Wasmer/WASIX |
| **L1 — Node / cluster execution platform** | Where do sandboxes run and how are they scheduled? | Kubernetes + Agent Sandbox, Google Agent Substrate, containerd, Nomad |
| **L2 — Hosted sandbox API** | How do I get a disposable sandbox over an HTTP/SDK call? | E2B, Modal, Daytona, Fly Machines, Cloudflare Sandbox/Containers, Vercel Sandbox, Blaxel, Freestyle, Runloop, Morph |
| **L3 — Durable execution / actor runtime** | How does logical state survive crashes and restarts? | Temporal, Restate, DBOS, Inngest, Trigger.dev, Hatchet, Rivet Actors, LangGraph checkpointers, Blood actor libraries |
| **L4 — Agent frameworks / harnesses** | How is the agent loop expressed? | OpenAI Agents SDK, Claude Agent SDK, LangGraph, Google ADK, MCP, OpenClaw, Hermes, custom Python/JS agents |

Hemera's brief proposes to build across **L1 + L2 + L3** at once ("persistent actors, ephemeral workers, state engine, scheduler, security engine, messaging"). The landscape below shows which of those layers are commoditised and where the real gap is.

A second axis matters for every system: **state fidelity** — what exactly survives suspension:

| Fidelity | What survives | Typical mechanism | Example systems |
|---|---|---|---|
| **F0** | Logical state + event/journal history | Event sourcing, workflow replay | Temporal, Restate, DBOS, LangGraph checkpointers, Rivet, Blade, BloodGraph, blood-actor |
| **F1** | F0 + filesystem / workspace | Checkpoint + volume/overlay snapshot | Cloudflare (filesystem snapshot), Vercel Sandbox (filesystem), Modal (filesystem), Daytona container cold snapshot, Agent Substrate `ROOTFS`/`VOLUMES` |
| **F2** | F1 + live process state (heap not required) | Cooperative checkpoint hooks / serialisable runtime | Research-grade; CRIU in narrow cases; no mainstream agent product exposes this as a portable contract |
| **F3** | F1 + full process memory, open fds, sockets, in-flight work | MicroVM / gVisor checkpoint-restore | Agent Substrate (`MEMORY`), E2B, Fly Machines, Daytona VM, gVisor, Cloud Hypervisor/Kata, Firecracker |

---

## 2. Market snapshot (December 2026)

- **Google Agent Substrate reached 1.0**, Apache-2.0, ~9.4k GitHub stars in seven months, donated to the CNCF in November 2026. It is *the* direct competitor to the brief's thesis. Full teardown in `02-agent-substrate-teardown.md`.
- **Google Agent Sandbox** (`kubernetes-sigs/agent-sandbox`, part of SIG Apps) provides Kubernetes-native Sandbox CRDs, warm pools (`SandboxWarmPool`), and snapshots; v1.0.15 is current, and it was announced on the Kubernetes blog in March 2026. It is the "Kubernetes primitive" complement to the specialised Substrate control plane. [V/R]
- **Hosted sandbox platforms have all added pause/resume or snapshots** in 2025–2026: E2B (memory + filesystem), Fly Machines (memory + disk suspend), Cloudflare (container snapshots, durable-object scheduling), Vercel (filesystem snapshots by default since May 2026), Daytona (filesystem on containers, memory + filesystem on VM class), Modal (filesystem snapshots; memory-restoring snapshots gated to its VM runtime and still labelled experimental in third-party guides), Blaxel (standby wake), Freestyle (persistent VMs). [R]
- **Durable execution has moved toward actor-shaped state**: Restate's Virtual Objects, Rivet Actors with SQLite per actor, DBOS, Temporal with entity workflows. They own **F0**, not compute. [V/R]
- **Blood's ecosystem exploded in 18 days**: ~1,723 repositories carry the `topic:blood-lang` tag; the language repo has ~24.5k stars; community projects already include several actor libraries (`ryuzcorp/blade`, `rbobillot/pulse`, `dylbradley/atria`, `logres-io/blood-actor`), a durable graph runtime (`bloodgraph`), a job scheduler (`blood-ritual`), an unofficial Temporal SDK, and a Linux mount-namespace shim (`capsula`). None of them is a general-purpose actor runtime with a control plane, scheduler and pluggable isolation. [V]

---

## 3. L0 — Isolation and execution substrates

### 3.1 Linux primitives (namespaces, cgroups v2, seccomp, Landlock, no_new_privs)
- **Solves:** cheap process-level containment; cgroup v2 gives `cpu.max`, `memory.max`, `pids.max`, `io.max`, PSI pressure and `cgroup.freeze`; user namespaces allow rootless containers; seccomp-bpf gives syscall allow-lists; Landlock gives unprivileged filesystem restrictions.
- **Limits:** all containers share the host kernel. For hostile multi-tenant code this is not a sufficient boundary by itself — the brief is right on this point. Also, a process sandbox has no built-in suspend/restore (except CRIU); resource accounting is per cgroup, not per actor inside a shared cgroup.
- **Relevance:** ideal **v1** backend for a single-operator node where actors are semi-trusted, and the baseline over which stronger backends plug in. The probe verified these primitives can be driven from a Blood package via a small C shim (user, mount, PID, net, UTS, IPC namespaces + `no_new_privs` all succeeded unprivileged in a WSL2 host kernel 6.6). [V]

### 3.2 Firecracker
- **Solves:** minimal KVM microVM (~125 ms boot reported), strong hardware-virtualised isolation; snapshot/restore of memory + device state has been generally available for years; restore maps the memory file and faults pages lazily. [R]
- **Limits:** Linux/KVM only, requires `/dev/kvm`, one VMM per VM with fixed guest RAM; snapshots are large (memory file) and tied to the VMM/guest kernel; no native orchestration, networking, storage or identity.
- **Role:** a backend Hemera should *integrate*, never reimplement. E2B and Fly built businesses on it.

### 3.3 Cloud Hypervisor + Kata Containers
- **Solves:** modern Rust VMM with snapshot/restore and `userfaultfd` demand paging; Kata provides a container-compatible guest. This is the `microvm` class of Agent Substrate. [V]
- **Limits:** heavier per-actor footprint than gVisor; Agent Substrate requires ≥128 MiB guest RAM, and VMM + `virtiofsd` overhead is charged to the worker. Snapshot restore is class- and runtime-version-locked. [V]

### 3.4 gVisor (`runsc`)
- **Solves:** a user-space application kernel (Sentry) that intercepts syscalls; much stronger than plain namespaces, much lighter than a VM. Native checkpoint/restore of process trees, sockets and filesystems. A November 2026 gVisor post reports a 2 GiB sandbox restoring in **939 ms from disk and 71 ms from page cache** after a 5x optimisation. [V/R]
- **Limits:** syscall compatibility gaps (some workloads, ioctls, niche syscalls); checkpoint has sharp edges — Agent Substrate currently requires a patched `runsc` flag (`--allow-connected-on-save`) to work around a networking-resumption bug; memory restore pins the actor to a worker offering the compatible runtime version; it is Linux-only. [V]
- **Role:** the default **F3** backend for Hemera on Linux hosts, either via `runsc` directly or by delegating to Agent Substrate.

### 3.5 CRIU / Kubernetes container checkpointing
- **Solves:** user-space checkpoint/restore of Linux processes since long before agents; KEP-2008 "Forensic Container Checkpointing" went alpha in Kubernetes 1.25, beta in 1.30 and stable in 1.33, exposing a kubelet checkpoint API through CRI. [V/R]
- **Limits:** designed for forensic freeze/analysis, not fast multi-tenant cyclic restore; CRIU restore is notoriously sensitive to kernel, file-descriptor and external-resource state; pod-level restore is still alpha per December 2026 coverage. [R]
- **Role:** not a primary strategy; narrow fallback for Linux-native processes.

### 3.6 Wasmtime and the WebAssembly Component Model
- **Solves:** fast, sandboxed, multi-language workloads (Rust/C/Go/Python-via-component), fine-grained capability-based WASI; **WASI 0.3 with native async** shipped in 2026 (Wasmtime 46+); tiny memory footprint, millisecond instantiation, strong isolation story.
- **Limits for this problem:** Wasmtime has **no documented snapshot/restore of a live instance**. [R: awesome-sandbox, whichsandbox comparisons] Wasm memories cannot be cheaply checkpointed with in-flight async state by the host; filesystem and process persistence must be built by the runtime. Wasm is also not a drop-in for arbitrary agent tools (shell, apt, browsers, Docker).
- **Role:** excellent **actor code format** for Hemera F0/F1 native actors with deterministic state, not a general agent execution substrate. Blood compiles to `wasm32-unknown-unknown` and `wasm32-wasip1` (single-threaded; limited std). A future "Wasm actor cell" backend is attractive for pure tool functions.

### 3.7 Wasmer / WASIX
- **Solves:** Wasmer Edge runs WASIX (WASI extended with POSIX-like features) at the edge; journal files and "InstaBoot" snapshots are documented in some comparison sources, and Wasmer has published local sandbox tooling for AI agents. [R/U]
- **Limits:** WASIX targets compiled-to-Wasm programs only; not arbitrary native agent harnesses; snapshot semantics are not equivalent to full native memory restore documented at the same level as Firecracker/gVisor; smaller ecosystem than Wasmtime. [U]
- **Role:** monitor, not a primary dependency.

**L0 conclusion:** isolation and snapshot/restore are solved by mature systems. Hemera must consume them through a narrow backend interface, and its own innovation belongs above them.

---

## 4. L1 — Node and cluster platforms

### 4.1 Kubernetes (+ SIG Apps Agent Sandbox)
- **Solves:** declarative infrastructure, scheduling, RBAC, autoscaling, NetworkPolicies. Agent Sandbox adds `Sandbox`, `SandboxTemplate`, `SandboxClaim`, `SandboxWarmPool`, and PodSnapshot-style snapshots; GKE Sandbox provides gVisor pods with snapshot support. [V/R]
- **Limits:** Kubernetes is excellent at infrastructure lifecycle (minutes) and terrible at per-actor lifecycle (milliseconds): the Agent Substrate architecture doc explicitly lists API-server scalability, multi-hop async convergence, image pulls, and state volumes as reasons not to use Kubernetes for actor-level scheduling. [V] Requiring Kubernetes also excludes laptops, single servers, edge boxes and many on-prem environments.
- **Role:** Hemera should be **Kubernetes-optional**: run standalone by default, optionally register as a workload or use Kubernetes for node provisioning in Phase 4+.

### 4.2 Google Agent Substrate
See `02-agent-substrate-teardown.md`. Summary: 1.0, Apache-2.0, Go, CNCF, Kubernetes-required, gVisor + Kata/Cloud Hypervisor, PostgreSQL + object storage, actor/worker decoupling, full `MEMORY`/`ROOTFS`/`VOLUMES` snapshots, SPIFFE identity, egress gateway with credential injection, per-atespace OpenFGA authorisation. Performance claims: <500 ms resume, >500 activations/s, 10x–30x oversubscription, 250 actors on 8 pods demo; targets 1 B actors, 100 ms p95 activation, 1,000 wake-ups/s. [V/R]

### 4.3 Others
- **Nomad / containerd / systemd:** general schedulers and supervisors, no actor semantics, no agent-specific snapshotting. Systemd is a useful mental model for the single-node daemon, not a competitor.
- **Ray:** distributed Python/actor framework with strong locality and task scheduling; recent work on Agent Sandbox and Ray snapshots exists, but Ray is not a durable multi-tenant untrusted-code runtime. [R]

---

## 5. L2 — Hosted sandbox APIs

| Platform | Isolation | Persistence and snapshots | Lifecycle limits | Self-host | Notable evidence |
|---|---|---|---|---|---|
| **E2B** | Firecracker microVM per sandbox [R] | `pause` saves **memory + filesystem**; filesystem-only mode reboots on resume; paused sandboxes kept indefinitely unless retention set; auto-resume on request [R] | Default sandboxes can time out; pause/resume is core API | Hosted primarily; open-source infra exists, self-hosting is a cloud deployment project [U] | Docs: docs.e2b.dev/sandbox/persistence, /sandbox/auto-resume; pause ≈4 s/GiB, resume ≈1 s per third-party summaries [R] |
| **Modal** | gVisor by default; VM runtime class available [R] | Filesystem snapshots are a first-class, mature feature; memory-restoring snapshots require `runtime="vm"` and are described as experimental by third-party guides [R] | Sandboxes default 5-minute timeout, max 24 h [R]; long work resumes from filesystem snapshot as a new sandbox | Cloud only | modal.com/docs/guide/sandbox-persistence, sandbox-snapshots; fleetkit.dev guide [R] |
| **Daytona** | Containers (shared kernel) and Linux VM / Windows sandboxes | Container: filesystem preserved across stop/start, cold filesystem snapshot only, no memory, no pause; VM: cold snapshot or memory+filesystem snapshot; forks with memory on VM only [R] | Auto-stop (e.g. 15 min idle reported), persistent flag for filesystem | Open-source core, self-hostable [R] | daytona.io/docs/en/persistence, /snapshots, /sandboxes |
| **Fly Machines** | Firecracker microVM | `suspend` preserves CPU registers, memory, open files and disk; resume in "a few hundred ms"; not all workloads suspend cleanly; `stopped` machines cold-boot [R] | Auto-stop/auto-start/auto-suspend by Fly Proxy; memory-snapshot threshold | Platform (not self-host) | docs.fly.io/reference/suspend-resume, machine-states |
| **Cloudflare Sandbox / Containers** | Containers on Cloudflare edge, orchestrated by Durable Objects | Filesystem **container snapshots** (GA announced 30 Sep 2026); DO alarms auto-snapshot idle sandboxes and stop them; next request starts from snapshot; DO hibernation [R] | `durable_object` scheduling policy public beta 30 Sep 2026; reported median start cut from 4.049 s to 648 ms [R] | Platform | developers.cloudflare.com (snapshots, sandbox options), blog.cloudflare.com/faster-agent-sandboxes |
| **Vercel Sandbox** | Firecracker microVM [R] | Filesystem auto-snapshotted on stop and restored on next start since May 2026; manual snapshots; snapshot expiry 30 days after last use; no general memory resume documented [R] | Ephemeral or persistent-by-name | Platform | vercel.com/docs/sandbox, third-party summaries |
| **Blaxel** | Managed sandboxes / agents | Agents go to "standby" and wake on request; vendor benchmark wake from standby 1,924 ms in third-party comparison [R] | — | Platform | blaxel.ai; LogRocket comparison |
| **Freestyle** | Managed VMs | `persistent` VMs kept until deleted; snapshots; `ephemeral`/`resume` modes [R] | — | Platform | freestyle.sh blog |
| **Runloop, Morph, Northflank, others** | Various (devboxes, snapshots, VMs) | Mostly filesystem snapshots / persistent volumes [R] | — | Mostly platform | vendor docs; not individually deep-dived |

**Third-party latency comparison (LogRocket, 2026)** [R]: E2B resume 662 ms; Blaxel standby wake 1,924 ms; Vercel resume 3,333 ms; Modal snapshot boot 2,347 ms. These are single-source numbers with an undisclosed methodology; treat as directional only.

**L2 conclusion:** hosted sandboxes already deliver "wake an agent from sleep" with a credit card and an SDK. They are the default choice for cloud-native teams. Their weaknesses are structural, not accidental: hosted-only, per-provider APIs, backend-specific snapshot classes, weak portability of state between providers, and pricing that scales with memory-snapshot storage.

---

## 6. L3 — Durable execution and actor runtimes

### 6.1 Temporal
- **Solves:** the gold standard for durable workflow execution; deterministic workflow code, activity retries, timers, signals, long-running human-in-the-loop flows; multi-language SDKs. A third-party-authored Blood SDK already exists in the Blood ecosystem. [R/V]
- **Limits:** durability is at the workflow journal level (event history limit ~51,200 events / 50 MB; warnings after 10,240 events / 10 MB), not compute. A workflow worker crash re-executes code from history; it cannot preserve a browser, a REPL, a file descriptor, a native library heap or an in-flight tool process. The Temporal team itself frames it as preserving data, not execution. [R]
- **Verdict:** complementary, not a competitor for tool-heavy agent state.

### 6.2 Restate
- **Solves:** durable execution with **Virtual Objects** (keyed, single-writer, persistent K/V state, per-entity journals, exactly-once semantics for handlers), single Rust binary, lightweight operations; Restate has published "Durable Actors on Restate" describing actors running in sandboxes on short-lived compute with state outside. [R]
- **Limits:** durable state and journal around calls, not a compute sandbox; the handler process still has to be restarted and its in-memory state reconstructed from the journal. Restate is the closest L3 analogue to an "actor runtime" and worth studying for virtual-object and journal design. [R]
- **Verdict:** complement / roadmap comparison.

### 6.3 Rivet Actors (Rivet 3.0)
- **Solves:** a real actor runtime: each actor has durable state and its own SQLite database, hibernates when idle and wakes on the next call; open-source and self-hostable; SDKs across languages; 3.0 preview Oct 2026; "untrusted code in a VM inside the Actor" sandbox feature. README claims a sleeping/starting actor process at **72 KB and 4.99 ms p99** versus **512 MiB and 1.70 s** for a sandbox. [V: rivet README; R: vendor numbers]
- **Limits:** state model is SQLite-backed application state (F0/F1); the sandbox is per-actor VM, not a general scheduler for arbitrary OCI harnesses with snapshot-based density; vendor benchmark numbers are self-reported. [R]
- **Verdict:** the strongest direct competitor on the "actor" abstraction and developer story. Hemera must differentiate on isolation/fidelity ladder, polyglot harness hosting, and Blood-native single binary, not on "actors with SQLite".

### 6.4 Other durable execution / orchestration
- **DBOS:** OS-like durable execution library on Postgres; lightweight; F0 only. [R]
- **Inngest, Trigger.dev, Hatchet:** event-driven durable workflow/step platforms with agent-oriented features; F0, hosted/self-host hybrid. [R]
- **LangGraph Platform / checkpointer:** checkpoint after each graph node; `InMemorySaver` loses state on restart; Postgres saver is the production path. Checkpoints exist *between* nodes — a crash mid-node re-executes the node. This is the canonical "graph state is durable, process is not" system. [R]
- **OpenAI Agents SDK / Claude Agent SDK:** session persistence and sandboxing hooks, not compute continuity; they are harnesses (L4) that Hemera should host, not compete with. [R]

### 6.5 Blood ecosystem (the direct neighbourhood)

Verified via GitHub API and READMEs on 30 Dec 2026: **1,723 repositories** match `topic:blood-lang`. Relevant projects:

| Project | Stars | What it is | Gap relative to Hemera |
|---|---|---|---|
| `anomalyco/blood` | 24.5k | Language, self-hosting compiler, stdlib, packages | Pre-alpha; no actor runtime, no isolation primitives in std |
| `ryuzcorp/blade` | 36 | Durable Objects runtime in Blood; JS programs run in `bless` (a JS interpreter in Blood); objects persist to SQLite after idle seconds; Apache-2.0; author calls it a proof of concept | JS-only, SQLite object memory, no OS isolation, no scheduler, no admin scaling |
| `dylbradley/atria` | 1 | In-process actors for Blood: private state, queue, one message at a time, many actors on worker tasks | No durability beyond optional plugin, no isolation, no control plane |
| `rbobillot/pulse` | 0 | Fast in-process actor library (mailbox + reply) for Blood | Same: library, not runtime |
| `logres-io/blood-actor` | 0 | Durable actors over SQLite/PostgreSQL; pure handlers; single-message transactional state + outgoing messages | F0 only; needs external DB; no compute/worker layer |
| `oieduardorabelo/bloodgraph` | 7 | LangGraph-like typed durable graph runtime for Blood | Workflow-level durability (F0) |
| `mikeacjones/temporal-sdk-blood` | 0 | Unofficial Temporal SDK in Blood | Client SDK for an external durable engine |
| `shuv1337/blood-ritual` | 0 | Pure-Blood durable job scheduler (cron-style), ~1 MB binary, sub-ms CLI, ~1.2 MiB idle PSS | Jobs, not stateful actors; no isolation/snapshots |
| `tedin7/capsula` | 0 | Linux mount-namespace enclosure + privilege drop + clean execve for Blood, C11 shim, zero unsafe in Blood | A primitive Hemera Shield could learn from or depend on |
| `ZNZ-systems/boxcrane`, `Noisemaker111/compute` | 18 / 1 | Adjacent workspace / compute-router projects | Not a persistent actor runtime |

**Interpretation:** the Blood community is filling the *library* and *single-feature* layer within days. The "Blood-native actor runtime" space has entrants but no complete system (control plane + isolation backends + snapshots + CLI + adapters). First-mover advantage in this ecosystem is real but measured in weeks, not years, and Blood's MIT licence means nothing here is technically defensible.

---

## 7. Compatibility targets named in the brief

The brief asks to investigate compatibility with OpenAI Agents SDK, LangGraph, Claude-based agents, MCP, custom Python/JS agents, native apps and WASM workloads. Findings:

- **MCP** is the highest-leverage protocol to support natively. It is model-vendor-neutral, servers are long-lived and stateful (sessions, OAuth, file state, browser sessions), mostly idle, and numerous. Hosting MCP servers as suspendable Hemera actors with per-actor egress policy is a concrete, saleable use case. Blood itself already ships `pkg/mcp` (protocol versions 2025-06-18, 2025-11-25 and 2026-07-28) plus `pkg/mcp/stdio`, `pkg/http`, `pkg/jsonrpc`. [V]
- **OpenAI Agents SDK / LangGraph / Claude Agent SDK** own the loop and often already own a checkpointer/session store. The correct integration is an **adapter** that wraps the harness as an actor and delegates `save()/restore()` to the framework's own serialisation plus workspace snapshot — not a reimplementation of the framework.
- **Custom Python/JS agents** are covered by a generic subprocess/JSON-lines adapter.
- **Native apps / arbitrary OCI images** are covered by the `process`/`oci` adapter and require an isolation backend; they are where F3 memory snapshots become relevant.
- **WASM workloads** can be a first-class lightweight cell type later (Blood compiles to Wasm; WASI 0.3 async exists), but Wasm lacks live-instance snapshotting and cannot replace arbitrary Linux toolchains.

**Conclusion:** compatibility belongs in a thin, versioned **adapter layer** with a single protocol. The runtime must not grow a per-framework integration tree.

---

## 8. Comparison matrix

Legend: ✅ first-class / GA, ◐ partial or limited, ❌ absent/unsupported. "Self-host" means the control plane can be run on your own machine.

| System | Layer | Isolation boundary | State fidelity | Resume latency (claimed) | Multi-node scheduler | Self-host | K8s required | Open source / licence |
|---|---|---|---|---|---|---|---|---|
| **Agent Substrate 1.0** | L1 | gVisor or Kata+Cloud Hypervisor | F3 (memory, rootfs, volumes) | <500 ms; targets 100 ms p95 | ✅ (K8s + own scheduler) | ✅ | ✅ hard | Apache-2.0, CNCF |
| **Agent Sandbox (K8s SIG)** | L1 | Whatever pod runtime provides (gVisor etc.) | F1–F3 via PodSnapshot on supported stacks | Kubernetes pod scale | ✅ (K8s) | ✅ | ✅ hard | Apache-2.0 |
| **E2B** | L2 | Firecracker microVM | F3 memory+fs; F1 filesystem-only | ~0.7 s third-party; ~1 s vendor-leaning | ✅ managed | ❌ | ❌ | SDKs OSS; platform hosted |
| **Modal** | L2 | gVisor / VM runtime | F1 filesystem; F3 experimental (VM only) | ~2.3 s snapshot boot third-party | ✅ managed | ❌ | ❌ | Platform |
| **Daytona** | L2 | Container / VM | F1 containers; F3 VM class | ~100 ms container start w/ cached image | ✅ managed | ◐ OSS core | ❌ | OSS core + managed |
| **Fly Machines** | L2 | Firecracker | F3 suspend (memory+disk) | "few hundred ms" | ✅ platform | ❌ | ❌ | Platform |
| **Cloudflare Sandbox** | L2 | Edge containers + DO | F1 snapshots; DO hibernation | 648 ms median start reported | ✅ platform | ❌ | ❌ | Platform |
| **Vercel Sandbox** | L2 | Firecracker | F1 filesystem auto-snapshot | ~3.3 s third-party | ✅ managed | ❌ | ❌ | Platform |
| **Rivet Actors 3.0** | L3 | Process / optional in-actor VM | F0/F1 SQLite state | 4.99 ms p99 claimed for actor start | ✅ (Rivet cluster) | ✅ | ❌ | Open source + cloud |
| **Temporal** | L3 | None (your workers) | F0 journal | re-execution time | ✅ | ✅ | ❌ | MIT (server) |
| **Restate** | L3 | None (your services) | F0 journal + K/V | re-execution time | ✅ single binary | ✅ | ❌ | Open source / BSL-style for enterprise |
| **Rivet / Blade (Blood)** | L3 | None / JS interpreter | F0/F1 SQLite | ms | ❌ single node | ✅ | ❌ | Apache-2.0 |
| **atria / pulse / blood-actor** | L3 library | None | none / SQLite | in-process | ❌ | ✅ | ❌ | MIT/Apache |
| **Hemera (proposed v1)** | L1+L3 single node | namespaces+cgroup+seccomp (v1); gVisor/microVM adapters later | **F0–F3 via fidelity ladder** | target: native F1 wake ≤20 ms p50 | ❌ until Phase 4 | ✅ single binary | ❌ | Apache-2.0 (proposed) |

---

## 9. Four-bucket classification (as demanded by the brief)

### 1. Genuinely unoccupied technical problem
- **Fidelity-aware actor scheduling as a contract.** A first-class `fidelity` requirement in the actor manifest, a scheduler that matches it to the cheapest backend that can honour it, and honest, documented degradation when it cannot (e.g. an actor that requested `process` runs `workspace` on a host without a checkpoint-capable backend, and says so). Agent Substrate locks an actor to its snapshot class; E2B/Modal/Daytona expose fidelity as a per-product mode, not a portable contract; durable-execution systems only do F0. No system surveyed combines the ladder with cross-backend placement in one runtime.
- **Single-binary, zero-dependency, local-first actor runtime.** Everything comparable needs Kubernetes + Postgres + object store + Go tooling (Agent Substrate), is hosted-only (E2B/Modal/Fly/Cloudflare/Vercel), or is an application-state library (Rivet partially self-hosted but still a cluster; Blood actor libraries are in-process). The laptop→single-VPS→on-prem envelope is unoccupied at production quality.
- **Blood-native control plane.** There is no complete runtime written in Blood. This is genuine but defensible only by execution speed and ecosystem gravity, not by the idea.

### 2. Existing problem with inadequate solutions
- **On-prem / air-gapped agent execution with suspend/resume.** Hosted sandboxes are out; Kubernetes+Substrate is possible but heavy; durable-execution tools don't preserve tool processes. A single binary with process-level isolation fills a real gap for regulated and edge deployments.
- **MCP server hosting at density.** Thousands of mostly-idle MCP servers with per-server credentials, egress policy and state; today they are either always-on processes or cold-started on each call. Neither MCP hosts nor sandbox vendors target this specifically.
- **Polyglot agent state portability.** Moving an actor's state between a laptop, a VPS and a cloud sandbox without rewriting the harness. The Actor Contract (manifest + adapter protocol + checkpoint format) is a plausible answer.
- **Cost visibility and fairness at single-node scale.** `hemera metrics` with per-actor CPU/memory/storage/wake accounting and fair-share scheduling is neglected by everything that is cluster-first.

### 3. Already solved by mature competitors
- MicroVM sandboxing (Firecracker, Cloud Hypervisor, Kata).
- gVisor checkpoint/restore (and 5x optimisations in Nov 2026).
- Cluster-scale actor→worker multiplexing and full memory snapshots (Agent Substrate 1.0).
- Hosted "wake my agent on request" developer experience (E2B, Modal, Daytona, Fly, Cloudflare, Vercel, Rivet).
- Durable workflow execution with retries/idempotency (Temporal, Restate, DBOS).
- Kubernetes-native sandbox scheduling (Agent Sandbox).
- Container image distribution and build (Docker/OCI).

Building any of these from scratch again would violate non-negotiables #1, #3 and #10.

### 4. Technically interesting but commercially weak
- **Beating Agent Substrate at cluster scale.** Google has a 1.0 Apache-2.0 product, a CNCF home, a 1B-agent target, GKE distribution and gVisor/Cloud Hypervisor teams. A new entrant's chance of winning the "millions of sandboxes on Kubernetes" market is negligible.
- **A new general-purpose message broker for actors.** Specialised embedded mailboxes (SQLite/log) are sufficient; a broker is a tarpit.
- **A new container runtime or hypervisor.** Solved.
- **"Rewrite it in Blood" as a value proposition by itself.** It may attract the Blood community; it does not persuade a platform team to switch from Modal/E2B/Substrate.
- **Pure in-process Blood actor library.** Already crowded (atria, pulse, Blade, blood-actor) and easy to clone in a weekend; no durability or isolation moat.

---

## 10. What the evidence means for Hemera

1. **Stop claiming an empty category.** The brief's novelty claim ("persistent actors, disposable workers, state independent of the worker") is exactly Agent Substrate's 1.0 positioning. Honest framing: "the category now has a cluster-scale reference implementation; Hemera attacks the unoccupied deployment envelope and the missing fidelity contract."
2. **Do not compete on full memory snapshots or cluster scale.** Integrate gVisor/microVM backends; lead with F1/F2 economics and single-node density.
3. **Pick a beachhead where the pain is concrete today.** MCP server hosting + local coding/tool agents + Blood-native agents. These are workloads where every competitor is either too heavy (K8s), too cloud-tied (hosted APIs), or state-only (Rivet/Temporal/Blade).
4. **Ship the single binary and the CLI experience before anything distributed.** The brief's CLI list (`hemera init/actor create/run/suspend/resume/inspect/workers/metrics`) is a good north star and is achievable single-node.
5. **Watch the Blood community closely.** At the current rate (community projects appearing daily), the window for "the first serious Blood actor runtime" is weeks to a couple of months. A public, credible design document and working Phase-1 spike quickly is itself part of the strategy.

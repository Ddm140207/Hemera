# 05 — Differentiation: Auditing the Thesis and Choosing Where to Stand

## 1. Audit of the brief's original differentiation claims

| Brief claim | What the evidence says (Dec 2026) | Verdict |
|---|---|---|
| "Actor = persistent entity independent of the physical worker; worker disposable" is a new foundational layer | Google **Agent Substrate 1.0** (Apache-2.0, CNCF) is this exact model: Actors decoupled from warm Workers, snapshots on idle, resume on any worker in <500 ms | **Not differentiated.** The concept is now the reference architecture of the category. |
| Suspension on idle, wake on event, resume on another worker | Shipped by Agent Substrate, E2B, Fly Machines, Daytona VM, Cloudflare snapshots+DO hibernation, Modal, Vercel, Rivet, Blaxel | **Table stakes.** |
| Full memory + filesystem snapshot | Shipped by Agent Substrate (gVisor `MEMORY`/`ROOTFS`/`VOLUMES`), E2B, Fly, Daytona VM, gVisor, Cloud Hypervisor/Kata | **Table stakes.** |
| Warm workers / pools / low-latency resume | Agent Substrate pre-warms Worker Pods specifically to bypass Kubernetes scheduling; Daytona keeps warm sandboxes; Cloudflare reports 648 ms median start | **Table stakes.** |
| Worker reuse and resource efficiency (10x+) | Agent Substrate claims 10x–30x oversubscription; Google demo shows 250 actors on 8 pods | **Table stakes and hard to beat at cluster scale.** |
| Runs untrusted code safely | Agent Substrate enforces VM-grade boundary per actor, no plain containers, SPIFFE identity, egress credential injection, default-deny network | **Table stakes at the top end.** |
| Blood implementation | No comparable complete runtime is written in Blood; Blood is 18 days old, extremely active (24.5k stars, 1.7k ecosystem repos), and gives tiny binaries, fast startup, linear types, effect-typed capabilities, deterministic VM tests | **Real, but a means rather than a user-facing differentiator by itself.** |
| Framework-agnostic, no model lock-in | Agent Substrate runs arbitrary OCI images (ADK, LangChain, Claude Code, Codex, MCP); Rivet/Temporal are harness-agnostic; Hemera's adapters would not be unique | **Necessary, not differentiating.** |

**Conclusion of the audit:** the brief's original thesis is no longer an unoccupied position. If Hemera is built as "Agent Substrate, but in Blood", it fails the tests the brief itself sets: the problem is already solved by a mature, open, CNCF-hosted competitor, and the only advantage would be implementation language plus lighter single-node packaging.

## 2. What is actually still weak or missing in the market

Cross-referencing `01` and `02` yields six openings. They are ranked by defensibility and feasibility.

| # | Opening | Why it exists | How hard it is to copy | Commercial strength |
|---|---|---|---|---|
| O1 | **Fidelity as a declarative, portable contract** (F0–F3) with capability-matched placement and honest degradation | Substrate: fidelity is a property of snapshot class and runtime version, chosen per template. Hosted APIs: fidelity is a per-provider mode. Durable engines: F0 only. Nobody lets a manifest say "needs process state or tell me why not" and routes accordingly across backends | Medium: concept is copyable; the backend matrix, manifest schema and adapter ecosystem take time | Medium-high: it makes actors portable and cost-tunable; a real enterprise ask |
| O2 | **Single-binary, zero-dependency, local-first runtime** (laptop → VPS → on-prem → cluster) | Substrate requires K8s + Postgres + object storage + Go tooling even to demo; hosted APIs cannot run on-prem; blood actor libraries are libraries, not runtimes | Medium: a well-funded team can package Substrate for single-node, but its architecture is K8s-shaped | High: on-prem/air-gapped/regulated/local dev is a large underserved envelope |
| O3 | **Hosting tiny, mostly-idle MCP servers and native agents at F0/F1 economics** | Substrate is OCI-only and pays sandbox memory per actor; Rivet is SQLite actors but no OS isolation; MCP hosts are cold-start or always-on processes | Medium-low: could be cloned by any sandbox vendor as a feature | High as a **beachhead**, narrow as a company |
| O4 | **Polyglot Actor Contract + adapter protocol** (Blood, Python, JS, OCI, Wasm; MCP-native) | Substrate is harness-agnostic only through OCI containers; durable engines need workflow rewrites; Blood libs are Blood-only | Medium: protocol network effects if adopted | Medium: enabling, not a standalone pitch |
| O5 | **Blood-native control plane and SDK** | No complete Blood runtime exists; Blood community is prolific and lacks infrastructure plumbing | Low-medium: Blood is MIT; anyone can write another in Blood, and several are trying | Low outside Blood; high inside the Blood ecosystem for 6–18 months |
| O6 | **Deterministic, model-checked correctness of the actor lifecycle and store protocol** | Most competitors publish benchmarks, few publish machine-checked state machines, crash-injection coverage and replayable fault traces | Low-medium: a discipline and proof artifact, not a secret | Medium: wins security-conscious adopters and trust |

## 3. The proposed differentiation

**Hemera is the portable actor kernel whose actors declare what must survive and whose runtime finds the cheapest way to keep that promise — anywhere Linux runs.**

Three pillars, in order of importance:

### Pillar A — The Fidelity Ladder (the conceptual contribution)

Every actor manifest declares a minimum required fidelity and an acceptable fallback:

```toml
[fidelity]
require  = "workspace"        # "logical" | "workspace" | "process" | "memory"
prefer   = "memory"
fallback = "workspace"        # what the runtime may use if "prefer" is unavailable
on_degrade = "notify"         # "fail" | "notify" | "silent"
```

Semantics:

| Level | Survives | Cost profile | How Hemera provides it |
|---|---|---|---|
| **F0 `logical`** | Mailbox, timers, application state (actor-native or framework checkpoint), effect journal, audit log | Metadata + serialised state (KB); resume in ms; no process wait | Blood-native state machine; adapter `checkpoint()/restore()`; event-sourced replay |
| **F1 `workspace`** | F0 + workspace filesystem | State + workspace diff/archive; resume in tens of ms to hundreds of ms | Per-actor overlay upper dir captured as content-addressed manifest; restore into fresh cell |
| **F2 `process`** | F1 + live process tree state where the runtime supports cooperative hooks | Backend-specific | Optional: adapter-level `freeze()/thaw()`; CRIU spike only if evidence demands |
| **F3 `memory`** | F1 + full memory, open fds/sockets, in-flight work | Snapshot size ≈ RSS; resume ≈ 0.1–1 s depending on cache; class/runtime locked | External backend adapter: gVisor `runsc` checkpoint/restore first, Cloud Hypervisor/Kata or Agent Substrate/Firecracker later |

**Capability-matched placement.** The scheduler receives workers tagged with what they can honour (isolation class, F-level, runtime version, kernel features). An actor resumes only on a compatible worker. If none exists:

- `on_degrade = "fail"` → actor stays `UNAVAILABLE_FOR_FIDELITY` with an actionable error;
- `notify` → actor runs at the highest available level, logs a degradation event, and the actor can observe `ctx.degraded_from()`;
- `silent` → allowed only when the manifest lists the fallback at creation time; the condition is recorded in the actor's audit log.

This formalises what every platform implements ad hoc. It gives three concrete benefits:
1. **Cost control:** a 2 KB-state MCP server does not pay for a 512 MiB microVM; a browser agent gets F3 where available.
2. **Portability:** the same actor moves from a developer laptop (F1/F2) to a VPS (F1) to a gVisor cluster (F3) without code changes.
3. **Honesty:** guarantees are typed, declared and observable, not implied by marketing.

Related prior art (must be cited, not claimed as invention): Agent Substrate's `MEMORY`/`ROOTFS`/`VOLUMES` taxonomy; E2B's memory vs filesystem-only pause; Daytona's container vs VM snapshot capabilities; Akka/Orleans actor passivation and grain persistence; checkpoint levels in HPC (application-level vs system-level). The narrow novelty claim — *no surveyed system exposes fidelity as a declarative, portable contract with capability-matched placement across pluggable isolation backends and explicit degradation* — is defensible today and should be re-checked before publication.

### Pillar B — The single-binary portable envelope (the deployment contribution)

- **One daemon (`hemerad`) + one CLI (`hemera`).** No Kubernetes, no Docker daemon, no external database server, no message broker. State in a single local store plus content-addressed blob directory under one data root.
- **Runs on a laptop, a $5 VPS, a bare-metal server, an edge box, an air-gapped bastion.** Optional Kubernetes/Helm integration only in Phase 4.
- **Performance envelope from the probe:** Blood binary starts in ~0.5 ms with 1.4 MB RSS; the entire runtime control plane can fit in a few tens of MB. This makes "the runtime lives beside your app" realistic in a way a Go+K8s+Postgres stack is not.
- **Local-first developer loop:** `hemera init` → edit manifest → `hemera actor run` → kill the daemon and watch it recover → `hemera actor suspend/resume`. Hosted sandbox vendors cannot offer this, and Agent Substrate's local loop requires kind + Docker + Go.

### Pillar C — Blood-native kernel and actor SDK (the ecosystem and efficiency contribution)

- **Kernel in Blood:** compiler-enforced ownership/linearity for FDs, tickets and leases (hard-to-leak resources); `needs { Service }` effect rows as the compile-time mirror of runtime capabilities; `pkg/verify` to model-check the lifecycle; `blood test --engine vm` for deterministic fault injection; tiny binaries and startup.
- **Native actor SDK:** `step(state, event) -> (state, effects)`; state must be `Pack`/`Json` serialisable; effects declared in the type system; resources linear.
- **First-class in the Blood package ecosystem** (`blood pkg add hemera`), while adapters keep the runtime open to Python/Node/OCI/MCP.
- **Positioning inside Blood:** "the runtime Blood apps reach for when they need an agent that survives restarts, not just a library." That mindshare is winnable within weeks and costs little to serve.

## 4. What Hemera will *not* differentiate on

- **"Persistent actors and disposable workers."** Now the category definition; we adopt it and say so.
- **Raw memory-snapshot latency at cluster scale.** Use gVisor/Cloud Hypervisor/Agent Substrate as backends; do not enter a benchmark war with Google.
- **Model integrations, prompt tooling, evaluation, observability suites.** Out of scope (non-negotiable #8).
- **A new workflow DSL, broker, container runtime, hypervisor, or K8s distribution.**
- **"Written in Blood" as a standalone pitch.** It is an implementation advantage and an ecosystem wedge, not a reason for a platform team to switch.

## 5. Defensibility — an honest assessment

| Potential moat | Strength | Why |
|---|---|---|
| Idea of the fidelity ladder | **Weak** | Concepts are copied; a well-funded competitor can add a `fidelity` field to its manifest in a quarter |
| Protocol / Actor Contract adoption | **Medium, if it spreads** | Network effects from adapters, SDKs, actor packages and third-party backends; requires open governance and early ecosystem buy-in |
| Single-binary operational simplicity brand | **Medium** | "SQLite/systemd of agent runtimes" is a durable reputation if relentlessly executed; hard for K8s-native architectures to copy |
| Blood-native implementation and community | **Medium inside Blood, weak outside** | 1.7k repos in 18 days is real gravity; Blood is MIT so exclusivity is only speed and quality |
| Verified correctness and security artifacts | **Medium** | Machine-checked lifecycle, published crash-injection results, transparent threat model build trust with technical buyers |
| Data or network effects | **None in v1** | No marketplace, no hosted control plane |

**Implication:** this is an execution-and-positioning play, not a patent play. The plan must reach a credible public 0.1 quickly, nail the single-node experience, and iterate with real MCP/coding-agent users. If adoption does not appear, the differentiation collapses in favour of a narrower niche (`11`).

## 6. Beachhead: MCP servers and local tool agents

The first external users should be people who:

- operate multiple **MCP servers** that are idle most of the time and need per-server state, secrets and egress policy; or
- run **local coding/tool agents** that wait on CI, reviews or human input and lose state when the laptop/server reboots; or
- build agents **in Blood** and need persistence without standing up Kubernetes.

Why MCP is attractive as the first wedge:
- It is a protocol, not a vendor integration; it does not violate the "no integration collection" principle to ship an MCP adapter.
- MCP servers are long-lived, stateful and idle: a near-perfect fit for F0/F1 with optional F3.
- The policy story (per-actor egress + secrets outside the sandbox) is directly useful and demonstrative.
- Blood already ships MCP protocol packages, so a Blood-native MCP actor example is cheap.
- It gives a concrete, memorable demo: "1,000 MCP servers, one laptop, 200 MB of RAM, each wake on tool call in under 50 ms."

## 7. Falsifiers — when to abandon or narrow this differentiation

Watch for these signals during Phases 1–3:

1. **Substrate adds a standalone single-node mode or a non-K8s distribution with F0–F3 manifests.** Pillar B weakens; lead harder on Blood/MCP, or become an adapter ecosystem on top of Substrate.
2. **Hosted vendors add self-hosted single binaries with pause/resume.** The envelope closes; narrow to on-prem/air-gapped and Blood.
3. **The adapter protocol fails to attract a second independent implementation.** Pillar A becomes internal; focus on MCP + Blood actors only and drop generic polyglot ambitions.
4. **Users only ever want F3.** Then the lightweight kernel is overhead and the right move is to contribute adapters to Substrate/gVisor rather than ship a competing runtime.
5. **Most users only want F0.** Then Rivet/Temporal/Blade-style state is enough; the Windows/Linux sandbox machinery is overbuilt and the project should reposition as a Blood-native durable actor library.

The roadmap's gates (`10`) are set so that each falsifier is checked on a defined schedule rather than discovered after a finished build.

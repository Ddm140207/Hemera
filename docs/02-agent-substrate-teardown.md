# 02 — Agent Substrate Teardown

The closest thing in existence to the brief's vision. This teardown exists so that every design decision in `05` and `06` is made against facts, not assumptions.

Source snapshot: `agent-substrate/substrate` at `e25999d9378a3ea22b66ef61b6bc9bb90c92c818` (main, 30 Dec 2026), plus `docs/` fetched 30 Dec 2026. Evidence: **[V]** docs/repo, **[R]** vendor/blog claims, **[U]** unverified.

---

## 1. Facts

| Property | Value |
|---|---|
| Repository | `github.com/agent-substrate/substrate` (docs site `ate.dev`, learning site `learn.agentsubstrate.dev`) |
| Created | 13 May 2026 |
| Stars / forks | 9,418 / 1,093 (30 Dec 2026) |
| Licence / language | Apache-2.0 / Go |
| Version status | **1.0**; README commits to stability of public API, CLI and configuration formats [V] |
| Governance | Donated to the **CNCF** (Google Open Source blog, November 2026); CNCF Slack channels; weekly community meeting [R/V] |
| Distribution | GKE (GA availability announced on Google Cloud blog), self-install on any supported Kubernetes via kind or operator install |
| Tagline | "Zero-trust sandboxing for millions of agents on Kubernetes." "A low-opinion runtime, not an agent SDK." [V] |

**Vendor-stated performance and scale** [R]:
- resume in **under 500 ms**, restoring full memory and filesystem state;
- **more than 500 activations per second**;
- **10x–30x oversubscription** (README; architecture doc says 10x+ density over standard containers);
- demo multiplexing **~250 stateful actors across 8 physical pods**;
- north-star targets in the architecture doc: **100 ms p95 activation latency**, **1 billion agents per cluster**, **1,000 wake-ups/second per cluster**;
- Google Cloud blog title: "Scaling Agent Substrate on GKE: **1M RL sandboxes in 28s**" (not independently reproduced here).

---

## 2. Architecture

```
                    ┌──────────────────────────────────────────────┐
   client / LLM ───▶│  atenet-router (Envoy + ext_proc)            │
   gateway          │  header: ate-target-actor = <atespace>/<actor>│
                    └───────────────┬──────────────────────────────┘
                                    │ 1. need actor → resume?
                                    ▼
                    ┌──────────────────────────────────────────────┐
                    │  ate-api-server                              │
                    │   gRPC API · mTLS + OIDC · OpenFGA per atespace
                    │   scheduler · workflow engine                │
                    │   PostgreSQL (actors, workers, assignments)  │
                    └───────┬───────────────────────┬──────────────┘
                            │ assign                │ snapshot copy/delete
                            ▼                       ▼
         Kubernetes: WorkerPool CRD ──▶ Deployment of warm Worker Pods
                            │                       object storage (GCS/S3)
                            ▼
                    ┌──────────────────────────────────────────────┐
                    │  atelet  (DaemonSet on every node)           │
                    │   node supervisor · snapshot streaming       │
                    │   local snapshot cache · asset cache         │
                    └───────────────┬──────────────────────────────┘
                                    │ gRPC (atunnel mTLS)
                                    ▼
                    ┌──────────────────────────────────────────────┐
                    │  Worker Pod (ateworker-gvisor | -microvm)     │
                    │   Actor sandbox: runsc  OR  Kata + Cloud HV   │
                    │   one actor per sandbox · private netns       │
                    └──────────────────────────────────────────────┘
```

Source: `docs/concepts/architecture.md`, `docs/get-started/overview.md`, `README.md` [V].

**Control plane (`ate-api-server`)** — "small, focused control plane" for high-QPS actor lifecycle: gRPC API, PostgreSQL state store for actors/workers/assignments, scheduler, suspend/resume workflow engine, authentication and per-atespace authorisation via embedded OpenFGA. It deliberately bypasses the Kubernetes API for actor operations because the API server is "not designed to handle millions of resources" and multi-hop reconciliation is too slow. [V]

**`atecontroller`** — reconciles `WorkerPool` CRDs into Kubernetes Deployments and NetworkPolicies. It uses Kubernetes for *infrastructure* lifecycle (low frequency), Kubernetes strengths. [V]

**`atelet`** — node DaemonSet supervisor. Streams snapshot downloads/uploads, keeps a node-local copy of an actor's latest snapshot after suspend so immediate resumes avoid object storage, caches sandbox runtime assets content-addressed, verifies SHA-256 on fetch. [V]

**`ateworker-gvisor` / `ateworker-microvm`** — worker images; one sandbox class per `WorkerPool`. They expose gRPC to `atelet` for `RunWorkload`, `CheckpointWorkload`, `RestoreWorkload`. [V]

**`atenet-router` + `atunnel`** — actor-aware ingress: router inspects `ate-target-actor`, asks the control plane to resume, then opens an mTLS CONNECT tunnel to the worker's `atunnel`. **`atenet-egress`** is the egress gateway that enforces destination policy and injects credentials. [V]

### Resource model [V]
- Global: `Atespace`, `Worker`, `CsiDriver`, `ExternalVolumeClass`, `AccessPolicy`.
- Atespace-scoped: `ActorTemplate` (immutable definition: OCI image(s), config, resources, snapshot policy), `Actor` (instance: identity, location, lifecycle state, snapshot metadata, generation), `Tag` (clone from an actor's snapshot), `ExternalVolume`, `EgressPolicy`.
- Kubernetes CRDs: `WorkerPool` (namespaced), `SandboxConfig` (cluster-scoped; versions/assets for a sandbox class).
- Each `WorkerPool` runs one sandbox class; each `ActorTemplate` selects pools by label selector. **An actor's first snapshot records its sandbox class; every later restore runs on that class.** A `MEMORY` restore also requires a worker with a compatible `sandboxRuntime`. [V]

### Snapshot fidelities [V]
- `MEMORY`: full process memory + filesystem.
- `ROOTFS`: container filesystem bundles (gVisor `runsc` checkpoint bundles or tar of host upper dir for microVM), cold boot on restore.
- `VOLUMES`: durable directory (`durableDir`) data only, cold boot.
- Golden Snapshot: created from an `ActorTemplate` at template creation, used to fast-start new actors without a cold boot.
- gVisor: native checkpoint/restore of the sandboxed process tree; requires a `runsc` version with `--allow-connected-on-save` to work around a network-resumption bug. One Sentry process runs all containers in an actor; per-container CPU/memory limits are accepted but ignored (only actor-level limits enforced). [V]
- microVM: Kata Containers guest on Cloud Hypervisor; **memory-only VM snapshot**, restored with `userfaultfd` demand paging; rootfs upper and durable dirs live on the host and are shared over virtio-fs; minimum guest RAM **128 MiB**; VMM + `virtiofsd` overhead billed to the worker. [V]

### Security model [V]
- Every actor runs in gVisor (`runsc`) or a Cloud Hypervisor/Kata microVM. **Plain Linux containers are not supported.**
- Per-actor short-lived SPIFFE X.509 identity; egress gateway mints per-actor JWTs on demand.
- **Zero credentials in the sandbox:** no actor JWTs, API keys or cloud tokens inside; the egress gateway injects them into approved outbound requests.
- Default-deny networking: private network stack, no lateral actor-to-actor traffic, inbound only via `atenet-router`.
- Sandboxes never talk to snapshot storage directly; `atelet` moves snapshots with per-actor scoped credentials.
- Self-reported maturity gaps in the security doc: delete guarantee "in progress"; worker pods still run as root with `SYS_ADMIN`/`NET_ADMIN`; per-actor encryption and restore re-authorisation "future"; no network policies/quotas between atespaces yet. [V]

### Quickstart requirements [V]
Go, `kubectl`, Docker with buildx, a Linux host, `kind` cluster, PostgreSQL, S3-compatible storage (`rustfs` locally), OTel collector. The demo then creates an actor via `kubectl ate create actor …` and proxies to it with `kubectl ate proxy actor …`.

---

## 3. Strengths to respect

1. **Correct decomposition, already at 1.0.** Actor records and lifecycle live in a purpose-built control plane (Postgres + Go), infrastructure lives in Kubernetes, and data-plane activation bypasses Kubernetes. This is a mature version of the brief's architecture.
2. **Strong default security posture.** VM-grade boundary for every actor, per-actor cryptographic identity, credential injection outside the sandbox and default-deny egress. This is a better security story than any hosted sandbox vendor documents publicly.
3. **Honest snapshot taxonomy.** Separating `MEMORY`, `ROOTFS` and `VOLUMES` is the right way to talk about fidelity; it is the direct ancestor of Hemera's fidelity ladder (we generalise it across non-container actors and add application-level checkpoints).
4. **Performance engineering detail.** Object-store plugin sidecars isolate storage credentials; asset cache is content-addressed and verified; local snapshot locality reduces resume latency; snapshot upload can be synchronous or asynchronous.
5. **Distribution.** GKE availability + CNCF + Apache-2.0 + weekly community meetings. It will be the default answer for "persistent agents on Kubernetes".

---

## 4. Weaknesses and openings

| Weakness (verified unless marked) | Consequence | Hemera opening |
|---|---|---|
| **Kubernetes is mandatory** — even local quickstart needs kind, Docker, Go, Postgres, object store | High floor: no laptop, no single VPS, no edge box, no air-gapped on-prem without a K8s cluster | Single static-ish binary; zero external dependencies in v1; Kubernetes optional at most |
| **Operational surface is large**: API server, controller, node DaemonSet, two worker images, Postgres, object store, OTel, ingress/egress gateways, Envoy | Needs a platform team; slow iteration loop | One daemon + CLI; SQLite + local blob store; `hemera init` to first actor in under a minute |
| **Anchor to container/OCI model** — ActorTemplate is an OCI image; actor execution is always a full sandbox | Cannot cheaply host thousands of tiny, mostly-idle, trusted-native actors; overhead per actor includes sandbox memory | Native in-process Blood actors and lightweight process cells for F0/F1; heavyweight sandboxes only when the fidelity/isolation contract demands it |
| **Fidelity is class-locked** — first snapshot fixes sandbox class; `MEMORY` restore needs compatible `sandboxRuntime`; cannot move between gVisor and microVM | Capacity silos; version upgrades require draining/recording; no graceful degradation | Portable Actor Contract; each checkpoint declares its fidelity + runtime fingerprint; scheduler places by what the host can honour; documented fallback (e.g. F3 → F1 cold boot) |
| **Async suspend can lose recent state** if the node dies before background upload completes (architecture doc explicitly notes this trade-off); local snapshot copy is ephemeral | Durability depends on upload delay policy | Commit-before-release default; explicit `durability: local \\| replicated` policy per actor; no ack to caller until commit point reached |
| **Per-container limits ignored in gVisor**; microVM minimum 128 MiB and VMM overhead charged to worker | Coarse resource control; density floor | Per-actor cgroup accounting in the lightweight path; memory floors only on the microVM backend |
| **No application-level durability (F0)** — there is no notion of an actor state machine with an event log; an actor is an opaque sandbox | Tool/LLM agents that mostly call external APIs pay full-sandbox costs for state that could be checkpointed in microseconds | Fidelity ladder starting at F0; MCP servers and API orchestrators can run with tiny footprint and resume in milliseconds |
| **Worker pods still root with `SYS_ADMIN`/`NET_ADMIN`**; several security controls marked "in progress"/"future" | Attack surface at the node; hardening incomplete | Narrow worker capabilities from day one in the lightweight path (user namespaces, no root, seccomp allowlist); honest documentation of what is and isn't hardened |
| **Heavy dependency chain for contributors**: Go + K8s + gVisor + Kata + Cloud Hypervisor + Envoy | Hard to hack on without a cluster | A single Blood codebase + small C shim; `blood test --engine vm` deterministic suite |
| **Blood-native actors are not a category for it** | The growing Blood ecosystem (24k+ stars, 1.7k repos) will look for something lighter | First-mover in Blood; native SDK with compile-time capability effects |

---

## 5. Should Hemera position as an alternative, a complement, or something different?

- **As a direct competitor at cluster scale: no.** Agent Substrate 1.0 has a head start measured in years of Google engineering, gVisor/Kata expertise, GKE distribution and CNCF governance. A small team cannot out-cluster it.
- **As a complement: partially.** Hemera could one day offer an `agent-substrate` F3 backend adapter. But building Hemera only as a front-end to Substrate would make it a convenience wrapper, violating the brief's non-negotiables.
- **As a different point in the design space: yes.** Hemera is the **portable, fidelity-aware, single-binary actor kernel**: it runs where Kubernetes is not, hosts workloads Substrate cannot cheaply host (in-process Blood actors, tiny MCP servers, application-state actors), and treats F0–F3 as one contract with explicit guarantees. When a customer needs VM-grade multi-tenant isolation at cluster scale today, the honest recommendation may be "use Substrate as the F3 backend, or use Substrate directly" — and that honesty is a feature.

This reframing is developed in `05-differentiation.md`.

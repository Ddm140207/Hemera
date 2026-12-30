# 07 — Technical and Programme Risk Assessment

Scoring: Likelihood (L) and Impact (I) on 1–5; Severity = L × I. Each risk names an **early-warning signal** (how we know it is materialising), a **mitigation**, and the **phase gate** where it is reviewed.

---

## 1. Top risks at a glance

| ID | Risk | L | I | Sev | One-line response |
|---|---|---:|---:|---:|---|
| R1 | Blood is pre-alpha and breaks Hemera's codebase or semantics | 5 | 4 | **20** | Pin releases, vendor a branch, isolate Blood behind the Actor Contract, Rust fallback for the daemon |
| R2 | Blood's ownership checker or compiler has soundness bugs used across a trust boundary | 3 | 5 | **15** | Never place trust in Blood across a security boundary; kernel/C shim/gVisor is the boundary; fuzz + sanitizers + audit |
| R3 | Hemera is perceived as a clone of Agent Substrate / hosted sandboxes and fails to differentiate | 4 | 4 | **16** | Lead with fidelity ladder + single-binary envelope + MCP/Blood beachhead; publish honest comparisons; gates in `05`/`10` |
| R4 | Security incident in the C shim, sandbox defaults or secret handling destroys trust | 3 | 5 | **15** | Minimal C shim, fail-closed defaults, no secrets in cells by default, external security review before 0.2, clear threat model |
| R5 | Full memory snapshot (F3) proves too hard to integrate reliably | 4 | 3 | **12** | F3 is an external backend (gVisor) from the start; F0/F1 are the product; degrade honestly |
| R6 | Crash-consistency bugs (lost events, duplicate effects) | 3 | 5 | **15** | Single SQLite commit point, model checking, crash-injection suite in CI, effect journal with UNKNOWN |
| R7 | No external adoption after launch | 4 | 4 | **16** | Beachhead users (MCP, coding agents, Blood devs) engaged from Phase 1; kill criteria; narrow to a niche if needed |
| R8 | Hosted sandbox vendors or Google ship self-hosted single-binary mode with the same semantics | 3 | 3 | 9 | Speed to 0.1; focus on Blood/on-prem and MCP where they are weakest; be ready to become a backend/adaptor |
| R9 | Performance claims do not hold under real workloads | 3 | 3 | 9 | Hypotheses in `09`, publish only reproducible results, benchmark against baselines before marketing |
| R10 | Small team spreading across cluster/distributed/HA too early | 4 | 3 | 12 | Non-negotiable #5 enforced by Phase-4 gate; single-node MVP only |
| R11 | Blood crypto/TLS or `std.crypto` slips into the design | 2 | 5 | 10 | Hard architectural rule: no Blood TLS/crypto in critical paths; review checklist; UDS-only v1 |
| R12 | Supply-chain risk from Blood packages or fetched native archives | 3 | 4 | 12 | Pin hashes, minimal dependencies, vendor `std-store`, no native archives in core, package-grant review |
| R13 | Workspace snapshot correctness (torn files, hard links, xattrs, large workspaces) | 4 | 3 | 12 | Quiesce before capture, manifest-based restore tests, limits documented, incremental benchmarks |
| R14 | Data loss because single-node has no replication | 3 | 4 | 12 | Document local-durability-only; `hemera backup`/export in Phase 2; optional replicated storage later |
| R15 | Secrets leak via snapshots, logs, adapter protocol or memory | 3 | 5 | 15 | Zero-secret-in-cell default; egress broker; secret redaction; F3 exclusion for material secrets; audit |
| R16 | Adapter protocol is too narrow for real frameworks (OpenAI Agents SDK, LangGraph, Claude, MCP) | 3 | 3 | 9 | Build the three reference adapters in Phase 1–2; protocol versioning; framework-owned checkpointing |
| R17 | Blood community ships a competing full runtime first | 3 | 3 | 9 | Publish design + working probe early; collaborate/absorb rather than duplicate (e.g. `capsula`) |
| R18 | Licensing/governance conflict (Blood MIT, Substrate Apache-2.0/CNCF, future commercial entity) | 2 | 3 | 6 | Apache-2.0 for Hemera, DCO, open spec, no proprietary core features |
| R19 | Legal exposure from running untrusted agent code (abuse, cryptomining, escapes) | 3 | 4 | 12 | Resource limits by default, egress default-deny, abuse documentation, process class explicitly non-hardened |
| R20 | Founder/team burnout from maintaining against daily upstream churn | 3 | 4 | 12 | Automated upstream upgrade lane, pinned versions, realistic cadence, no vanity metrics |

---

## 2. Strategic and market risks

### R3 — "Clone" perception / weak differentiation (Severity 16)
**Why it is likely:** the brief's original elevator pitch is nearly identical to Google Agent Substrate 1.0. Reviewers, investors and developers who know Substrate will ask "why not just use that?". The Blood angle alone does not answer a platform team.

**Mitigation:**
- Reposition as in `05`: **portable, fidelity-aware actor kernel**, not "persistent actors on Kubernetes".
- Make the **fidelity ladder** the headline concept and prove it with a working manifest, CLI output showing `required=F3 actual=F1 degraded=notify`, and a benchmark comparing F0/F1 costs vs F3.
- Own the **laptop/single-VPS/on-prem** story with a 60-second demo and a single binary.
- Anchor in a beachhead (MCP servers; Blood ecosystem) where Substrate is clearly too heavy and hosted APIs cannot follow.
- Publish an honest comparison table (Substrate wins at cluster-scale zero-trust; Hemera wins at lightweight portability and cost-tuned fidelity). Trust is a differentiator.

**Early warning:** launch posts and issue trackers repeatedly ask "how is this different from Agent Substrate?" and the answer is unconvincing.

### R7 — No external adoption (Severity 16)
**Why it could happen:** developers already have E2B/Modal/Rivet/Temporal; Blood developers may prefer libraries (atria, pulse, Blade); the single-node target user (solo dev / small team) has the lowest willingness to pay and high tolerance for ad-hoc scripts.

**Mitigation:**
- Recruit 5–10 design partners from MCP server authors and local coding-agent users during Phase 1; weekly observation, not surveys.
- Measure time-to-first-actor and time-to-first-recovered-actor; optimise ruthlessly.
- Ship examples that solve a whole job: "host 50 MCP servers on one $5 VPS", "a coding agent that survives reboot", "a Blood agent with crash-safe tools".
- If adoption stalls after two quarters, narrow (MCP hosting or Blood ecosystem) rather than broadening features.

### R8 — Competitor moves (Severity 9)
**Scenarios:** Substrate adds a single-node/Kubernetes-free distribution; E2B/Modal launch self-hosted binaries; Rivet adds OS sandbox isolation and OCI; Cloudflare adds on-prem. **Mitigation:** keep the Actor Contract and backends pluggable; if the envelope closes, pivot to the Blood ecosystem + MCP niche or become a fidelity-aware front-end to the best backend. Reassess at every gate.

### R17 — Blood community competitor (Severity 9)
**Evidence it is plausible:** within days of Blood's release, five actor-related projects appeared. A competent community team could assemble a durable actor runtime in weeks. **Mitigation:** publish this blueprint and the working probe; open-source early (0.1 after Phase 1/2); invite collaboration; reuse community work (`capsula`, `pkg/kv`, `bsqlite`, adapters) rather than reinventing. Competing on execution quality and trust artifacts (crash tests, model checks) is achievable; secrecy is not.

---

## 3. Language and toolchain risks

### R1 — Blood pre-alpha instability (Severity 20)
**Evidence:** repo created 12 Dec 2026; 27 patch releases in 18 days; README: "no backward compatibility before 1.0"; no outside pull requests; the probe hit a removed syntax (`let mut`) immediately. [V]

**Mitigation:**
1. **Pin** the exact Blood release and `std-store` digest in `blood.lock`/CI. Never track `dev`.
2. **Upgrade lane:** a weekly (or per-release) CI job attempts the bump and runs the full test suite; bumps only land when green. Budget ~10–15% engineering time for this.
3. **Thin Blood footprint at the edges:** keep the Actor Contract, adapter protocol and persisted formats language-neutral; the daemon is the only large Blood codebase.
4. **Vendor a fork** only if an upstream bug blocks security or correctness; keep patches small and rebased.
5. **Fallback trigger:** if the Phase-0 checklist (`03` §7) fails on a pinned release and a fork cannot fix it in four weeks, implement the daemon in Rust. The CLI could remain in Blood; the protocol is unchanged.
6. **Hire/contract one engineer who knows the Blood compiler** (or contribute to issue triage) so problems are understood rather than guessed.

**Early warning:** > 20% of sprint time spent working around compiler bugs; upstream regression breaking a pinned feature; breaking std API changes weekly.

### R2 — Soundness bugs across a trust boundary (Severity 15)
**Evidence:** Security policy: ownership checker "still accepts some unsafe programs"; native code and `allow_ffi` are trusted; LLVM and `std` are in the trusted computing base. [V]

**Mitigation:** the security boundary is the kernel / gVisor / microVM, not Blood's type system. Actor code is untrusted by definition. The daemon is trusted but exposed to malicious event payloads, manifests and state blobs: fuzz all parsers with `blood test --fuzz`, run ASan/TSan/UBSan builds in CI (`--asan`, `--tsan`, `--ubsan` are documented build flags), avoid `std.Unsafe` in own packages, and perform an external security review before calling any release "hardened".

### R11 — Crypto/TLS slip (Severity 10)
**Mitigation:** lint/checklist rule: imports of `std.crypto`, `pkg/tls`, `pkg/jwt` are banned outside non-security hashing; TLS terminated by Caddy/Envoy; remote auth via audited library; document in `CONTRIBUTING`.

### R12 — Supply chain (Severity 12)
**Mitigation:** v1 uses only Blood's own `std` and a tiny set of first-party packages (`pkg/verify`, `pkg/metrics`, `pkg/otel`, `pkg/log`), each pinned by hash; no third-party packages in the trusted path; C shim compiled from our source only; no `Ffi.archives` fetching in core; `blood pkg fetch --frozen` in release builds; SBOM + reproducible builds (Phase 3+).

---

## 4. Correctness and data risks

### R6 — Crash consistency (Severity 15)
**Failure modes:** acked event lost; duplicate effect execution; state newer than mailbox or vice versa; stale worker commits after failover; torn workspace files.
**Mitigation:**
- Single SQLite transaction is the only commit point for state pointer, `last_processed_seq`, outbox, timers and acks.
- Generation CAS + lease epoch fencing.
- `cgroup.kill` on startup to eliminate orphan writers; `PR_SET_PDEATHSIG` for children.
- Effect journal with `UNKNOWN` state; no silent retries.
- Crash-injection harness across every durability point; model-checked invariants; run under `--engine vm` for determinism and on real disks for fsync behaviour.
**Exit criterion:** 10,000 fault-injected runs with zero lost committed events, zero duplicate committed state transitions, zero orphan cells. (Phase-2 gate.)

### R5 — F3 memory snapshot integration (Severity 12)
**Why risky:** gVisor checkpoint requires compatible `runsc` builds, has known socket-resumption bugs (Substrate needed a flag workaround), is sensitive to runtime version, and snapshot size scales with RSS. Cloud Hypervisor/Kata adds a second heavy stack.
**Mitigation:** don't ship F3 in the MVP; expose a `Shield` backend trait; deliver a gVisor adapter as Phase 3 if and only if users pull for it; record `backend_fingerprint` in manifests; refuse incompatible restores; test restore fidelity in CI on the pinned gVisor build. If gVisor integration exceeds budget, document Agent Substrate/self-hosted E2B as the F3 backend and keep Hemera as the F0/F1/F2 kernel.

### R13 — Workspace snapshot correctness (Severity 12)
**Mitigation:** capture only after quiesce/freeze; manifest-based restore verification (hash every restored chunk); explicit handling list for symlinks, sparse files, hard links, xattrs, permissions, file names (including non-UTF-8 via `OsPath`); fuzz the manifest parser; benchmark 1 GB workspaces; never claim atomic snapshots of files being written by processes outside the cell's cgroup.

### R14 — Single-node data loss (Severity 12)
**Mitigation:** be explicit that local disk is a single point of failure. Provide `hemera state export` and a backup command early; design the blob store so replication to S3-compatible storage can be added without changing manifests; never market as HA.

### R16 — Adapter protocol misfit (Severity 9)
**Mitigation:** write the MCP and Python/OpenAI-Agents adapters before finalising v1 of the protocol; keep payloads opaque bytes plus JSON metadata; negotiate `state_version`; allow adapter-driven checkpoint timing only at quiesce; version strictly.

---

## 5. Security risks

### R4 — Sandbox escape / weak default (Severity 15)
**Mitigation:** see `06` §11: user namespaces + mount + pid + net + uts + ipc, cgroup limits, seccomp allowlist, all caps dropped, no_new_privs, read-only rootfs, tmpfs noexec, no network by default. The C shim is ~500–900 lines, no dynamic allocation on hot paths, ASan/UBSan/TSan tests, `-Wall -Wextra -Werror`, and has a dedicated fuzz target for path and argument parsing. Before 0.2, commission an external review of the shim and sandbox recipe. Never describe `process` class as safe for hostile multi-tenancy.

### R15 — Secret leakage (Severity 15)
**Failure paths:** secrets in snapshots (F3), core dumps, logs, error messages, adapter protocol frames, environment variables passed to children, `/proc/<pid>/environ` of same-UID processes.
**Mitigation:** zero-secret-in-cell default with host-side credential injection; `allow_secret_material` excluded from F3 and requires explicit manifest flag; core dumps disabled (`RLIMIT_CORE=0`); logs redact by key-name policy; adapter protocol carries no secrets; per-actor UID mapping prevents cross-cell `/proc` access in the `process` class; audit secret access.

### R19 — Abuse / legal (Severity 12)
**Mitigation:** document acceptable use; default resource and egress limits; operators are responsible for workloads they host; no public multi-tenant hosted offering by the project itself.

---

## 6. Performance and execution risks

### R9 — Performance claims (Severity 9)
**Mitigation:** every target is a labelled hypothesis in `09`; publish only results produced by the reproducible harness with machine fingerprint, commit SHA and raw data; include negative results; never compare against a competitor's stale or differently-shaped benchmark without re-running it on equivalent hardware.

### R10 — Premature distribution (Severity 12)
**Mitigation:** Phase 4 gate requires: single-node stability (30 days soak), ≥ 10 external production-ish users, measured single-node saturation, and a written distributed design reviewed against non-negotiable #5. Until then, all multi-node requests are answered with "use one bigger node or wait".

### R20 — Sustaining pace (Severity 12)
**Mitigation:** automate the Blood bump lane; keep the core small; avoid a plugin marketplace early; time-box Phase-0 spikes; document decisions (ADRs) so contributors can join; favour boring external components for non-differentiating parts.

---

## 7. Risk review schedule

| Phase | Risks reviewed | Exit gate |
|---|---|---|
| 0 (2 wks) | R1, R2, R6, R15 | Blood pinned toolchain green; crash bake-off done; sandbox shim passes confinement tests; Go/No-Go on Blood |
| 1 (6 wks) | R3, R7, R10, R12, R13 | 60-second demo works; 5 design partners using it; MCP adapter demo |
| 2 (6 wks) | R5, R6, R13, R14, R16 | Fault-injection suite green ×10k; workspace restore verified; export/backup works |
| 3 (5 wks) | R4, R5, R9, R15 | gVisor backend optional and honest; external security review scoped; benchmark report published |
| 4 (8+ wks) | R8, R10, R19 | Pull evidence from ≥10 users before distributed work starts |
| 5 (ongoing) | R3, R7, R17, R18, R20 | Adoption metrics met; governance and funding model decided |

## 8. What would make us stop or change course (pre-committed decisions)

1. **Blood fails two or more Phase-0 spikes and cannot be patched within four weeks** → rebuild the daemon in Rust behind the same contract; keep Blood for CLI/SDK if viable.
2. **No design partner can name a workload they would move to Hemera after the demo** → the single-node thesis is wrong; narrow to MCP hosting as a product, or stop.
3. **Substrate ships Kubernetes-free single-node mode with F0–F3 manifests before Hemera 0.2** → stop competing on the generic runtime; specialise into Blood-native actors and on-prem/air-gap hardening.
4. **A security review finds the process-class boundary unsuitable even for the intended users** → make gVisor the default class and accept the heavier footprint, or restrict to trusted-code use cases.
5. **After two quarters of public 0.1, fewer than five external users run it weekly** → stop infrastructure work; publish learnings; consider contributing the fidelity contract and adapters to an existing project.

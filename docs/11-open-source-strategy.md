# 11 — Preliminary Open Source Adoption Strategy

**Positioning sentence:** *Hemera is the portable actor kernel for agents: actors declare what must survive, Hemera finds the cheapest way to keep that promise — in a single binary, on any Linux box, with no Kubernetes required.*

The strategy follows one principle: **be useful to a specific developer on their first afternoon, then earn the right to be infrastructure.** Stars are an output, never a target.

---

## 1. Lessons from projects that became dependencies

| Project | What actually drove adoption | What Hemera copies | What Hemera avoids |
|---|---|---|---|
| **Docker** | "Works on my machine" solved by one artifact (image) + one command; developer experience beat better-but-harder alternatives (LXC, systemd-nspawn) | A single artifact and a 60-second first run; packaging as the interface | Building a platform ecosystem before the core command is delightful |
| **Bun** | Drop-in replacement with a dramatic single-number speed win, one binary, batteries included, relentless YouTube/blog demos, fast issue turnaround | One binary; measurable "wow" demos (crash recovery in seconds, 100k actors on a laptop); batteries-included stdlib (Blood provides it) | Overclaiming benchmarks; Bun had to walk back some early numbers |
| **Rust** | Stability guarantees + tooling (cargo/clippy/rustup) + a clear identity (memory safety without GC) + governance (RFCs, teams) | A crisp technical identity ("fidelity ladder, zero-idle actors"), disciplined versioning after 0.1, RFC process for contracts | Long pre-1.0 instability without an escape hatch |
| **Zig / early Rust** | Small team, fast releases, direct community access | Speed and transparency | Breaking users weekly without migration tooling; Hemera must add `hemera upgrade` / stable contracts early |
| **SQLite** | Extreme testing discipline, "one file", docs that read like a textbook, public domain | Crash-test reports, "one directory", readable docs | Hiding contributions in a closed team long-term |
| **Erlang/OTP** | The actor/supervision model people trust for decades | Actor lifecycle rigour, model-checked invariants | Heavy syntax barrier; Hemera is polyglot via adapters |
| **systemd / Kubernetes** | Became the default because distros/clouds standardized on them | Becoming the path of least resistance inside an ecosystem (Blood; MCP hosts; Linux distros) | Complexity creep, mandatory daemons beyond one |
| **Temporal / Restate** | Clear category ("durable execution"), strong docs, developer education | Category education ("what fidelity means"), comparison content | Competing on workflow features |

---

## 2. Licence and governance

- **Licence: Apache-2.0** for the runtime, CLI, SDKs and specs. Rationale: explicit patent grant (important for infrastructure), permissive for commercial embedding, familiar to platform teams, compatible with CNCF-style governance. (Blood is MIT; Apache-2.0 code can depend on and be combined with it.)
- **DCO** sign-off, no CLA. Copyright retained by contributors; project operated by a neutral maintainer group.
- **Open specification:** Actor Contract, Adapter Protocol and checkpoint envelope live in `spec/` under a CC-BY-4.0 or Apache-2.0 licence with an RFC process. The spec is useful even if the implementation is not.
- **No open-core withholding.** Everything needed to run Hemera in production is open. If a commercial entity forms later, revenue comes from support, hosted/managed offerings, compliance/audit services and enterprise integrations — never from locking features behind a licence.
- **Governance path:** BDFL with maintainer council in 0.x → public RFCs and a contributor ladder by 0.5 → evaluate CNCF Sandbox/Incubating donation after meaningful external contribution (≥ 3 organisations). Do not seek foundation status before adoption; it is optics without users.
- **Security policy:** `SECURITY.md` with private disclosure, a documented threat model, explicit "out of scope" (process class is not hardened multi-tenancy), published advisories, signed releases with checksums and SBOM.

---

## 3. The first 90 days of public life (after Gate C/D)

Assume a credible 0.1 is ready (Phases 1–3). The public sequence:

**Weeks −4 to 0 (pre-launch):**
- Design partners already running it weekly; collect one real success story (with numbers and permission).
- Docs site live: Quickstart, "What fidelity means" (the flagship explainer), CLI reference, manifest reference, Adapter Protocol, Threat Model, "Process isolation is not hardened multi-tenancy".
- Three runnable demos:
  1. **"1,000 MCP servers on one $5 VPS"** (or as many as fit; honest number) — idle, wake on tool call, kill -9 recover.
  2. **"A coding agent that survives reboot"** — Python adapter, workspace with repo/deps, suspend mid-CI-wait, resume after restart.
  3. **"A Blood agent with crash-safe tools"** — native SDK, effect journal, `hemera actor inspect` shows generation and fidelity.
- Reproducible benchmark harness and report v1 published with raw data.
- Install: signed tarball + one-line script, systemd unit, Docker demo image (for the demo only — runtime does not need Docker), Homebrew tap/AUR community packages if contributors step up.
- `hemera doctor` first-run experience polished; error messages reviewed.

**Launch week:**
- Technical launch post: *"Why we built a fidelity-aware actor runtime in Blood"* — leading with the open problem, the fidelity ladder and measured numbers, not with "we rewrote X".
- Show HN / Lobsters / r/selfhosted / Blood community posts, with an interactive terminal demo and an honest comparison to Agent Substrate, E2B, Rivet.
- Personal outreach to MCP server authors, local coding-agent builders, Blood ecosystem project authors (Blade, atria, pulse, blood-actor, bloodgraph, blood-ritual, capsula). Offer to integrate, co-author adapters, or make their projects the recommended persistence layer.
- Reply to every issue within 48 h for the first month; publish a triage cadence.

**Weeks 1–12:**
- Ship 0.2 with the most-requested gap (likely MCP adapter, egress broker, or arm64).
- Weekly dev log; monthly community call; "fidelity files" — short case studies of workloads and their required fidelity.
- Publish an independent re-benchmark invitation; seed a reproducibility bounty.
- Adapter SDK releases: Python (pip), JS/TS (npm), Blood package. Each with a 5-minute tutorial.
- First external contributor merged; add to CONTRIBUTORS and governance ladder.

---

## 4. Developer experience priorities (what must be excellent)

1. **Time to first actor < 60 s** from download, with zero external services. Measure it; make it a release-blocking metric.
2. **The CLI as the interface.** `hemera init`, `actor create/run/suspend/resume/inspect`, `workers list`, `metrics` — exactly the brief's commands (renamed consistently to `hemera`). `--json` on everything; deterministic exit codes.
3. **Errors that teach.** Every error has a code, a plain-language cause, a concrete fix command and a docs link. Example: `E_FIDELITY_UNAVAILABLE: actor asks for 'memory' but no gvisor worker is registered; install the gvisor backend or set fallback="workspace" (docs/hemera.dev/fidelity)`.
4. **Observability out of the box.** `hemera actor inspect` shows required vs actual fidelity, generation, mailbox depth, last checkpoint duration, wake latency histogram for the actor. `hemera metrics` gives Prometheus text for the node.
5. **`hemera doctor`** checks kernel features (`cgroup v2`, userns, overlayfs, seccomp, pidfd), store integrity, data-root permissions, and prints an honest security profile ("process isolation: NOT hardened for hostile multi-tenancy").
6. **Examples that are real jobs, not "hello world".** MCP filesystem/notes hub; GitHub-issue triage agent waiting on CI; scheduled assistant; Blood tool agent with payments-like effect journal.
7. **Docs as a product.** One concept per page, runnable snippets verified by CI, a migration guide per competitor, and a "fidelity decision tree" diagram.

---

## 5. Compatibility and migration paths

Adoption grows when switching is a weekend, not a rewrite. Planned integration surfaces (in priority order):

| From | Path to Hemera | Effort | Status |
|---|---|---|---|
| **MCP stdio server** | `hemera` MCP adapter launches the existing server unchanged; each tool call is an event; workspace persists | Minutes: write a manifest | Planned Phase 2–3 |
| **Custom Python/JS agent** | AAP v1 process adapter; implement `handle_event`, `checkpoint`, `restore` (~50–150 lines) | Hours | Phase 2 |
| **Blood actor libraries (atria/pulse/Blade pattern)** | Native SDK; import in-process actors as trusted cells, or wrap as actors with persistence | Hours–days | Phase 2–3 |
| **LangGraph / OpenAI Agents SDK / Claude Agent SDK** | Adapter library calling the framework's own checkpointer/session serialisation; workspace snapshot; runtime treats the harness as opaque | Days | Phase 3 examples |
| **crontab + scripts** | Each job becomes an actor; timer triggers events; no rewrite of the script if it can run as a process adapter | Hours | Phase 2 |
| **Docker-only job** | Run existing container via `process`/OCI adapter once available; Linux namespaces + prepared rootfs earlier | Days | Phase 3 |
| **Temporal / Restate / Rivet** | Not a replacement for workflow orchestration; document complementary use. If an actor already stores its state in SQLite (Rivet style), an adapter can import/export it | N/A | Not a migration target |
| **Agent Substrate** | Not a migration target at cluster scale; document Hemera as lightweight edge/on-prem complement and possible F3 backend adapter | N/A | Monitor |

**Never** break stored actor state across minor versions without a documented migration (`hemera state migrate`). State envelope carries `format_version`.

---

## 6. Community and contribution model

- **Where:** GitHub (issues, discussions, PRs), plus a presence in Blood community channels and CNCF Slack only if a relevant channel/working group emerges.
- **Contributor ladder:** contributor → reviewer → maintainer, documented criteria (merged changes, reviews, design reviews, conduct).
- **Good first issues:** adapters, examples, docs, new isolation-backend research spikes, benchmark workloads, distro packaging. Label and curate weekly.
- **RFC process for contracts:** Actor Contract, Adapter Protocol, manifest schema and storage compatibility require an RFC with a 7-day comment period; implementation details do not.
- **Adapter registry:** a simple `adapters/` directory in-repo plus a docs list; later a community-maintained index. No marketplace fees.
- **Blood upstream:** file detailed issues and benchmarks upstream; share the probe corpus; do not demand PR rights. If Blood later accepts contributions, participate.
- **Recognition and trust:** public roadmap, monthly changelog, credits for external contributors in release notes, no ghost-writing under a corporate name.

---

## 7. Trust, security and honesty (non-negotiable for infrastructure)

- Publish the **threat model** and the isolation matrix. State plainly what `process` class does and does not protect.
- Publish **crash-injection results** and the **model-checking artifact**. Correctness reports are a marketing asset that cannot be faked.
- **No benchmark claim without raw data.** Comparison pages link to harness and result files; update when competitors change; thank vendors who correct numbers.
- **Advisory policy:** acknowledge within 48 h, triage 7 days, fix or mitigation for critical issues within 30 days, disclosure coordinated with reporter. CVEs for the runtime; severity rubric published.
- **Reproducible builds** and signed releases by 0.3; SBOM per release.
- **No telemetry** in the runtime by default; none without explicit opt-in and never content.
- **Versioning:** `0.x` may break with migration notes; from 1.0 semantic versioning on CLI/flags/JSON output/AAP/manifest. Storage migrations always provided.

---

## 8. Adoption metrics (what we actually track)

| Metric | Why | Target for 6 months after public 0.1 |
|---|---|---|
| Weekly active installs (`hemera doctor` opt-in usage ping or package downloads proxy) | Real usage, not stars | ≥ 300 weekly active nodes |
| Time to first actor (telemetry in quickstart guide, user-reported) | DX quality | median < 2 min, p90 < 5 min |
| Actors under management (opt-in aggregate) | Depth of use | ≥ 50,000 across users |
| Design partners running ≥ 4 weeks | Retention | ≥ 10 |
| External adapter implementations | Protocol traction | ≥ 3 outside the team |
| External contributors with merged PRs | Community health | ≥ 15 |
| Crash-test pass rate / reopened bugs | Trust | 100% gate on every release |
| Issue first-response time | Responsiveness | median < 24 h |
| Stars / upvotes | Visibility only (never a goal) | reported, not targeted |

---

## 9. Monetisation stance (deferred, stated to avoid ambiguity)

The brief is an open-source strategy first. No company, token or pricing is needed to start. If sustainable funding is required after adoption:

- Support and SLAs for on-prem/regulated users.
- Managed Hemera Cloud (optional hosted control plane) — never required by the open runtime.
- Compliance packs, audit assistance, training.
- Sponsored development of backends (gVisor/microVM adapters) by infrastructure vendors.

Hard rule: **no feature that a self-hosting developer needs is ever held back.** If a commercial model would violate this, prefer donations/sponsorship and grants (e.g., NLnet, Sovereign Tech Fund, CNCF) instead.

---

## 10. Adoption risks and counters

| Risk | Counter |
|---|---|
| "Yet another agent runtime" fatigue | Lead with the specific gap (fidelity ladder + single binary + MCP), not the category; show a 60-second demo and a reproducible benchmark |
| Blood association scares conservative users | Language-neutral contracts; prebuilt binaries; Rust fallback path for the daemon if needed; make "install and run" independent of having a Blood toolchain |
| Google/Substrate gravity | Do not fight at cluster scale; publish honest comparison; integrate as optional F3 backend; win on-prem/edge/MCP/Blood |
| Hosted vendors copy single-node mode | Speed, Blood ecosystem, protocol openness, correctness reputation; stay narrow enough to be clearly better at the wedge |
| Community fragmentation in Blood ecosystem | Collaborate early with Blade/atria/pulse/blood-actor/bloodgraph/capsula; propose Hemera as the shared runtime underneath, not a replacement library |
| Security incident | Conservative defaults, no plaintext secrets in cells, external audit, transparent advisories, fast fixes |
| Maintainer burnout | Scope discipline, gates, automation, documentation, realistic 0.1 scope, say no to premature distribution |

---

## 11. One-line summary for contributors and users

> **Hemera keeps agent actors alive without keeping compute alive.** Declare what must survive; pay only for that; run it on one box today, and on many only when you actually need to.

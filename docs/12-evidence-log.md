# 12 — Evidence Log

Research window: **29–30 December 2026** (UTC). All URLs were accessed during this window unless noted.
Labels: **[V]** full source fetched/read directly; **[API]** GitHub API metadata; **[S]** search-result snippet or secondary summary, full page not read; **[E]** experiment run in this study.

---

## 1. Experiments performed here

| ID | Experiment | Artifact | Result |
|---|---|---|---|
| E1 | Clone `anomalyco/blood` (`dev`), read policy/docs | commit `fe9e6b3d4bf2d181abc70d5f86b3cdfca8105332` | 2,426 compiler `.blood` files (~106 MB); 3,943 std/pkg/app `.blood` files (~124 MB) |
| E2 | Download official Blood v0.0.27 Linux x86-64 archive; verify SHA-256 | `blood-0.0.27-linux-x86_64.tar.gz` | hash `cf8ed842…788a` matched `SHA256SUMS.txt`; `blood 0.0.27 (#b574eb11, store vintage #b6a0044a)` |
| E3 | Build/test generated Hello package (with user-space Clang 18.1.3 sysroot) | WSL2 Ubuntu 24.04, 14 vCPU, 15 GiB | cold 1.27 s / warm 0.87 s; 153,944-byte binary; ~0.50 ms/run over 500 runs; 1,408 KB peak RSS; `--engine vm` test passed; `--emit ir` produced 32 LLVM IR shards |
| E4 | Build/run probe package with C shim + FFI | `research/blood-probe/` | 625 KB binary; JSON 10k actors 840,003 B, encode 1.0–1.1 ms, decode 1.0–2.0 ms; spawn 314–591 µs; namespace mask 127; probe RSS 5,760 KB |
| E5 | GitHub API metadata pulls | repos: `anomalyco/blood`, `agent-substrate/substrate`, `ryuzcorp/blade`, `dylbradley/atria`, `rbobillot/pulse`, `logres-io/blood-actor`, `oieduardorabelo/bloodgraph`, `mikeacjones/temporal-sdk-blood`, `shuv1337/blood-ritual`, `tedin7/capsula`, `build-on-blood/blood-agents` | values quoted in `01`, `03` (stars, creation/push dates, licences, descriptions) |
| E6 | GitHub code search: `topic:blood-lang` + keywords | GitHub Search API | 1,723 repos with topic; actor/runtime/sandbox/orchestration/scheduler/agent-runtime project lists in `01` §6.5 |
| E7 | Clone `agent-substrate/substrate` sparse (docs) | commit `e25999d9378a3ea22b66ef61b6bc9bb90c92c818` | docs read: overview, architecture, resource-model, sandbox-classes, security, quickstart, benchmarking (excerpts), README |

Raw experiment outputs: `research/blood-probe/RESULTS.md`.

---

## 2. Blood sources

| Source | Label | Used for |
|---|---|---|
| `https://github.com/anomalyco/blood` + `/repos/anomalyco/blood` | [V][API] | created 2026-12-12; pushed 2026-12-30; 24,456 stars; 1,143 forks; 3,963 open issues; MIT; language C; default branch `dev`; topics |
| `https://api.github.com/repos/anomalyco/blood/releases` | [API] | v0.0.19 (22 Dec) → v0.0.27 (30 Dec); assets incl. `blood-0.0.27-linux-x86_64.tar.gz` (142.8 MB), macOS arm64, Linux arm64, Windows zip, `SHA256SUMS.txt`, `UPGRADE.md` |
| `README.md` (repo `dev`) | [V] | "early pre-alpha… no backward compatibility before 1.0"; targets table; features; "We're not taking outside pull requests"; packages list; install instructions |
| `.github/SECURITY.md` | [V] | "ownership checker has known gaps"; crypto/TLS unaudited; native code trusted; `caps`/`allow_ffi` caveats; `std.Map` hash warning; Windows experimental; Caddy/nginx/HAProxy recommendation |
| `docs/targets.md` | [V] | CI-tested targets; Windows experimental; Wasm cross-compile; musl; staticlib/dylib notes |
| `docs/guide/concurrency.md` | [V] | `scope`/`fork`/`race`/`all`/`with_timeout`; `PoolTasks` (8 MiB stacks); channels; atomics; deterministic VM (`--engine vm`) |
| `docs/guide/ffi.md` | [V] | `extern service`, `@export`/`@c_fn`, C `sources`/`libs`, `Ffi.archives` SHA-256 rules, Wasm limits, `allow_ffi` |
| `docs/guide/ownership.md`, `docs/guide/language.md`, `docs/guide/effects.md`, `docs/guide/packages.md` | [V] | Language model, linear types, needs/fails, provide/layers |
| `docs/windows-bootstrap.md`, `docs/compiler-workflow.md`, `docs/invariants.md`, `AGENTS.md`, `skills/blood/SKILL.md` | [V] | Self-hosting architecture, bootstrap process, compiler workflow, std API summary, flag list |
| `std/os/*.blood`, `std/sys/*.blood` headers | [V] | `std.os.unix_listen`, `SO_PEERCRED`; epoll; `posix_spawn` in `std.sys.Process`; `io_uring` optional; cgroup/PSI parsers; absence of namespace/mount/seccomp wrappers |
| `pkg/pty/package.blood`, `pkg/pty/pty.blood` | [V] | Example of `ffi: Ffi { symbols, linux: Link { c_sources } }`; `pty.c` fork/exec shell |
| `pkg/kv/README.md`, `pkg/mcp/README.md`, `pkg/verify/README.md`, `pkg/metrics/README.md`, `pkg/otel/README.md`, `pkg/log/README.md`, `pkg/schedule/README.md`, `pkg/pool/README.md`, `pkg/rate` etc. `pkg/cache/README.md`, `pkg/watch/README.md`, `pkg/time/README.md` | [V] | Capability audit of the package ecosystem (summary lines quoted in `03`) |

---

## 3. Agent Substrate sources

| Source | Label | Used for |
|---|---|---|
| `https://github.com/agent-substrate/substrate` + API | [V][API] | created 2026-05-13; 9,418 stars; 1,093 forks; Apache-2.0; Go; default `main`; pushed 2026-12-30 |
| `README.md` | [V] | "1.0", compatibility commitment, zero-trust, <500 ms resume, >500 activations/s, 10x–30x oversubscription, 250 actors on 8 pods, SPIFFE, zero credentials in sandbox, default-deny, framework list, Kubernetes requirement |
| `docs/get-started/overview.md` | [V] | Actor/Worker decoupling, <500 ms restore, GCS/S3 snapshots, atespace, components |
| `docs/concepts/architecture.md` | [V] | Control plane, Postgres, OpenFGA, atelet/ateworker, gVisor/microVM details, routing, storage plugins, golden snapshots, async suspend state-loss caveat, north-star targets (100 ms p95, 1 B agents, 1,000 wake-ups/s) |
| `docs/reference/sandbox-classes.md` | [V] | gVisor vs microVM comparison; 128 MiB floor; per-container limits ignored in gVisor; snapshot formats; class/runtime locking |
| `docs/reference/resource-model.md` | [V] | Resources and CRDs |
| `docs/security/security.md` | [V] | Boundaries, security principles table with "Met / In Progress / Future" statuses; worker pods root with SYS_ADMIN; per-actor encryption future |
| `docs/get-started/quickstart.md` | [V] | Prerequisites: Go, kubectl, Docker buildx, kind, Postgres, rustfs, OTel; commands |
| `docs/guides/benchmarking.md` (excerpts) | [V] | Existence of density/throughput benchmark harness in repo |
| Google Cloud blog: `cloud.google.com/blog/topics/ai-infrastructure/scaling-agent-substrate-on-gke-1m-rl-sandboxes-in-28s` | [S] | "1M RL sandboxes in 28s" headline |
| Google Open Source blog `opensource.googleblog.com/2026/11/sandboxing-untrusted-ai-agents-at-scale.html` | [S] | CNCF donation of Agent Substrate and gVisor (Nov 2026); "actors hold state, workers compute" |
| `kagent.dev/docs/kagent/latest/overview/agent-substrate-architecture/` | [S] | 1,000 actors per worker capacity reported |
| `software`/press: siliconangle, platformengineering.org, solo.io, cloud.google.com blog "open infrastructure for autonomous agents comes to CNCF" | [S] | Context only (not relied on for numbers except as corroboration) |

---

## 4. Competitor and technology sources (web)

All web items below were retrieved as search-result snippets or summaries unless marked [V]. None of the vendor-reported numbers was independently reproduced.

| Topic | Source(s) | Claim used |
|---|---|---|
| E2B persistence | `docs.e2b.dev/sandbox/persistence`, `/api-reference/sandboxes/pause-sandbox`, `/faq/sandbox-lifetime`, `/sandbox/auto-resume`, `/sandbox/filesystem-only-snapshots` [S] | Pause saves filesystem + memory; filesystem-only reboots; paused kept indefinitely unless retention; auto-resume on request |
| E2B pause speed | eased.ai blog [S] | ~4 s per GiB to pause, ~1 s resume (third-party) |
| E2B isolation | `e2b.dev/resources/best-code-execution-sandboxes-for-ai-agents`, `e2b.dev/blog/firecracker-vs-gvisor-for-ai-agent-sandboxes` [S] | Firecracker microVM per sandbox; snapshot memory mapped / page-faulted on restore |
| Modal persistence | `modal.com/docs/guide/sandbox-persistence`, `/sandbox-snapshots`, `/sandbox-lifecycle` [S] | Pause snapshots filesystem; resume new container from snapshot; default 5 min idle, max 24 h |
| Modal memory snapshot | `fleetkit.dev/guides/modal-sandbox` [S] | `_experimental_enable_snapshot=True`, `runtime="vm"` needed for memory-restoring snapshot |
| Daytona | `daytona.io/docs/en/persistence`, `/snapshots`, `/sandboxes`, `daytona.com/docs/cli/sandboxes-and-resources`, `daytonaio/daytona` docs [S] | Containers: filesystem only, no pause, cold snapshot; VM: memory+fs; start cold discards memory; warm pool; ~100 ms start with cached image; 15-min auto-stop reported by blaxel comparison |
| Fly Machines | `docs.fly.io/reference/suspend-resume`, `/machines/machine-states`, `/launch/autostop-autostart` [S] | Suspend preserves CPU regs/memory/fds; resume "a few hundred ms"; suspended machines automatically stopped beyond threshold; auto-stop/auto-start/suspend; not all workloads suspend cleanly |
| Cloudflare | `developers.cloudflare.com/changelog/post/2026-09-30-snapshots/`, `/sandbox/files/save-a-sandbox-automatically`, `/sandbox/files/save-and-restore-a-workspace`, `/containers/guides/snapshots/`, `blog.cloudflare.com/faster-agent-sandboxes`, matthewswong.com summary [S] | Container snapshots 30 Sep 2026; DO alarm auto-snapshot idle sandbox; DO hibernation; `durable_object` scheduling public beta; median start 4.049 s → 648 ms (third-party summary of Cloudflare blog) |
| Vercel Sandbox | `vercel.com/sandbox`, `vercel.com/docs/sandbox/pricing`, `agentsandboxes.org/sandboxes/vercel-sandbox`, `deepinfra.com/blog/best-sandboxes-for-ai-agents`, `vercel.com/kb/guide/vercel-sandbox-vs-daytona.md` [S] | Firecracker; filesystem auto-snapshot on stop, restored on resume (since May 2026); snapshots expire 30 days after last use; pricing $0.128/active CPU-hr, $0.0212/GB-hr |
| Blaxel | `blaxel.ai/blog/ai-sandbox-pricing`, LogRocket comparison [S] | Standby wake 1,924 ms (third-party benchmark); pricing comparison |
| Freestyle | `freestyle.sh/blog/engineering/how-to-deploy-long-running-agents-on-freestyle` [S] | `persistent` vs `ephemeral` vs `resume` VMs |
| Latency comparison | `blog.logrocket.com/comparing-ai-agent-sandbox-platforms-e2b-modal-daytona-and-more` [S] | E2B 662 ms, Blaxel 1,924 ms, Vercel 3,333 ms, Modal snapshot boot 2,347 ms (third-party, methodology unknown) |
| gVisor checkpoint | `gvisor.dev/blog/2026/11/12/checkpoint-restore`, `gvisor.dev/docs/user_guide/checkpoint_restore`, `gvisor.dev/docs/user_guide/fs_snapshot` [S] | Nov 2026 5x improvement; 2 GiB restore 939 ms disk / 71 ms page cache; full process/socket/fs checkpoint; filesystem snapshots |
| Firecracker | `firecracker-microvm/firecracker` snapshot docs; `e2b.com` blog; `dev.to/agentconnect/agent-sandboxes-benchmarked…` [S] | Snapshot/restore GA; ~125 ms boot; memory file mapped; ~0.07 s usable restore in a page-cache benchmark |
| Kubernetes checkpointing | `kubernetes.dev/resources/keps/2008`, `kubernetes.io/docs/reference/node/kubelet-checkpoint-api/`, `criu.org/Kubernetes` [S] | KEP-2008: alpha 1.25, beta 1.30, stable 1.33; CRI/kubelet checkpoint API; forensic focus |
| Agent Sandbox (K8s SIG) | `agent-sandbox.sigs.k8s.io/docs/sandbox/snapshots`, `github.com/kubernetes-sigs/agent-sandbox`, `kubernetes.io/blog/2026/03/20/running-agents-on-kubernetes-with-agent-sandbox/` [S] | Sandbox/SandboxTemplate/SandboxClaim/WarmPool, snapshots, golden-snapshot warm pool, v0.5.x–v1.0.15 releases, March 2026 K8s blog |
| Era of sandboxes / cost | `controlplane.com/blog/post/10-best-ai-agent-infrastructure-platforms-in-2026`, `digitalapplied.com/blog/idle-ai-agent-sandbox-costs`, `upstash.com/blog/ai-agent-sandbox-providers-comparison` [S] | Context: persistent-by-default filesystem snapshots since May 2026; idle cost narrative |
| Wasmtime | `wasi.dev/roadmap`, `github.com/bytecodealliance/wasi.dev/blob/main/docs/roadmap.md`, `wasmcloud.com/blog/wasmcloud-2-5-0-release`, `awesome-sandbox.dev/sandbox/wasmtime`, `whichsandbox.dev/compare/wasm-sandboxes` [S] | WASI 0.3 native async, Wasmtime 46+; no documented live-instance snapshot/restore; no filesystem persistence built in |
| Wasmer | `wasmer.io/posts/wasmer-local-sandboxes-for-ai-agents`, `docs.wasmer.io/edge/architecture`, `awesome-sandbox.dev/sandbox/wasmer`, `createos.sh/vs/wasmer`, `agentsandboxes.org/compare/wasm-vs-wasmer` [S] | WASIX Edge; local sandbox tooling; journal/snapshot claims vary by source; not full native process snapshot |
| Temporal | `temporal.io/blog/temporal-langgraph-plugin-durable-execution`, `output.ai/blog/durable-execution-latency-overhead`, `llms.blog/posts/durable-execution-engines-for-ai-agents-in-production-…` [S] | Durable execution preserves data not execution; history limits 51,200 events / 50 MB, warnings at 10,240 / 10 MB |
| Restate | `restate.dev/vs/temporal`, `restate.dev/blog/durable-execution-benchmark`, `restate.dev/blog/durable-actors` [S] | Virtual Objects, journals, single binary, durable actors running in sandboxes on short-lived compute; vendor benchmark 40×/21× (not used) |
| Rivet | `github.com/rivet-dev/rivet` README, `rivet.dev/changelog/2026-06-16-introducing-the-effect-sdk`, `/2026-10-07-introducing-pi-durable-for-rivet`, `/2026-10-26-introducing-rivet-3-0-preview`, `/2026-11-06-rust-sdk…`, `rivet.dev/actors/docs/state` [V/S] | Actors with SQLite, hibernation, wake on call, sandbox VM option; 72 KB / 4.99 ms p99 vs 512 MiB / 1.70 s vendor claim; 3.0 preview Oct 2026 |
| LangGraph | `docs.langchain.com/oss/python/langgraph/durable-execution`, `/checkpointers`, `openmetal.io` blog, `niteagent.com/blog/durable-execution-agents-2026`, `temporal.io/blog/temporal-langgraph-plugin-durable-execution` [S] | Checkpoints between nodes; InMemorySaver loses on restart; mid-node crash re-executes node; checkpoint ≠ execution |
| DBOS/Inngest/Trigger.dev/Hatchet | `restate.dev/blog/durable-execution-benchmark`, `turion.ai/blog/temporal-vs-restate-vs-hatchet-vs-inngest-durable-execution-agents-2026`, `trigger.dev/production-ai-agent-frameworks-comparison` [S] | Landscape context (F0 durable execution) |
| Kagent + Substrate | `docs.solo.io/kagent/1.0.x/about/substrate-runtime/suspend-and-resume`, `kagent.dev/docs/kagent/latest/overview/agent-substrate-architecture/` [S] | kagent uses Agent Substrate; 1,000 actors/worker capacity |

---

## 5. Blood ecosystem sources

| Project | Source | Label |
|---|---|---|
| `anomalyco/blood` | GitHub API + clone | [V] |
| `ryuzcorp/blade` | README + API (36 stars, Apache-2.0, created 23 Dec 2026, pushed 30 Dec 2026) | [V] |
| `dylbradley/atria` | README + API (1 star, MIT, 27 Dec 2026) | [V] |
| `rbobillot/pulse` | README + API (0 stars, MIT, 27 Dec 2026) | [V] |
| `logres-io/blood-actor` | README + API (0 stars, Apache-2.0, 23 Dec 2026) | [V] |
| `oieduardorabelo/bloodgraph` | README + API (7 stars, MIT, 23 Dec 2026) | [V] |
| `mikeacjones/temporal-sdk-blood` | README + API (0 stars, MIT, 28 Dec 2026) | [V] |
| `shuv1337/blood-ritual` | README + API (0 stars, MIT, 29 Dec 2026) | [V] |
| `tedin7/capsula` | README + API (0 stars, MIT, 30 Dec 2026) | [V] |
| `build-on-blood/blood-agents` | README + API | [V] |
| GitHub search `topic:blood-lang` | Search API | 1,723 total; keyword subsets (actor 4, runtime 36, sandbox 10, orchestration 4, agent runtime 5, scheduler 11) |
| `hashgraph-online/awesome-blood` (322★), `build-on-blood/awesome-blood` (19★), `TechDev009/awesome-blood` (19★), etc. | Search results | [S] |

Note: the search queries were run on 30 Dec 2026 and GitHub search counts are approximate snapshots; star counts change hourly. The claim "actor libraries exist in Blood" is supported by READMEs read directly. The claim "no complete actor runtime with isolation/scheduler exists in Blood" is based on these searches plus reading the READMEs; absence of evidence is not proof, and the landscape should be re-checked before publication.

---

## 6. Things deliberately **not** verified / open questions

1. **No independent benchmark of any competitor** was run. All competitor latency/scale numbers are vendor or third-party claims, labelled as such.
2. **Blood on stock Linux**: the probe used a user-space Clang/glibc sysroot because the WSL image lacked a toolchain. A clean build on a machine with `apt install clang lld` is a Phase-0 item (P0.1).
3. **Blood's native concurrency under high load**, `std.sys.Poll` + `std.tasks` composition, `bsqlite` crash safety, `pkg/kv` crash safety, and Blood's signal handling were not stress-tested here.
4. **Seccomp strict-mode bit** in the probe did not set; not investigated (documented in RESULTS.md).
5. **Google Cloud's "1M RL sandboxes in 28s"** and other Google blog claims were seen only as search snippets; the blog page was not fetched in full.
6. **Rivet's performance numbers** and **E2B's ~4 s/GiB pause** come from vendor/third-party text; not reproduced.
7. **Blood ecosystem search** may miss projects that do not use the `blood-lang` topic or mention the language in indexed fields.
8. **Pricing figures** for hosted vendors are illustrative/from third-party summaries and should be re-checked before any publication.

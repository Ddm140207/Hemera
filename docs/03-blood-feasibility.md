# 03 — Blood Technical Feasibility Assessment

Evidence label: **[V]** verified directly from the cloned repository, the published release, or the probe programs in `research/blood-probe/`; **[R]** reported by the Blood project and not independently verified; **[H]** unverified hypothesis.

Snapshot used: `anomalyco/blood` branch `dev` at `fe9e6b3d4bf2d181abc70d5f86b3cdfca8105332` (30 Dec 2026), release **v0.0.27** (`blood 0.0.27 (#b574eb11, store vintage #b6a0044a)`), archive SHA-256 verified against the published `SHA256SUMS.txt`.

---

## 1. Verdict

| Question | Answer |
|---|---|
| Can Blood implement Hemera's trusted runtime core (daemon, actor model, scheduler, state store client, CLI, SDK, adapter protocol)? | **Yes, with engineering discipline.** Validated: builds fast, tiny binaries, sub-millisecond process start, 1.4 MB RSS, FFI + C shims, structured threads and channels, JSON/state serialisation at millisecond cost for 10k actors. |
| Is Blood production-ready as of 30 Dec 2026? | **No.** Self-described early pre-alpha; no backward compatibility; ownership checker has known gaps; crypto/TLS unaudited; Windows experimental; ~3,963 open issues; project does not accept outside pull requests. |
| Can Blood be the security boundary for untrusted agent code? | **No, and it should not try.** It has no namespace/cgroup/seccomp wrappers, no memory snapshotting, and its compiler safety depends on LLVM, C shims and `std`. Isolation must come from the Linux kernel, gVisor or microVMs. |
| Can Blood handle TLS/identity crypto? | **No.** `std.crypto`, TLS and related packages are explicitly unaudited. Terminate TLS outside Blood (Caddy/Envoy) or link an audited native library. |
| Is Blood a reasonable bet for a new infrastructure project? | **Conditional yes.** The language's maturity risk is real but manageable with a pinned toolchain, thin C shims, an external security boundary, and an exit strategy (the Actor Contract is language-neutral). The payoff is a small, fast, effect-typed runtime aligned with the fastest-growing language community of late 2026. |

**Recommendation:** Blood-first for the control plane and Blood-native actor SDK; kernel isolation via a small audited C shim and pluggable gVisor/microVM backends; cryptography and TLS outsourced. Pin Blood per release; maintain a monthly toolchain-bump lane. If Blood cannot satisfy the Phase-0 checklist in §7 within four weeks, keep the design and implement the daemon in Rust (the Actor Contract and wire protocol are unchanged).

---

## 2. What Blood is, factually

| Fact | Value | Source |
|---|---|---|
| Repository created | 12 Dec 2026 (18 days old at research date) | GitHub API [V] |
| Stars / forks / open issues | 24,456 / 1,143 / 3,963 | GitHub API, 30 Dec 2026 [V] |
| Licence | MIT | repo [V] |
| Releases | v0.0.27 on 30 Dec 2026; 9 releases between 22 Dec and 30 Dec alone (v0.0.19 → v0.0.27), several per day | GitHub releases API [V] |
| Implementation | Self-hosting: compiler written in Blood (2,426 `.blood` files, ~106 MB) with native host bindings; emits LLVM IR; links with Clang 16+ / `lld` / `wasm-ld` | repo `AGENTS.md`, docs [V] |
| Code size | compiler ~106 MB; `std/` + `pkg/` + `apps/` ~124 MB across 3,943 `.blood` files | measured from clone [V] |
| Targets | macOS arm64 (CI), Linux x86-64 (CI, Ubuntu 24.04), Linux arm64 (release CI, QEMU smoke), Linux musl cross-compile, Windows x86-64 **experimental**, Windows arm64 cross-compile only, wasm32-unknown / wasm32-wasip1 cross-compile, iOS/tvOS/visionOS/watchOS staticlib | `docs/targets.md` [V] |
| Language features | Ownership without GC/lifetime syntax, `move`/`mut`/borrow views, linear types, structured concurrency (`scope`, `fork`, `race`, `all`, `with_timeout`), channels, `Shared`, generics, traits, closures, effect rows (`needs`/`fails`), `provide`/`layer` service injection and mocking, `@derive`, compile-time codegen, property tests, deterministic VM test engine, LSP, package manager | repo docs [V] |
| Toolchain requirements on Linux | Clang 16+, glibc 2.27+, x86-64-v3; the release ships `blood` + `std-store` | README [V] |
| Community governance | "We're not taking outside pull requests" (README). Issues and ideas welcome. | README [V] |

**Maturity statements from the project itself** [V]:
- "Blood is early pre-alpha and will change a lot, with no backward compatibility before 1.0."
- "The ownership checker has known gaps."
- "The cryptography and TLS are unaudited. Do not use them in production."
- `requires`/`ensures` contracts are checked at runtime, "not proofs".
- `std.Map` has a predictable hash; use `std.SecureMap` for untrusted keys.
- Native code and `allow_ffi: true` packages run with all of the program's privileges: "It is not a sandbox."
- Windows support is experimental throughout `0.x`.
- The compiler refuses external packages that need host services or native code without explicit grants; this is a supply-chain feature worth relying on.

---

## 3. How the assessment was performed

1. Cloned `anomalyco/blood` (`dev`) and read policy, security, target, concurrency, ownership, FFI, compiler-workflow and invariant documentation.
2. Downloaded the official `blood-0.0.27-linux-x86_64.tar.gz` release inside WSL2 Ubuntu 24.04 and verified SHA-256 (`cf8ed842…788a`).
3. Because the WSL image lacked Clang and libc development files, installed Clang 18.1.3, `lld-18`, glibc headers and `libgcc-13-dev` from Ubuntu's repositories into a user-writable sysroot (no root) and pointed `BLOOD_CC` at a wrapper. **This is a probe-environment workaround, not a Hemera requirement** — a normal Linux dev machine installs `clang` and `lld` via the package manager as Blood documents.
4. Built and ran:
   - a generated Hello package (`blood new hello && blood build && blood test`);
   - a custom probe package (`research/blood-probe/`) with JSON checkpointing of 10,000 actors, `/bin/true` process spawns, 8-way structured parallelism, and an FFI/C shim that forks and exercises Linux namespace and seccomp primitives.
5. Measured build time, binary size, startup, RSS, serialisation/restore, spawn and probe results.

Probe environment: WSL2 kernel 6.6.87.2, 14 vCPU, 15 GiB RAM, Ubuntu 24.04, ext4 on a virtual disk. **These numbers are development sanity checks, not publishable benchmarks.** No KVM, no root, `CapEff=0`.

---

## 4. Measured results

| # | Measurement | Result | Notes |
|---|---|---|---|
| M1 | Cold build, newly generated Hello package | **1.27 s**, 130 MB peak RSS | `blood build` (release default) |
| M2 | Warm rebuild of the same package | **0.87 s**, 70 MB peak RSS | incremental cache |
| M3 | Output binary | **153,944 bytes**, stripped PIE, dynamic deps: `libc.so.6`, `ld-linux` only | `file`, `ldd`, `size` |
| M4 | Process start-to-exit (write `"ok\n"`) | **~0.50 ms/run** over 500 runs | loop timing; includes fork+exec+dynamic link |
| M5 | Peak RSS of Hello process | **1,408 KB** | `/usr/bin/time -v` |
| M6 | Probe build with C shim + FFI | succeeds | 625 KB binary (includes runtime + probe) |
| M7 | Checkpoint: 10,000 actors × (u64 id, str status, 8×u64 messages) → JSON | **840,003 bytes**; encode **1.0–1.1 ms**; decode **1.0–2.0 ms** | two runs |
| M8 | Durable-ish write/read of the 840 KB file | write 5.3–7.2 ms; read 0.13–0.33 ms | `std.sys.write_text` / `Fs.read_text`; not an fsync measurement |
| M9 | `std.sys.Process.run("/bin/true")` | **314–591 µs per spawn** (200 runs, 62.9–118.2 ms total) | `posix_spawn` + wait; `std` has no fork/preexec hook |
| M10 | 8 structured `fork` tasks × 8 M iterations vs 1 task | parallel 13 ms for 8× work; single 4–7 ms | integer dependency chain; speedup 2.5–4.3× on 14 vCPU; sanity only |
| M11 | Unprivileged namespace probe from a Blood FFI call (in a forked child) | mask **127** = user ✓ mount ✓ PID ✓ net ✓ UTS ✓ IPC ✓ `no_new_privs` ✓ | seccomp strict bit (128) did **not** set in this probe; cause not investigated |
| M12 | Probe process peak RSS | **5,760 KB** (10k actors in memory + 840 KB JSON) | `/usr/bin/time -v` |

Raw outputs are in `research/blood-probe/RESULTS.md` and `docs/12-evidence-log.md`.

---

## 5. Capability validation against the Hemera brief

Legend: ✅ present and usable; ◐ present with caveats; ❌ absent; N/A not Blood's job.

| Hemera need | Blood primitive | Status | Evidence / gap | Mitigation |
|---|---|---|---|---|
| Actor identity and record types | structs, enums, generics, newtypes, `@derive` | ✅ | compiler stdlib | — |
| Actor state serialisation | `std.json`, `bind.Pack` (binary), CBOR/msgpack packages | ✅ | M7 | Choose a canonical, versioned encoding per actor |
| Structured concurrency | `scope`, `fork`, `all`, `race`, `with_timeout`, `PoolTasks` (OS threads, 8 MiB stacks), `Channel`, `Mutex`, `Shared`, atomics | ✅ | `docs/guide/concurrency.md` | Worker pools bounded; cancellation semantics documented |
| Thread pool limits | `std.tasks.for_n_bounded` max 64 workers; `scope(max_concurrency=N)` | ◐ | native thread pool, not an async reactor | Hemera needs its own event loop for fds; evaluate `std.sys.Poll`/`uring` |
| Process spawning | `std.sys.Process.run`, `spawn_io`, `spawn_stdin`, `run_batch`; `posix_spawn` with actions/attrs | ◐ | no fork/preexec hook to enter namespaces or set cgroups between fork and exec; M9 | Small C shim (`clone`/`fork` + `unshare` + `setns` + `execve`) exposed via FFI; probe M11 proves FFI path works |
| PID lifecycle, signalling, waiting | `std.sys.Process.kill`, signals package (`std.sys.signals`), `WatchedSpawn`, pidfd constants | ◐ | need to verify pidfd wait in Phase 0 | C shim can `pidfd_open`/`poll` |
| Filesystem | `std.sys.Fs` (open/read/write/read_at/write_atomic/write_durable/locks/DirFd/stat), `std.path`, `pkg/watch` (inotify+epoll) | ✅ | extensive, capability-checked | Workspace snapshots need archive+manifest logic on top |
| Atomic durable metadata | `write_atomic`, `write_durable(path, bytes, SyncMode)`, `Fs.Lock`, dir fsync | ✅ | std | Verify fsync-on-directory semantics in Phase 0 |
| Embedded database | `pkg/kv` (pure-Blood LSM: WAL, MVCC, snapshots, transactions, compaction, repair), `bsqlite` (SQLite reimplementation in Blood), `sql`, `sql.pg`, `pkg/pg`, `pkg/redis` | ◐ | breadth is impressive; maturity and concurrency under crash injection unproven | Phase 0 bake-off: `pkg/kv` vs `bsqlite` vs linking system SQLite through FFI; pick by crash-safety test results |
| Networking | `std.sys.Net`, TCP/UDP, Unix sockets (`std.os.unix_*`, `SO_PEERCRED`), epoll/kqueue (`std.os.poll`), optional `io_uring` | ✅ | std | UDS control plane is straightforward |
| TLS / crypto | `std.crypto`, `pkg/tls`, `pkg/http/tls` exist | ❌ for production | Unaudited; SECURITY.md says use Caddy/nginx/HAProxy or audited native library | No TLS inside Blood v1; local UDS only; remote via reverse proxy or `libsodium`/`rustls` FFI later |
| Isolation (namespaces/cgroups/seccomp) | none in `std`; only cgroup/PSI telemetry *parsers* (`std.sys.telemetry`) | ❌ | grep of std found no unshare/setns/mount/seccomp wrappers | C shim (`sandbox_probe.c` shows feasibility); consider `tedin7/capsula` patterns |
| Process/memory checkpoint | none | ❌ | no heap walking, no CRIU integration | F3 via external backend (gVisor `runsc`, Cloud Hypervisor/Kata, Firecracker) through Shield adapter |
| Deterministic simulation testing | `blood test --engine vm` (fibers, virtual time, `SimClock`, deterministic Tasks), `std.Tape`, property tests + shrinking, `pkg/verify` model checker | ✅ | docs + repo | Major asset: model-check actor lifecycle and scheduler; simulate crashes |
| Observability | `pkg/otel` (traces/metrics/logs, OTLP), `pkg/metrics` (Prometheus exposition), `pkg/log`, `std.Log` | ✅ | packages | Use Prometheus text for `hemera metrics` |
| CLI | `std.cli`, `@derive(cli.Command)`, `pkg/tui`, `pkg/terminal` | ✅ | std | `hemera` CLI native |
| FFI / C ABI | `extern service`, C `c_sources`, `@export`/`@c_fn`, `cdylib`/`staticlib` outputs, WebAssembly | ✅ | M6, M11 | Enables adapters in any language via C ABI |
| Hot reload (dev) | `--emit dylib` + `--export-rt` host state | ◐ | documented for `app.tick --dev` | Could power `hemera dev` actor hot reload later |
| WASM output | wasm32-unknown-unknown, wasm32-wasip1; single-threaded; limited std | ◐ | `docs/targets.md`, `guide/ffi.md` | Optional Wasm actor cell in later phases |
| Cross-compilation | Linux x86-64/arm64, macOS, Windows, Apple mobile targets | ✅ / ◐ | Windows experimental | Linux x86-64/arm64 first |
| Supply chain | package grants (`caps`, `allow_ffi`, `allow_callbacks`), fetched deps can't declare host services without approval, SHA-256 for archives | ✅ | SECURITY.md | Pin package hashes; vendor `std-store` |

---

## 6. Limitations that matter to Hemera

### 6.1 Language and compiler maturity
- **Pre-alpha with no compatibility guarantee.** Releases land multiple times a day; syntax has already changed (`let mut` has been removed, `provide` replaced regions, etc. — observed in the probe: the first builds failed on `let mut` and on escaping inside interpolation). Any Hemera codebase must pin an exact Blood release and re-validate on each bump.
- **No outside pull requests.** Hemera cannot send fixes upstream; it can file issues and, if necessary, maintain a small fork. This is a significant risk for a security-sensitive project. Budget for a vendor branch and track upstream `dev` daily.
- **Ownership checker gaps.** "Safe" Blood code can still crash or corrupt memory according to the project's own security policy. Do not place trust in Blood's type system across a privilege boundary.
- **Compiler size and build cost.** ~106 MB of compiler source; a Hello build already costs 70–130 MB RSS. Building the Blood compiler itself from source is a multi-minute, high-memory operation (not attempted here). Hemera should consume official release binaries and pin hashes, not build Blood from source in CI.
- **Native code is trusted.** The C shim is an unavoidable trusted component. Keep it tiny, linted, ASan/UBSan-tested, and behind typed Blood wrappers.

### 6.2 Standard library and ecosystem
- **Breadth over hardening.** The stdlib and packages are enormous and were written in a very short time (the repository is 18 days old). Quality varies; anything Hemera depends on in the persistence or networking path must be independently stress-tested.
- **No isolation primitives.** `std` stops at libc wrappers and telemetry parsing. Everything sandbox-related is Hemera's C shim and backend adapters.
- **SQLite is a Blood reimplementation (`bsqlite`), not the C library.** It may be excellent, but C SQLite has decades of adversarial testing. Phase 0 must decide between `bsqlite`, `pkg/kv`, and FFI to system SQLite (audited, boring).
- **`std.Map` is not HashDoS-safe**; use `std.SecureMap` for anything attacker-controlled.
- **Wasm is single-threaded and has a partial std.** Wasm cells can only run restricted actor code.
- **Windows is experimental.** Hemera v1 targets Linux only.

### 6.3 Missing features Hemera must build or borrow
1. **Sandboxed process launch**: clone/unshare/setns/mount/pivot_root/cgroup placement/uid_map/gid_map/seccomp/`no_new_privs`/capability drop. All Linux syscalls; C shim ~400–800 lines, plus tests.
2. **Object/process supervision primitives**: pidfd wait, cgroup v2 writers, `cgroup.freeze` for atomic quiesce, `memory.peak`/`cpu.stat` accounting.
3. **Memory snapshot**: only through external backends. Blood cannot snapshot its own heap; even if it could, doing so safely is research-grade (see `06-architecture.md` on why F3 is an adapter, not a Blood feature).
4. **Durable store decision** (above).
5. **Backpressure-aware event loop**: `std.tasks` is a thread pool; a single-node daemon with thousands of sockets/actors likely wants an epoll-driven reactor plus a small compute pool. `std.sys.Poll` and `std.os.poll` exist; whether they compose with `std.tasks` cleanly is a Phase-0 spike.

---

## 7. Phase-0 validation checklist (what remains unproven)

Each item is a small spike with a pass/fail criterion. If items 1–3 fail and cannot be fixed in a vendor fork within four weeks, trigger the Rust fallback for the daemon.

| # | Spike | Pass criterion |
|---|---|---|
| 1 | **Daemon skeleton**: Blood process serves JSON-RPC over Unix socket, handles 1,000 concurrent connections, restarts cleanly | p99 request < 1 ms local; no leaks over 24 h soak |
| 2 | **Durable store**: crash-inject (`kill -9`) 10,000 times during writes for `bsqlite`, `pkg/kv`, and system SQLite via FFI | zero lost committed records, zero corruption, recovery < 100 ms for 100 MB store |
| 3 | **Sandbox shim**: clone→unshare→uid_map→pivot_root→cgroup→seccomp→exec; run `/bin/echo` and a Python script inside | process runs confined; `cat /proc/self/status` shows seccomp filter active; escapes blocked by tests; CPU/memory limits enforced |
| 4 | **Freeze/quiesce**: `cgroup.freeze` a busy actor; snapshot workspace overlay; unfreeze | no torn files; deterministic; measurable freeze latency |
| 5 | **Workspace snapshot**: tar/chunk 100 MB workspace; incremental second snapshot | correctness vs manifest; p95 snapshot < 500 ms warm; restore fidelity byte-for-byte |
| 6 | **Event loop + actors**: 10,000 native actors as state machines on one daemon, mailbox delivery, timers | delivery ordering, no starvation, RSS target |
| 7 | **FFI stability**: C shim linked via official release on Ubuntu 24.04 with stock `clang`/`lld` (no custom sysroot) | clean build, reproducible hash |
| 8 | **Deterministic tests**: actor lifecycle model checked with `pkg/verify`; crash interleavings simulated under `--engine vm` | model covers every state transition; no invariant violations |
| 9 | **Pinned toolchain CI**: Linux x86-64 + arm64, Blood version pinned, upgrade lane | green on two consecutive Blood releases |
| 10 | **Exit strategy check**: wire protocol + Actor Contract documented independently of Blood | a Rust reimplementation of the RPC surface can interoperate |

---

## 8. Architecture split implied by this assessment

```
┌──────────────────────────── Blood (trusted control plane) ────────────────────────────┐
│ hemera CLI · hemerad daemon · actor registry · scheduler · lifecycle state machine     │
│ mailbox/event log · checkpoint manifests · object store · policy engine · SDK · adapters│
│ std.tasks · std.sync · std.sys.Fs · std.sys.Poll · pkg/metrics · pkg/otel · std.cli   │
└───────────────────────────────────────┬───────────────────────────────────────────────┘
                                        │ FFI (extern service) — narrow, typed
┌───────────────────────────────────────▼───────────────────────────────────────────────┐
│ trusted C shim (~500–900 LOC): clone/unshare/mount/pivot_root/cgroup/seccomp/pidfd     │
│   audited, ASan/UBSan/TSan-tested, no parsing, no allocation on hot path                │
└───────────────────────────────────────┬───────────────────────────────────────────────┘
                                        │ syscalls
┌───────────────────────────────────────▼───────────────────────────────────────────────┐
│ Linux kernel: namespaces · cgroups v2 · seccomp-bpf · Landlock · pidfd                │
└───────────────────────────────────────┬───────────────────────────────────────────────┘
                                        │ optional Shield backends (Phase 2+)
              ┌─────────────────────────┼──────────────────────────┐
              ▼                         ▼                          ▼
      gVisor runsc checkpoint    Cloud Hypervisor/Kata      Firecracker (later)
              │
      (crypto/TLS, identity, egress: Caddy/Envoy or audited native libs — never Blood std.crypto)
```

The **Actor Contract** (manifest, adapter protocol, checkpoint/commit rules, wire protocol) is deliberately defined independently of Blood so that the kernel can be re-implemented or partially replaced without breaking actors, adapters or users.

---

## 9. Bottom line

Blood is fast, expressive and remarkably complete for an 18-day-old language; the probe compiled and ran non-trivial systems code (FFI, C shim, threads, serialisation, namespace syscalls) on the first day of investigation with only minor DX friction. It is a credible implementation language for Hemera's kernel.

It is not a credible *trust boundary* or *cryptographic library* yet, and it is unstable. The plan must therefore be: **Blood for the brain, Linux and audited native code for the walls, and a language-neutral contract so that neither bet is existential.**

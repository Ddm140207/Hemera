# 13 — Implementation Report (Prototype)

**Status:** prototype implementation report
**Date:** 2026-12-30
**Artifact inspected:** `hemera/` source tree (Blood 0.0.27), `hemera/hemera` (ELF x86-64, stripped, 1,018,272 bytes, reports `hemera 0.1.0 (prototype; Blood 0.0.27)`), `hemera/bin/hemesandbox` (26,968 bytes), against `docs/08-mvp-specification.md` (FR-1..FR-40, §3) and `docs/06-architecture.md` (planned design).
**Method:** reading of all sources and READMEs under `hemera/`, plus one live probe session in WSL2 (Ubuntu 24.04) exercising the built binary. QA results in `hemera/tests/RESULTS.md` (integration 149/149, crash/recovery 117/117, bench 49/49, adapter suite 17/17, sandbox suite 88/88) are cited where they bear on a requirement; see §4 and §7.

---

## 1. What was built

A single self-contained Linux x86-64 binary, `hemera`, that contains:

- **CLI** (`src/cli.blood`, `src/client.blood`): `init`, `daemon`, `actor create|list|inspect|send|run|resume|suspend|delete`, `workers list`, `metrics`, `doctor`, `version`, `help`, `ping`, and a hidden `__adapter notes|counter|echo` builtin adapter process.
- **Daemon** (`hemera daemon`, `src/daemon.blood`): foreground, single-threaded sequential accept loop on a Unix domain socket `<root>/hemerad.sock`; one flat JSON request per connection (`id, method, name, manifest, kind, payload, flag` → `id, ok, error, message, result`); 4 MiB request-line limit; exclusive data-root lock (`hemerad.lock`); startup recovery of `RUNNING` actors; no TLS/auth; no signal handler.
- **Store** (`src/store.blood`): plain JSON files under the data root (`--root` > `$HEMERA_HOME` > `$HOME/.hemera`): `meta/node.json`, `actors/<name>/meta.json`, `actors/<name>/mailbox.json`, `actors/<name>/workspace/`. `Fs.write_atomic` (temp + fsync + rename) is the commit primitive; `meta.json` holds state, `last_processed_seq`, generation and counters as one commit point. No SQLite, blobs, digests, GC, timers, effects, or audit log.
- **Execution** (`src/runtime.blood`): one CLI command = one synchronous RPC. `run`/`resume` loads pending events (`seq > last_processed_seq`), marks `RUNNING`, executes builtins in-process or a process adapter via `hemesandbox`, commits `meta.json` after every event, then `finish_run` sets `SUSPENDED`, bumps generation once more, clears the mailbox and records timings. Empty mailbox → processed 0, no writes. No cell exists between commands.
- **Builtin actors** (`src/actors.blood`): `builtin:notes` (`add`/`list`/`clear`/`count`, mirrors state to `workspace/notes.json`), `builtin:counter` (`inc`/`get`/`reset`), `builtin:echo` (stateless, reply = payload). They are internal Blood handler functions, not SDK actors.
- **Process adapters** (`src/runtime.blood`, `c/`, `adapters/`): manifest `adapter: "process"` + `command` (split on spaces), launched through `hemesandbox` with `--workspace`, `--memory-mb`, `--pids-max`, `--seccomp basic`; AAP v1 over newline-delimited JSON on stdio (`ready` → `restore`/`restored` → `deliver`/`ack` per event → `quiesce`/`checkpoint` → `shutdown`), 15 s timeout per read. Reference adapter `python-kv` (`adapters/python_adapter.py`, stdlib only).
- **Sandbox** (`c/`, `bin/hemesandbox`): user, mount, PID, net, UTS, IPC namespaces; uid/gid 0 mapped to the invoking user; dropped capabilities; `no_new_privs`; rlimits; x86_64 seccomp-bpf allowlist. No filesystem jail, no cgroups. See `c/README.md` for the explicit limit list.
- **Observability**: `metrics` (8 unlabelled Prometheus metrics; `--json` returns counts) and `doctor` (file-existence probes plus a static security-profile line), both served over RPC by the daemon.

## 2. File-by-file map of `hemera/`

| Path | What it is |
|---|---|
| `hemera` | Built Blood binary (1,018,272 bytes, stripped, dynamically linked to libc + ld only). |
| `package.blood` | Blood package manifest: name `hemera`, version `0.1.0`, entry `hemera.main`. |
| `src/main.blood` | Entry point: strips global `--root`/`--json`, calls `cli_main`. |
| `src/cli.blood` | Argument parsing, all subcommands, usage text, manifest assembly from flags, builtin `__adapter` server. |
| `src/client.blood` | UDS client: connect with retry (~3 s), write one JSON line, read one JSON line. |
| `src/daemon.blood` | RPC dispatch, `actor_view`, text formatting, metrics, `doctor` text, socket accept loop, data-root lock, recovery call. |
| `src/runtime.blood` | `run_actor`, `run_builtin`, `run_process` (sandbox launch + AAP v1), `finish_run`, `record_error`, `recover_actors`, sandbox-binary lookup. |
| `src/store.blood` | Root/paths handling, atomic meta and mailbox read/write, actor create (duplicate check), `remove_tree` delete. |
| `src/protocol.blood` | Persisted/wire types: `Manifest`, `ActorEvent`, `ActorMeta`, `RpcRequest`, `RpcResponse`, `ActorView`, `MetricsCounts`, `RunResult`. |
| `src/util.blood` | Root resolution, path helpers, `valid_name`, `valid_fidelity`, `new_id`, byte/time formatters. |
| `src/actors.blood` | Pure handlers for `builtin:notes`, `builtin:counter`, `builtin:echo` (`ActorReply`). |
| `src/actors_tests.blood` | 21 Blood unit tests for the builtin handlers (error paths, overflow, canonical output). |
| `src/util_tests.blood` | 5 Blood unit tests for name/fidelity validation, manifest defaults/unknown-field decoding, RPC/event round-trip, formatters. |
| `adapters/README.md` | AAP v1 (NDJSON) specification, `python-kv` state/envelope/error contract, transcripts, limits; declares itself authoritative over `docs/06` §12.3. |
| `adapters/python_adapter.py` | Reference stdlib-only Python 3 adapter `python-kv` (F0 state string `{"count":N,"kv":{...}}`; does not read workspace). |
| `adapters/test_python_adapter.py` | Black-box subprocess test suite for the adapter (17 test functions present). |
| `c/README.md` | `hemesandbox` CLI, defaults, guarantees and explicit limits (no fs jail, shared host uid, rlimits only, x86_64 only). |
| `c/hemesandbox.c` | Option parsing, fork/wait orchestration, exit status propagation (125/126/127). |
| `c/sandbox_ns.c`, `c/sandbox_ns.h` | User namespace, uid/gid maps, mount/PID/net/UTS/IPC namespaces, hostname, PID 1 fork with `PDEATHSIG`. |
| `c/sandbox_policy.c`, `c/sandbox_policy.h` | rlimits, capability drop, `no_new_privs`, seccomp-bpf allowlist. |
| `c/test_sandbox.sh` | End-to-end shell suite for the sandbox launcher. |
| `bin/hemesandbox` | Compiled sandbox launcher (26,968 bytes, not stripped). |
| `examples/README.md` | Example manifests, field table, walkthroughs for notes/counter/python-kv. |
| `examples/notes.manifest.json`, `counter.manifest.json`, `python_kv.manifest.json` | 12-key JSON manifests (`python_kv` uses an absolute checkout path for `command`). |
| `scripts/build.sh` | WSL build script: `blood build` then `blood-cc` for `bin/hemesandbox`, prints sizes, smoke-checks the binary. |
| `scripts/integration_test.sh` | QA end-to-end suite: CLI/JSON, built-in actors, error paths, workspace, daemon restart, sandbox isolation (149 checks, all passing in `tests/RESULTS.md`). |
| `scripts/crash_test.sh` | QA crash/recovery suite: `kill -9` recovery, queued-event exactly-once, python-kv persistence, process cleanup, sandboxed-cell probe (117 checks, all passing). |
| `scripts/bench.sh` | QA benchmark: create/send/run latency, wake/checkpoint percentiles, RSS, sizes; writes `tests/bench-results.json` (49 checks, all passing). |
| `tests/RESULTS.md`, `tests/bench-results.json` | QA results report and raw benchmark samples. |
| `docs/REFERENCE.md` | Implementation reference (CLI, RPC, storage, AAP v1, fidelity, discrepancies). |
| `README.md` | Component README (status, quickstart, CLI table, manifest, architecture, limits, tests). |
| `.log` | Empty stray file from a test run; not a source artifact. |

## 3. Functional requirements FR-1..FR-40

Status values: **Implemented** (acceptance flow works end-to-end as written, minors noted), **Partial** (a real subset exists; named gaps), **Not implemented**.

| ID | Requirement (short) | Status | Evidence / files | Notes and gaps |
|---|---|---|---|---|
| FR-1 | One archive, two binaries, libc-only deps | Partial | `package.blood`, `src/main.blood`, `scripts/build.sh`; live `ldd`/`file` | One binary `hemera` contains CLI + daemon (`hemera daemon`) + builtin adapter; no `hemerad`, no tarball. `ldd`: `libc.so.6`, `ld-linux-x86-64` only. `doctor` is an RPC: without a running daemon it fails rc 1 (`cannot connect ...`). |
| FR-2 | `init [--dev]` creates root, config, store, example actor | Partial | `cli.blood:194-201`, `store.blood:14-17`; live | Creates `<root>/{actors,meta}` and `meta/node.json`. No config file, no example actor (`actor list` → `no actors registered`), `--dev` ignored, daemon not started. Re-run is idempotent (atomic overwrite). |
| FR-3 | Foreground/systemd daemon; exclusive lock | Partial | `daemon.blood:278-305`; live | Foreground only; single-threaded accept loop. Lock via `Fs.try_lock_path(<root>/hemerad.lock)` (on disk `.hemerad.lock.lock`); second daemon prints `hemerad: another daemon already holds ...` and exits 1 — not the `E_LOCKED` code. No systemd unit. |
| FR-4 | SIGTERM graceful quiesce, exit ≤ 5 s | Not implemented | `daemon.blood:294-303` | No signal handler; default SIGTERM kills the daemon. No in-flight actor exists between RPCs (synchronous run), so no work is lost at idle, but there is no graceful stop/exit-0 path. Not tested. |
| FR-5 | `create` validates manifest, registers revision, returns `CREATED`; rejection and exit codes | Partial | `daemon.blood:101-130`, `store.blood:73-123`; live | Validates JSON shape, adapter (`builtin:notes|counter|echo`, or `process` with non-empty command), actor name and name match, `fidelity_require` ∈ 4 values. Unknown keys ignored; partial JSON accepted with defaults; duplicate → rc 1 `E_EXISTS` (not 2); no field path; status on create is `SUSPENDED` (not `CREATED`); manifest stored inline in `meta.json`; no revision or `config_digest`. |
| FR-6 | Human name + 128-bit random internal id | Partial | `store.blood:86`, `util.blood:79-82`; live | `inspect` shows `name` and `id`; id is `act-<clock_ns>-<schema>` (live: `act-648238638051-1`), not random and not 128-bit. |
| FR-7 | `run [--event ...] [--wait]` drains pending work | Partial | `cli.blood:240-242`, `runtime.blood:99-140`; live | Drains pending events in seq order and returns after commit. No `--event/-e` parsing (unknown flags silently ignored; live `run e --event inc --payload '{}' --wait` processed 0). `--wait` ignored (run is synchronous). `inspect` shows pending count and `last_reply`, not event history. |
| FR-8 | `send` durable after fsync, returns event id | Partial | `daemon.blood:160-172`, `store.blood:33-55`, `runtime.blood:100-115`; live; `tests/RESULTS.md` | `mailbox.json` written with `Fs.write_atomic` (temp + fsync + rename) before returning; `next_seq` committed to `meta.json` first. Prints `queued event seq=N kind=K` (JSON event with `--json`). Dedupe by `seq > last_processed_seq`. No idempotency key. QA `crash_test.sh`: `kill -9` with 3 queued events preserved `pending_events=3`; after restart one `run` applied all 3 and a second `run` applied none (117/117 checks pass). |
| FR-9 | `suspend` returns after checkpoint commit; no cell | Partial | `daemon.blood:187-196`; live | Marks status `SUSPENDED` (single atomic save if changed); no checkpoint sweep; generation unchanged (live 4 → 4). No cell exists outside a synchronous run. Text: `actor X is SUSPENDED (pending_events=0, compute=0)`. |
| FR-10 | `resume [--wait]` restores committed generation and processes pending | Partial | `daemon.blood:173-186`, `runtime.blood:99-140`; live python-kv | `resume` is the same RPC path as `run`. Builtins restore from the `meta.json` `state` string (workspace files are not read back); process adapters get `restore.state` and answer `restored`. Live: python-kv `get` after `resume` returned `"hola"` from a fresh adapter process. Empty mailbox → processed 0, no writes. |
| FR-11 | `inspect [--json]` shows state, fidelity, generation, depth, timers, totals | Partial | `protocol.blood:89-112`, `daemon.blood:25-54`; live | JSON fields: `name,id,adapter,status,generation,pending_events,events_processed,wake_count,fidelity_required,fidelity_actual,degraded_count,last_error,last_reply,state_bytes,workspace,idle_timeout_s,last_checkpoint_us,last_wake_us,created_ns,updated_ns`. Missing: raw state, timers, resource totals; fidelity is flat fields, not `fidelity.{required,actual,degraded_count}`. Text output is flat `key: value` lines. |
| FR-12 | `workers list [--json]` shows cells with type, state, actor, limits | Partial | `daemon.blood:204-227`; live | Lists actors whose persisted status is `RUNNING`; JSON `{registered_actors, active_cells:[names]}`. Because runs are synchronous and finish before the RPC returns, `active_cells` is always empty while the daemon answers. No cell type or cpu/mem fields. Text hardcodes `cell class: process (namespaces + cgroup limits + seccomp basic)` though no cgroup is used. |
| FR-13 | `metrics [--json]` returns 06 §13 metric set | Partial | `daemon.blood:60-78`; live | 8 unlabelled metrics: `hemera_actors`, `hemera_actors_suspended`, `hemera_actors_failed`, `hemera_events_processed_total`, `hemera_checkpoints_total` (sum of `generation-1`, so per-event commits count), `hemera_degraded_resumes_total`, `hemera_state_bytes_total`, `hemera_idle_compute_millis` (always 0). `--json` returns a JSON counts object. No labels, histograms, mailbox/cell/effect/DLQ/GC/audit metrics. |
| FR-14 | `actor logs`; `actor dlq list/replay/purge` | Not implemented | `cli.blood:206-253`; live | Both → `error: unknown actor subcommand` rc 2. No audit or event log (mailbox emptied after run; only `last_reply`/`last_error` kept), no retry/DLQ. |
| FR-15 | `delete` retires; GC removes blobs; `inspect` → `RETIRED` | Partial | `daemon.blood:197-203`, `store.blood:126-131`; live | Removes `<root>/actors/<name>` immediately (`remove_tree`), workspace included. No `RETIRED` tombstone, no GC; `inspect` afterwards → `E_NOT_FOUND` rc 1. |
| FR-16 | Native Blood SDK `step(state, event, ctx)` | Not implemented | `actors.blood`, `runtime.blood:167-197` | No SDK, step API or template. Builtins are private Blood functions (`handle_notes`, `handle_counter`, `handle_echo`) called by `run_builtin`; no user-supplied native actor code is compiled or loaded. |
| FR-17 | Handlers cannot do ambient I/O; enforced by `needs` rows | Not implemented | `actors.blood`; no compile-fail test | No handler/SDK boundary with capability rows; builtins are pure by construction, runtime does all I/O. |
| FR-18 | Durable events: at-least-once + `last_processed_seq` dedupe | Partial | `runtime.blood:100-115, 182-196, 299-313`; `tests/RESULTS.md` | Pending = `seq > last_processed_seq`; each event commits state, `last_processed_seq`, `generation`, `events_processed` in one atomic `meta.json`. Crash before commit ⇒ redelivery (handler may run again). QA `crash_test.sh` verifies queued events survive `kill -9` and are applied once after restart; there is no systematic crash-injection sweep across every write point (117 targeted crash checks pass). |
| FR-19 | Per-actor FIFO, per-sender order, single writer | Partial | `daemon.blood:294-303`, `runtime.blood:172-192` | Single-threaded daemon yields one total order of sends and one writer per actor; events run in mailbox order. `ActorEvent` has no sender/client field, so per-sender FIFO is not modelled; no two-sender test in this report. |
| FR-20 | Atomic outbox | Not implemented | `protocol.blood:23-29` | No outbox, `ctx.emit`, or actor-to-actor messaging. |
| FR-21 | Durable timers | Not implemented | — | No timers anywhere in runtime, manifest, AAP or inspect. |
| FR-22 | Idle auto-suspend after `idle_timeout` | Not implemented | `protocol.blood:15`, `runtime.blood` | `idle_timeout_s` is stored and accepted on the CLI but never read by runtime or daemon. No scheduler tick. Actors end every run `SUSPENDED` by construction, not via an idle timer. |
| FR-23 | Effect journal and unknown effects | Not implemented | — | No `ctx.effect`, journal, or unknown-effects surface. Side effects by adapters/handlers are not journaled or deduped. |
| FR-24 | Fidelity `require`/`fallback`/`on_degrade` enforced; degradation counted | Partial | `runtime.blood:118-128`, `daemon.blood:27`; live | Enforced at run time, not create. `require` ∈ {`process`,`memory`}: if `on_degrade == "fail"` or `fallback` ∉ {`logical`,`workspace`} → `record_error`, rc 1 `E_ADAPTER`, `last_error` set, event stays pending, generation unchanged (live `memfail`). With `notify` + valid fallback → runs and `degraded_count += 1` per run (live `memnotify`: 1). Gaps: actor is created regardless of policy; `fidelity_actual` = `"logical"` iff `require == "logical"` else `"workspace"` (ignores backend and fallback — `memnotify` with `fallback: logical` reports `fidelity_actual: workspace`); `silent` and fallback ordering not validated; no audit record; only the aggregate `hemera_degraded_resumes_total` metric. |
| FR-25 | cpu/memory/pids/wall limits; OOM → FAILED/retry | Partial | `runtime.blood:224-233`, `c/README.md`, `c/sandbox_policy.c`; live | `memory_mb` → `--memory-mb` → `RLIMIT_AS`; `pids_max` → `--pids-max` → `RLIMIT_NPROC`; process adapters only (through hemesandbox). No `cpu_millis`, `wall_time_s`, cgroups, or OOM policy. Adapter death (including OOM) surfaces as `E_ADAPTER` with `last_error`; actor stays `SUSPENDED`; no `FAILED`, no retry. |
| FR-26 | Generic process adapter speaking AAP v1, F0 + F1 | Implemented | `runtime.blood:210-342`, `adapters/README.md`, `adapters/python_adapter.py`; live | `adapter: "process"` + `command` split on spaces; spawned via hemesandbox (`--workspace`, `--memory-mb`, `--pids-max`, `--seccomp basic`). NDJSON AAP v1: adapter `ready` → `restore`/`restored` → `deliver`/`ack` per event → `quiesce`/`checkpoint` → `shutdown`. F0 = state string in `meta.json`; F1 = persistent workspace directory used as cwd. Reference `python_adapter.py` (stdlib only) passed live put/inc → resume get. Caveats: NDJSON variant, not `docs/06` §12.3; runtime never sends `hello`; 15 s per-line read timeout; adapter-level errors travel inside `ack.reply`, not as an error frame. Adapter test-suite results: see `tests/RESULTS.md`. |
| FR-27 | MCP adapter (SHOULD) | Not implemented | `adapters/` | Only the reference `python-kv` adapter exists. |
| FR-28 | OpenAPI/HTTP ingress (MAY) | Not implemented | `daemon.blood` | UDS only; out of scope for 0.1. |
| FR-29 | Namespaces, cgroups, caps dropped, `no_new_privs`, seccomp, ro rootfs, writable workspace only | Partial | `c/README.md`, `c/*.c`, `runtime.blood:56-67, 217-246` | hemesandbox: user, mount, PID, net, UTS, IPC namespaces; uid/gid 0 → invoking user; hostname `hemera-cell`; all caps dropped; `no_new_privs`; `RLIMIT_CORE/NOFILE/NPROC/AS`; seccomp-bpf x86_64 allowlist (other syscalls kill the process). No cgroups, no read-only rootfs, no filesystem jail (workspace is chdir; host FS visible as invoking user). If the sandbox binary is missing, process adapters refuse to run unless `HEMERA_ALLOW_UNSANDBOXED=1`, which spawns with cwd=workspace and no isolation. Sandbox syscall behaviour was not re-run in this report (`c/test_sandbox.sh` exists). |
| FR-30 | Distinct host UID per cell; actors cannot read each other's files | Not implemented | `c/README.md` ("Shared host user / DAC"), `store.blood` | All cells map to the invoking user; the host filesystem stays visible. Store does not isolate by DAC either: directories 0755, `meta.json` 0644, `workspace` 0755 under default umask (measured). |
| FR-31 | Secrets absent by default, egress denied, `doctor --security` honest | Partial | `daemon.blood:79-86`, `c/README.md`, `runtime.blood:219-246`; live | `doctor` prints existence probes (`cgroup_v2`, `user_namespaces`, `hemesandbox_present`) plus a static `security_profile: process (namespaces+cgroup+seccomp) — NOT hardened for hostile multi-tenancy` line; `--security` is ignored (live: identical output). Inside hemesandbox: new net namespace with loopback only, seccomp allowlist admits loopback-capable socket calls, so no external egress; the unsandboxed path has no isolation. Environment is inherited unmodified (no secrets model or scrubbing). `doctor` does not fail closed; the daemon starts without userns/sandbox. |
| FR-32 | `--allow-trusted`/`class=inproc` marked and off by default | Partial | `daemon.blood:118-121`, `cli.blood:221`; live | `actor create --inproc` sends `flag: "inproc"`; without daemon `--allow-trusted` → rc 1 `E_TRUSTED` (live). With the flag, create succeeds, but there is no in-process actor runtime or `class=inproc` manifest field; builtins are always in-process trusted Blood code regardless of flag; no TRUSTED badge in inspect or metrics. |
| FR-33 | Actor crash: retry up to `max_attempts`, last commit, daemon healthy | Partial | `runtime.blood:199-208, 247-346`; live; `tests/RESULTS.md` | On adapter failure (spawn failure, EOF/pipe close, 15 s timeout, malformed line, ack mismatch, not-ready) the child is aborted, `last_error` saved, status persisted `SUSPENDED`, generation unchanged, mailbox preserved; CLI returns `E_ADAPTER` rc 1 (live: nonexistent command → `adapter closed its pipe or timed out`, `pending_events: 1`). Committed state survives. No retry/`max_attempts`/backoff, no `FAILED`, no DLQ. Code note: an `ack` with non-empty `error` sets `last_error` and does not advance `last_processed_seq` or `events_processed`, yet is counted in `processed`; `finish_run` then increments generation and clears the mailbox, so that event is dropped without a DLQ. |
| FR-34 | Daemon crash: no orphans, recover at committed generation, no acked event lost | Partial | `runtime.blood:349-365`, `daemon.blood:281-293`, `store.blood:33-36`; live `kill -9`; `tests/RESULTS.md` | Startup recovery turns persisted `RUNNING` into `SUSPENDED` with `last_error: "recovered after unclean shutdown"`. Per-event atomic `meta.json` rename is the commit point; dedupe by `last_processed_seq`; lock prevents two daemons. Sandboxed children die via the PDEATHSIG chain; unsandboxed children are not reaped. QA `crash_test.sh` (117/117) verifies `kill -9` after commit and with queued events, state restoration, exactly-once re-run, and no leftover `python_adapter.py`/`hemesandbox` processes per test root; there is no 10,000-run injection sweep. |
| FR-35 | Host reboot: same recovery, doctor integrity check | Partial (unverified) | `runtime.blood:349-365`, `daemon.blood:79-86` | Same startup recovery would apply on boot (atomic rename + fsync assumed). `doctor` has no store integrity check (existence probes only). Not tested here; see `tests/RESULTS.md`. |
| FR-36 | `state export` / `import` (SHOULD) | Not implemented | `cli.blood`, `daemon.blood` | No commands or RPC methods. |
| FR-37 | `init --dev` scaffolds native actor + test; `blood test` workflow | Not implemented | `cli.blood:194-201`; live `init --dev` | `--dev` ignored; only `meta/node.json` created; no template or actor-level test harness. `src/actors_tests.blood` and `src/util_tests.blood` unit-test builtin handlers/helpers only. |
| FR-38 | Actionable errors: code, message, hint; documented `--json` shape | Partial | `cli.blood:128-137, 170-172`, `daemon.blood:10-12`; live | Errors print `error [E_CODE]: message` on stderr, rc 1; usage errors print plain text, rc 2. Codes seen: `E_EXISTS`, `E_NAME`, `E_MANIFEST`, `E_ADAPTER`, `E_TRUSTED`, `E_NOT_FOUND`, `E_IO`, `E_BAD_REQUEST`, `E_UNKNOWN_METHOD`. No `hint`; `--json` does not yield a JSON error object; no error catalogue beyond usage text; no snapshot tests. |
| FR-39 | Docs: README, CLI/manifest refs, AAP spec, threat model, fidelity page, drift test | Partial | `README.md`, `docs/REFERENCE.md`, `adapters/README.md`, `c/README.md`, `examples/README.md`, `docs/01`–`docs/12`, this file | Present: quickstart + CLI table + manifest example + architecture + limits (`README.md`), implementation reference with CLI flags, JSON shapes, RPC, manifest schema, AAP v1, storage/commit/recovery, error codes, security gaps (`docs/REFERENCE.md`), AAP spec + reference adapter, hemesandbox guarantees/limits, examples guide, this report. Missing: standalone threat-model page and "what fidelity means" page (covered as sections in `README.md`/`docs/REFERENCE.md`), automated `--help` docs-drift test; `examples/README.md` walkthrough drift remains (see §6). |
| FR-40 | Examples: notes MCP, Blood counter, Python adapter, crash demo; CI | Partial | `examples/` | Three JSON manifests (notes, counter, python_kv) with walkthroughs in `examples/README.md`. No MCP server example, no native Blood actor, no crash-recovery demo, `python_kv` command is a checkout-specific absolute path, no CI configuration observed under `hemera/`. |

## 4. Non-functional targets (docs/08 §3)

Measurements below come from `hemera/tests/RESULTS.md` (QA, WSL2 Ubuntu 24.04, Linux 6.6.87, 14 logical CPUs, final quiet bench run stored in `tests/bench-results.json`) and are single-host observations, not release-certified percentiles. Only 1,000 actors were benchmarked; 10,000-actor capacity/recovery and cold-build time were not measured.

| Area | Target | Measured / evidence | Status |
|---|---|---|---|
| Idle overhead | 0 CPU, no cell; metadata ≤ 1 KB + state; daemon RSS ≤ 15 MB + ≤ 2 KB/idle actor | No process/cell exists between runs. `meta.json` ≈ 0.6 KB fresh (single probe). Daemon RSS 3,712 KiB with 1,000 idle actors (≈ 3.7 KiB/actor amortized incl. baseline; baseline alone 2,432 KiB). | 0 CPU/no cell met by construction; RSS ≤ 15 MB met; ≤ 2 KB/actor not established (needs 10k-actor run to separate baseline) |
| Native F0/F1 wake | p50 ≤ 20 ms, p95 ≤ 100 ms (≤ 64 KB state, warm cell) | No warm cell exists. Builtin notes 20 rounds × 10 events: p50 256.5 µs, p95 329.5 µs, max 339 µs. Python adapter 20 cold sandboxed runs: p50 38,137 µs, p95 41,450 µs. | Builtin target met; process adapter ~38 ms is cold-spawn cost (no warm pool) |
| Checkpoint | ≤ 10 ms p95 (≤ 64 KB state) | Builtin notes: p50 143 µs, p95 216.55 µs, max 227 µs (20 rounds × 10 events). Python adapter: p50 132.5 µs, p95 205.25 µs. | Met for these state sizes |
| Throughput | ≥ 1,000 durable events/s; ≥ 500 wake/s; ≥ 10k events/s single actor | Notes batch of 200 events: send 200 = 528.3 ms (≈ 379 sends/s), `run` = 29.3 ms → 6,815 events/s in-run, 358.6 events/s end-to-end incl. sends. Create 1,000 actors = 3,015.6 ms (≈ 331.6 actors/s). | Not met at CLI level (1,000 durable events/s end-to-end and 10k events/s single actor not reached); in-run 6,815 events/s |
| Capacity | 10,000 actors on 8 GB; 100,000 on 32 GB | 1,000 actors created and listed (`actor list --json` 13.1 ms). Design: `actor list`/`metrics` read every `meta.json` sequentially. | Not established (only 1,000 tested) |
| Recovery | Ready ≤ 1 s with 10,000 suspended actors; first wake ≤ 100 ms | Startup scans every actor's `meta.json` sequentially; suspended actors otherwise untouched. No 10,000-actor restart measurement; crash tests cover single-root small actor sets. | Not established |
| Build | Cold build ≤ 5 min on pinned Blood | `scripts/build.sh` runs `blood build` + `blood-cc -O2 -Wall -Wextra -Werror`, two consecutive runs passed (`tests/RESULTS.md`). Cold-build elapsed time not recorded. | Not timed |
| Binary size | `hemerad` + `hemera` ≤ 15 MB stripped | `hemera` 1,018,272 bytes (~0.97 MiB, stripped; `ldd`: `libc.so.6`, `ld-linux-x86-64`, vdso) + `bin/hemesandbox` 26,968 bytes = 1,045,240 bytes ≈ 1.00 MiB. | Met on measured size (single binary, not two) |

Additional QA numbers: Python adapter 20 sequential cold invocations measured `count = 20` after 20 `inc` (persistence across fresh sandboxed processes); notes 200-event batch `wake_us` 241 µs, `checkpoint_us` 120 µs; total bench wall 6,781 ms; `scripts/integration_test.sh` 149/149, `scripts/crash_test.sh` 117/117, `scripts/build.sh` 2/2, `adapters/test_python_adapter.py` 17/17, `c/test_sandbox.sh` 88/88. Create 1,000 actors at 3.02 ms/actor misses docs/09 H1 (≤ 1 s) at CLI level because each call is a separate CLI process + fsync'd RPCs; server-side RPC latency is not exposed.

Design-level facts relevant to these targets (from source, not benchmarks):

- Suspended actors hold no process or cell; persistence is `meta.json` + `mailbox.json` + optional workspace files.
- The daemon is single-threaded and handles one request at a time; a slow adapter blocks all other RPCs for up to 15 s per read.
- Each builtin event costs one atomic rewrite of `meta.json` (state string, `last_processed_seq`, generation, counters); `finish_run` rewrites it twice more (status + timing) and rewrites `mailbox.json`.
- Process adapters pay one sandboxed process spawn per `run`/`resume`; single-probe `wake_us` for `python-kv` was 40,511–49,872 µs (~40–50 ms), labelled as one observation.
- Builtin single-probe `wake_us` was 196–695 µs on three runs; not a benchmark.
- `workers.list` computes from persisted status, so `RUNNING` is not observable from another RPC.

## 5. Deviations from the planned architecture (docs/06)

| Planned in docs/06 | Built in prototype | Effect |
|---|---|---|
| Two binaries `hemera` + `hemerad` (§3, §12.1) | One binary; daemon is `hemera daemon` | Single artifact; no `hemerad` name, unit, or PID file. |
| SQLite WAL + content-addressed blob store, generations, GC, fencing `lease_epoch`/CAS (§5) | Plain JSON files; `meta.json` atomic rename is the only commit point; state stored inline; no blobs, digests, GC, retention, fencing | Simpler and dependency-free; per-event full-file rewrite; no multi-generation history. |
| Scheduler/Flow, warm cell pool, worker manager, `hemecell` supervisor (§9, §10) | Synchronous per-command run loop inside the daemon; builtins run in-process; process adapters are spawned per run | No warm cells, no admission/fairness/pre-emption, no cell reuse; idle compute is zero because nothing stays running. |
| Native SDK actors with `step(state, event, ctx)`, `needs` rows, effects/timers/outbox (§4.3) | Three internal Blood handler functions plus the process-adapter path; no SDK, `ctx`, or compile-time capability isolation | No native actor authoring story yet; builtins are trusted first-party code. |
| Lifecycle `CREATED → RESTORING → RUNNING → QUIESCING → COMMITTING → SUSPENDED/FAILED/RETIRED` and model-checked invariants (§8) | Persisted statuses are only `SUSPENDED` and `RUNNING`; create sets `SUSPENDED`; `FAILED`, `CREATED`, `RETIRED` never persisted; `recover_actors` maps leftover `RUNNING` to `SUSPENDED` | Runtime dispatch is simpler; no transient states to observe; I5 enforced only at run time and partially (see FR-24); no `pkg/verify` model checker. |
| JSON-RPC 2.0, versioned methods, `events.subscribe` server push, `hemera.version`, `idempotency_key` (§12.2) | Flat one-shot `RpcRequest`/`RpcResponse` (`id, method, name, manifest, kind, payload, flag`), one request per connection, no push channel, no protocol version, no idempotency key | Internal, unversioned RPC; CLI is the only client. |
| AAP v1 length-prefixed frames with `hello`, `state_b64`, `outbox`, `timers`, `error` (§12.3) | NDJSON AAP v1: `ready`, `restore`/`restored`, `deliver`/`ack`, `quiesce`/`checkpoint`, `shutdown`; state is a JSON string field; runtime never sends `hello`; no `outbox`/`timers`/`state_b64` | `adapters/README.md` declares itself authoritative; `docs/06` §12.3 is stale. `ack.error` path exists in runtime but drops the event (see FR-33). |
| Durable timers, effect journal, outbox, DLQ, retry with backoff, backpressure, per-sender FIFO (§6, §7) | None present | Handlers/adapters own all side effects; delivery is at-least-once with seq dedupe only. |
| Idle auto-suspend scheduler tick, `wall_time_s` freeze, cgroup memory/CPU/pids limits (§9, §10.2) | `idle_timeout_s` stored unused; rlimits `RLIMIT_AS`/`RLIMIT_NPROC` via hemesandbox only | No runaway-handler backstop beyond the 15 s protocol read timeout; memory limit is address space, not RSS. |
| Per-cell user namespace mapped to a distinct unprivileged host UID, read-only rootfs, fresh overlay, cgroup namespace (§10.2, §11) | One user namespace mapping uid 0 → invoking user; host mount tree and host filesystem visible; workspace is chdir only | Not multi-tenant and not a filesystem boundary; `c/README.md` says so explicitly. |
| gVisor / microVM backends, F2/F3, multi-node, TLS/OIDC/RBAC (§10, §11, §14) | None | Declared only in validation (`fidelity_require` may be `process` or `memory`). |
| Config/profile (`--dev`), systemd unit, tarball, `init --dev` scaffold, `status`, `snapshot`/`restore`, `state export`/`import` (§12.1, §14) | Not present; `--dev` and `--wait` are accepted and ignored | Only the commands listed in §1 exist. |
| Structured JSONL logs, per-actor audit journal, OTel traces, §13 metric set (§11.5, §13) | One stderr listening line from the daemon; CLI text output; 8 unlabelled metrics | No log/audit/trace file; metrics are aggregate counts recomputed from all `meta.json` on every call. |
| Fail-closed isolation (release criterion 8; §11) | `doctor` reports probes; daemon starts without sandbox; missing sandbox refuses adapters unless `HEMERA_ALLOW_UNSANDBOXED=1` | Process adapters fail visibly rather than silently degrading, but the daemon itself does not fail closed. |

## 6. Discrepancies between code and existing docs/examples

Actionable drift found at write time:

1. **`examples/README.md` walkthroughs vs. code.**
   - Says `actor create` registers in `CREATED` state; code sets `SUSPENDED` (live output: `status SUSPENDED`).
   - Says `actor inspect notes` shows the state and `fidelity: required=workspace actual=workspace`; code shows flat lines `fidelity_required:` / `fidelity_actual:` and **no state** in text output (`state` is only visible in `--json`? No — `ActorView` has `state_bytes` and `last_reply`, not raw state). The walkthrough's `# state: {"count":8}` / `# state: {"notes":[...]}` comments cannot be observed from `inspect`.
   - Says `actor send` "returns an event id"; text output is `queued event seq=N kind=K` (numeric id equals seq; JSON with `--json`).
   - Uses `--wait` on `run`/`resume`; the flag is accepted and ignored (run is synchronous) — harmless today, misleading as a contract.
   - "On a backend that only offers logical checkpoints, these actors still run, at `logical` fidelity, and `inspect` reports the degradation": no such backend selection exists; `fidelity_actual` is computed from `fidelity_require` (`logical` iff required logical, else `workspace`), and `degraded_count` only moves when `require` is `memory`/`process`.
2. **`adapters/README.md` vs. runtime.** Mostly accurate for the adapter side. Differences: the runtime never sends `hello` (adapter tolerates it), and the runtime enforces a 15 s read timeout per line (`ADAPTER_TIMEOUT_NS` in `src/runtime.blood`) that the README does not mention. The README's "ack with error" advice ("runtime can commit or dead-letter") does not match runtime behaviour: an `ack` with non-empty `error` sets `last_error`, does not advance `last_processed_seq`, yet is counted and the mailbox is cleared at finish (event lost, no DLQ). `docs/06` §12.3 describes the older length-prefixed `state_b64`/`hello`/`error` variant; `adapters/README.md` is what the code implements.
3. **`docs/06` promises absent from code.** SQLite WAL store; blob store and GC; fencing; lifecycle states `CREATED`/`FAILED`/`RETIRED`; scheduler, warm cells, `hemecell`; SDK `step`/`ctx`; effects, outbox, timers, DLQ, backpressure, idempotency keys; JSON-RPC 2.0 with versioned methods and `events.subscribe`; AAP `outbox`/`timers`/`state_b64`; cgroups and read-only rootfs; gVisor/microVM; systemd unit and tarball; structured logs and §13 metrics. See §5.
4. **`workers list` text.** Prints `cell class: process (namespaces + cgroup limits + seccomp basic)`; no cgroup limit is applied anywhere (only rlimits and namespaces/seccomp).
5. **`doctor` probes.** `cgroup_v2` is only `exists("/sys/fs/cgroup/cgroup.controllers")`; `user_namespaces` is `exists("/proc/self/ns/user")`; `hemesandbox_present` is `exists(sandbox_binary())`. The `security_profile` line is a static string, not derived from probes; `doctor --security` is ignored; `doctor` requires a running daemon.
6. **Hardcoded checkout path.** `sandbox_binary()` falls back to `/mnt/c/Users/pator/Desktop/HEMERA/hemera/bin/hemesandbox` after `$HEMERA_SANDBOX_BIN` and relative `bin/hemesandbox`. `examples/python_kv.manifest.json` hardcodes `/mnt/c/Users/pator/Desktop/HEMERA/hemera/adapters/python_adapter.py`; `scripts/bench.sh` and `c/README.md` also embed checkout paths.
7. **`c/README.md` option names/defaults vs. runtime.** README documents `--max-pids` (default 64) and alias `--pids-max`; runtime passes `--pids-max <manifest pids_max>` (default 64, CLI create default 64). The alias matches; no conflict, but the runtime never passes `--cpu-secs`, and `hemesandbox`'s `--workspace` is a chdir, not a jail (README states this).
8. **`fidelity_actual` semantics.** `actor_view` derives `actual` from `require` (`logical` → `logical`, anything else → `workspace`), not from what the run actually used. A `require: memory, fallback: logical, on_degrade: notify` actor that ran at logical state persistence reports `fidelity_actual: workspace`.
9. **`hemesandbox` stderr.** The daemon spawns adapters with `stderr = Stream.Null` (`src/runtime.blood:247`), so adapter diagnostics on stderr are discarded and a failing adapter gives no stderr diagnostic through Hemera (the built-in failure message is only the generic protocol error, e.g. `adapter closed its pipe or timed out`). `c/README.md` correctly says `hemesandbox` itself inherits stdio; the runtime chooses to discard stderr.
10. **Docs added alongside this report**: `hemera/README.md` and `hemera/docs/REFERENCE.md` describe current behaviour, including the `ack.error` event-drop behaviour, `fidelity_actual` derivation and the `.hemerad.lock.lock` backing file. `examples/README.md` and `adapters/README.md` were not edited (outside this workstream's ownership) and still carry the drift listed above.

## 7. Evidence tested

**Source inspection (complete):** all files in §2, `docs/06-architecture.md`, `docs/08-mvp-specification.md`.

**Live probe (WSL2 Ubuntu 24.04, `/tmp` data root, daemon killed at end):**

- `hemera version` → `hemera 0.1.0 (prototype; Blood 0.0.27)`; `ldd` → libc + ld only; size 1,018,272 bytes; `file` → stripped ELF x86-64.
- `init` in fresh root → only `meta/node.json`; `init --dev` → identical; `doctor` before daemon → rc 1 `cannot connect ...`.
- Daemon start → stderr `hemerad: listening root=... recovered=0 socket=...`; `doctor` → 5 probes + `security_profile` line; `doctor --security` → identical output.
- `actor create` with `examples/counter.manifest.json` → `status SUSPENDED`, id `act-<ns>-1`; duplicate → `error [E_EXISTS]: actor already exists`, rc 1; unknown manifest key accepted; partial manifest `{"name":"partial"}` accepted; invalid name (`../x`) → `E_NAME` rc 1; `--inproc` without daemon flag → `E_TRUSTED` rc 1; create with no `-f` → `builtin:notes` defaults.
- `send` ×2 + `run` → processed 2, generation 4 (1 + 2 events + 1), wake_us 695, checkpoint_us 245, reply `{"count":7}`; `inspect --json` fields as listed in FR-11; `suspend` no-op message; `resume` with empty mailbox → processed 0, generation unchanged; `actors/counter/mailbox.json` is `[]` (2 bytes) after run; `meta.json` 604 bytes fresh, 635 bytes after one event.
- `metrics` text (8 metrics) and `--json` counts; `workers list` text and `--json`.
- Fidelity: `memory` + `on_degrade fail` → create rc 0, `run` rc 1 `E_ADAPTER` (`fidelity memory unavailable ...`), `last_error` set, `pending_events: 1`, generation 1; `memory` + `notify` + `fallback logical` → runs, `degraded_count: 1`, `fidelity_actual: workspace`.
- Process adapter `python-kv` via hemesandbox: put + inc → run (processed 2, generation 4, wake_us 49,872, checkpoint_us 140); send get + `resume` (processed 1, generation 6, wake_us 40,511, reply `{"count":5,"value":"hola"}`) — state restored across a fresh adapter process; no leftover `python_adapter.py` processes after runs.
- Process adapter with nonexistent command → `run` rc 1 `E_ADAPTER` (`adapter closed its pipe or timed out`), `last_error` set, `pending_events: 1`, generation 1.
- `run e --event inc --payload '{}' --wait` → processed 0 (flags ignored); `actor logs`, `actor dlq`, `status` → rc 2; raw RPC `actor.snapshot` → `E_UNKNOWN_METHOD`.
- Second daemon on same root → `hemerad: another daemon already holds <root>/hemerad.lock`, rc 1.
- `actor delete counter` → rc 0; `inspect` → `E_NOT_FOUND` rc 1; actor directory removed.
- `kill -9` daemon: socket file stayed behind (removed on next start); restart recovery (`recover_actors`) was checked by source inspection only, not re-run live in this report.
- Single-probe observations: daemon VmRSS 2,432 kB with one registered actor; `meta.json` mode 0644, `actors/` and `workspace/` mode 0755 under a fresh root.

**Repository test and QA results (`hemera/tests/RESULTS.md`, 2026-12-30, WSL2 Ubuntu 24.04, WSL kernel 6.6.87, Blood 0.0.27, `hemera` 1,018,272 B, `hemesandbox` 26,968 B):**

- `scripts/build.sh`: PASS twice consecutively (idempotent); `blood build` → `hemera`; `blood-cc -O2 -Wall -Wextra -Werror` → `bin/hemesandbox`; smoke check ok.
- `scripts/integration_test.sh`: **149 passed, 0 failed** (four green runs; built-in notes/counter/echo, CLI/JSON, error paths, workspace `notes.json`, restart persistence, sandbox isolation probe: hostname `hemera-cell`, PID 1, `CapEff: 0`, `NoNewPrivs: 1`, `Seccomp: 2`, host hostname unchanged).
- `scripts/crash_test.sh`: **117 passed, 0 failed** (`kill -9` after commit and with queued events, state restored, queued events applied exactly once, python-kv persistence/unicode, error replies leave state unchanged, no leftover `python_adapter.py`/`hemesandbox` processes, bogus command → `E_ADAPTER` with daemon healthy, sandboxed process cell probe).
- `scripts/bench.sh`: **49 checks passed, 0 failed**; `tests/bench-results.json` validated; numbers summarised in §4.
- `adapters/test_python_adapter.py`: **17/17**; `c/test_sandbox.sh`: **88/88** (two earlier test-script bugs fixed by the Shield master; the README limitation about PID-1 ignoring unhandled `SIGTERM` is confirmed).
- Source build note from QA: at QA start `blood build` failed on removed `let mut` syntax in `src/daemon.blood`/`src/client.blood`; fixed by the implementation owner during the session, not by QA.
- No runtime bugs were found by QA in the built-in actors, CLI/JSON outputs, workspace persistence, process adapter protocol, crash recovery/exactly-once delivery, or sandbox cell execution.

## 8. Next steps / priority fixes

Correctness and contract:

1. Enforce or clearly reject the fidelity contract at `actor.create`; compute `fidelity_actual` from the backend/fallback actually used, not from `require`; validate `on_degrade`/`fallback` values and fallback ordering.
2. Fix the `ack.error` path in `run_process`: today the event does not advance `last_processed_seq` but is counted, the mailbox is cleared and generation bumps — either retry, move to a real DLQ, or stop the run without clearing the mailbox.
3. Decide the semantics of `suspend` (checkpoint commit vs. marking only) and document `generation` arithmetic (`1 + events + 1` per non-empty run); ensure `inspect` can show raw state so examples and operators can verify checkpoints.
4. Make builtin restore read the workspace mirror (or drop the claim that F1 is a restore source); add a real workspace F1 story before advertising workspace fidelity.
5. Make process-adapter commands sandbox-relevant paths configurable (remove the hardcoded `/mnt/c/...` fallback in `sandbox_binary()` and the absolute path in `examples/python_kv.manifest.json`); document `HEMERA_ALLOW_UNSANDBOXED=1` as dev-only.
6. Add a SIGTERM handler that stops accepting, closes the socket, and exits 0; keep the data-root lock message stable (consider an `E_LOCKED` code in a `status`/lock RPC).

Missing 0.1 mechanics (largest gaps first):

7. Crash-injection harness and published `tests/RESULTS.md` numbers for FR-8, FR-18, FR-33, FR-34, FR-35 and the §3 NFR targets; do not ship performance claims without it.
8. Retry policy (`max_attempts`, backoff), `FAILED` state, DLQ (`actor dlq`), and poison isolation (FR-14, FR-33); then `actor logs` / audit trail.
9. Timers (FR-21), effect journal (FR-23), outbox/actor-to-actor messaging (FR-20), and the SDK boundary (`step(state, event, ctx)` with `needs` rows, FR-16/17).
10. Idle auto-suspend scheduler or remove `idle_timeout_s` until it works (FR-22); limits: `cpu_millis`/`wall_time_s`, cgroup v2, OOM policy (FR-25).

Isolation and security:

11. Treat `process` class as "not hardened": add cgroups, read-only rootfs or mount jail, per-cell host UID mapping, and define what happens when user namespaces are unavailable (fail closed or explicit operator override) (FR-29, FR-30, FR-31).
12. Remove `cgroup limits` from `workers list` text or implement cgroups; make `doctor` derive its profile from probes and add store integrity checks; add `--security`.

Developer surface and docs:

13. Remove or implement `--dev` (`init --dev`, daemon dev profile) and the `--inproc`/`--allow-trusted` path (real inproc class and TRUSTED badge, or drop the flag); implement `--event` on `run` or reject unknown flags instead of silently ignoring them; fix or document `--wait`.
14. Align `examples/README.md`, `docs/06` §12.3/§5/§8/§12/§13 and `adapters/README.md` with behaviour (state visibility, `CREATED`, fidelity display, 15 s timeout, `ack.error`, `stderr = Null`); the README, implementation reference (CLI/RPC/manifest/AAP/storage) and security/fidelity sections now exist in `hemera/README.md` and `hemera/docs/REFERENCE.md` — add a `--help` drift check and standalone threat-model/fidelity pages if required by the release gate.
15. Add `hint` to RPC errors and a JSON error shape; add error snapshot tests (FR-38).
16. Expand metrics toward `docs/06` §13 (labels, wake/checkpoint histograms, mailbox depth, cells, DLQ, effects, degraded by actor) or document the reduced set; add structured logs/traces.
17. Consider `state export`/`import` and an example crash-recovery demo plus CI config (FR-36, FR-40) once the crash harness exists.

---

## 7. Addendum - post-review hardening (30 Dec 2026, main agent)

After this report's first draft, the independent review (`docs/14-code-review.md`) was run and its highest-severity findings were fixed in the prototype:

| Review finding | Resolution |
| --- | --- |
| C-01 `ack.error` dropped events | Adapter error now aborts the run with `E_ADAPTER` / `last_error`; the event and all later events stay durably queued, earlier commits are kept (`runtime.blood`) |
| H-01 rename-only metadata commits | `meta.json` and `mailbox.json` now use `std.sys.Fs.write` (temp + fsync + atomic rename + parent dir fsync) (`store.blood`); benchmark numbers moved accordingly (see `hemera/tests/RESULTS.md` addendum) |
| H-02 SIGPIPE on early client disconnect | Daemon calls `Process.ignore_sigpipe()` at startup; verified with 30 early-disconnect clients (`daemon.blood`) |
| H-03 one bad actor dir aborted recovery | Recovery skips unreadable actor directories and continues (`runtime.blood`); verified with an orphan `actors/ghostdir` plus a `RUNNING` actor |
| H-04 unbounded adapter line | 16 MiB protocol-line cap (`runtime.blood`) |
| H-05 adapter could clear `PDEATHSIG` via `prctl` | seccomp filter now allows only safe `prctl` options; `PR_SET_PDEATHSIG` returns `EPERM` (Shield master) |
| H-06 socket permissions / peer identity | Socket created with mode `0600` via `unix_listen_with_mode`; daemon rejects peers whose effective UID differs from its own; data files are created `0600` by `Fs.write` |
| M-02 Python adapter crashed on `1e400`/NaN/huge values | Adapter rejects non-finite/unsafe JSON values as `{"error":"invalid payload"}` and validates restored state; edge probe verified |
| M-03 false cgroup claims | `workers list` and `doctor` now state "no cgroups, no fs jail" honestly |
| M-04 phantom RUNNING actor on storage error | Dispatch calls recovery before returning `E_IO` for a failed run |
| L-06 hard-coded sandbox path | Replaced by `/proc/self/exe` -> `<exe dir>/bin/hemesandbox` resolution with relative fallback |
| - | `examples/README.md` rewritten to match implemented behaviour (stale `--wait`/inspect/fidelity claims removed) |

Final verification on the durable build: `blood check` ok; `blood test` 26/26; integration 149/149; crash 117/117; bench 49/49 checks; sandbox 88/88; Python adapter 17/17. Final durable benchmark highlights: notes round wake p50 3.5 ms, checkpoint p50 7.5 ms; 200 notes events 876 ms (~228 events/s with one fsynced commit per event); 1,000 sequential actor creates 11.96 s; daemon RSS after 1,000 idle actors 3,712 KiB. Raw data: `hemera/tests/bench-results.json`.

Remaining documented gaps after hardening: no cgroup resource enforcement (`--memory-mb`/`--pids-max` are rlimits only), no filesystem jail (`--workspace` is `chdir`), socket-only local auth (no TLS), sequential daemon (an idle client can block the accept loop), single-node only, no SQLite/blobs/GC/scheduler/warm pool/timers/effects/outbox/F2/F3/gVisor, and the generation counter counts per-event commits as checkpoints.

**Late hardening (after the Review master's final snapshot):** H-01 idle-client blocking fixed (non-blocking reads with ~200 ms cap, blocking writes restored for large responses: ping while an idle client is connected returns in ~140 ms); Python adapter now also rejects lone-surrogate keys as invalid payload. Final re-run after these fixes: build PASS, integration 149/149, crash 117/117, bench 49/49, sandbox 88/88, adapter 17/17, `blood test` 26/26.

---

## 8. Cross-platform compatibility (Windows / macOS) - added after review hardening

The runtime was extended so the same actor semantics work on Windows and macOS:

- **Transport abstraction (`src/transport.blood`)**: Linux/macOS keep the UDS transport; Windows uses a loopback TCP listener on an ephemeral port with a per-daemon token written to `<root>/hemerad.addr` and checked on every RPC (`E_AUTH`). `RpcRequest` gained an optional `token` field (empty on Unix). Client connect retry and timeouts are preserved; Windows daemon closes sockets through `std.sys.Net`.
- **Process adapters**: Linux still requires and uses `bin/hemesandbox` (fail closed). Windows/macOS run process adapters directly (`std.sys.spawn_stdin`, cwd = actor workspace, stderr discarded) in **documented compatibility mode with no kernel sandbox**; `doctor` and `workers list` state this explicitly. `util.resolve_root` falls back to `%USERPROFILE%\\.hemera` on Windows.
- **Windows build**: Blood 0.0.27 Windows release + LLVM 18.1.8 `clang.exe`/`lld-link.exe` + MSVC 14.44 / Windows SDK 10.0.26100 (`scripts/build_windows.ps1`). Native `hemera.exe` is 1,034,240 bytes.
- **Windows verification (`scripts/test_windows.ps1`)**: **27 passed, 0 failed** - version/init, TCP daemon start + addr file, doctor compatibility reporting, notes create/send/run/inspect JSON/workspace file, list, queued event survival across `kill -9` daemon + exactly-once dedupe, Python process adapter inc/put and state restore after restart, no leftover adapter processes, memory-fidelity refusal keeps event pending, delete, actor list JSON, metrics JSON, workers compatibility text, path-traversal rejection, wrong-token `E_AUTH` rejection.
- **macOS**: Unix transport + compatibility-mode process spawning; build/test scripts `scripts/build_macos.sh` / `scripts/test_macos.sh` provided. Blood 0.0.27 cross-target IR emission for `macos-arm64` succeeds (46 LLVM IR shards). **Not executed on macOS hardware in this environment**; no macOS kernel sandbox is implemented.
- **Portable benchmark (`scripts/bench_portable.py`)**: stdlib-only harness run on Linux WSL2 and native Windows; raw JSON in `tests/bench-results-linux.json` / `tests/bench-results-windows.json`; comparison table in `tests/PLATFORM_BENCHMARKS.md`. Headline (Linux -> Windows): notes wake p50 2.40 ms -> 3.10 ms; checkpoint p50 4.46 ms -> 4.88 ms; 200-event run 476 ms (420 ev/s) -> 1,049 ms (191 ev/s); sequential creates 9.26 ms -> 13.94 ms/actor; Python adapter cold wake p50 41.2 ms -> 86.7 ms; daemon RSS 2,560 KiB -> 6,016 KiB (different accounting). Directional single-machine numbers, not published claims.
- **Regression check**: Linux suites re-run after the transport changes - integration 149/149, crash 117/117, bench 49/49, sandbox 88/88, adapter 17/17, `blood test` 26/26, build PASS.

---

## 9. Performance optimization round (30 Dec 2026) - beating the Python baselines

After the first cross-tool comparison (`hemera/tests/COMPARISON.md`), Hemera's durable per-event commit was ~2.26 ms/event - slower than a resident Python worker committing each event to SQLite WAL+FULL (~0.91 ms). The store and runtime were optimized:

1. **Append-only commit journal (`journal.log`)** replaces full-file rewrites: each commit appends one JSON `ActorMeta` line with `O_APPEND` + fdatasync; `meta.json` is a non-fsynced atomic snapshot refreshed at quiesce; loader replays journal lines with `commit_seq` newer than the snapshot (`src/store.blood`).
2. **Write-ahead mailbox log (`mailbox.log`)**: `actor send` appends one fsynced line instead of rewriting `mailbox.json` + `meta.json`; `next_seq` is derived from the maximum durable sequence.
3. **Group commit per run**: events are durable in `mailbox.log` before `run`; intermediate per-event journal lines are appended without syncing and flushed by one final synced commit in `finish_run`. Crash mid-run replays from the mailbox; verified `kill -9` at 382/800 events -> 418 pending -> replay -> exactly 800 unique notes, second run processed 0.
4. **Removed the extra durable RUNNING record**; startup recovery of a persisted RUNNING state still works.

Results (same machine, `scripts/bench_compare.py` / `scripts/bench_portable.py`; raw JSON `tests/bench-compare-linux.json`, `tests/bench-results-linux.json`, `tests/bench-results-windows.json`):

| Metric (Linux WSL2) | Before optimization | Final optimized |
| --- | ---: | ---: |
| Notes batch run (200 events wall) | 476 ms (420 ev/s) | **22.0 ms (9,083 ev/s)** |
| Per-event durable commit (batch) | 2.26 ms/event | **0.109-0.132 ms/event** |
| Single-event wake p50 | 1.83 ms | **0.093 ms** |
| Single-event checkpoint p50 | 3.50 ms | **1.111 ms** |
| Python sandboxed adapter cold wake p50 | 38.1 ms | **31.8 ms** |
| Python resident SQLite WAL+FULL baseline | 0.91-0.93 ms/event | 0.93 ms/event (Hemera batch **7-8.5x faster**) |
| Python fsync-JSON baseline | 1.84 ms/event | 1.84 ms/event (Hemera batch ~15x faster) |
| Python spawn-per-event baseline | 20.1 ms/event | 19.6 ms/event (Hemera batch ~150-180x faster) |
| Docker `alpine true` baseline | 393 ms | 393 ms (Hemera batch ~3,000x faster) |
| Windows native notes batch run (200 events wall) | 1,049 ms (191 ev/s) | **281.4 ms (711 ev/s)** |
| Windows wake p50 / checkpoint p50 | 3.10 / 4.88 ms | **1.10 / 2.73 ms** |

Regression status after optimization: Linux integration 149/149, crash 117/117, bench 49/49, sandbox 88/88, adapter 17/17, `blood test` 26/26; Windows suite 27/27 rebuilt with the same optimized code. Remaining headroom: single-event durable checkpoint (~1.11 ms vs raw SQLite commit 0.93 ms) is roughly parity; a pre-opened journal fd / SQLite-class backend could close the last gap.

---

## 10. 100,000-event stress test and second optimization round (30 Dec 2026)

`scripts/bench_100k.py` ran three 100k-event scenarios on fresh roots (`tests/bench-100k-linux.json`, report `hemera/tests/BENCHMARK_100K.md`):

| Scenario | Bulk send | Run (wall) | Result |
| --- | ---: | ---: | --- |
| counter 100k `inc` | 47.0 ms (2.13M ev/s) | **28.1 ms (3.56M ev/s)** | `{"count":100000}`, second run 0, extra single event -> 100005 |
| notes 100k `add` (state 1.4 MB) | 69.3 ms (1.44M ev/s) | **46.0 ms (2.18M ev/s)** | 100,000 unique notes in order; list reply 1.4 MB verified |
| counter 100k + `kill -9` before run | 47.8 ms | 35.6 ms after restart | `{"count":100000}`, exactly once |

Failures/bottlenecks found at 100k and fixed:
1. No bulk ingest -> added `actor send-batch --file` / `actor.send_batch` RPC (chunked, one fdatasync per batch; 1.4-2.1M events/s).
2. Built-in handlers decoded/re-encoded full state per event (O(N²)) -> `actors.apply_batch` single decode/apply/encode (100k notes in 46 ms).
3. Per-event journal lines carried the full state (would write ~70 GB for 100k notes) -> one synced commit per run at quiesce; events durable in mailbox.log before run; mid-run crash replays (verified 100k notes killed mid-run -> 100k unique).
4. O(N²) mailbox dedupe -> O(N) monotonic sequence dedupe.
5. Every send/inspect/run parsed the whole 100k mailbox -> `next_seq` persisted before append; fast path when `last_processed_seq + 1 >= next_seq` skips mailbox load (second run 20 -> 2.8 ms, inspect 20 -> 3.4 ms, single send after 100k 22.7 -> 7.4 ms).
6. Huge replies duplicated in journal/meta and stale journal lines re-parsed -> persisted reply capped 64 KiB (full reply still returned), journal compaction when state > 256 KiB, mailbox truncation after committed run when mailbox.log > 256 KiB (counter data dir 8.8 MB -> 2.2 KB; notes 15.1 -> 4.6 MB).

Post-optimization regressions all green: Linux integration 149/149, crash 117/117, bench 49/49, sandbox 88/88, adapter 17/17, `blood test` 26/26; Windows rebuilt (1,058,304 B) and 27/27 pass. Latest portable benchmark: Linux 200-event batch **5.9 ms (33,641 ev/s)**, wake p50 **10 us**, checkpoint p50 **1.066 ms**; Windows native batch **18.1 ms (11,055 ev/s)**, wake p50 **29.5 us**, checkpoint p50 **1.605 ms**. Vs baselines: batch **~14x faster than SQLite WAL+FULL**, ~29x faster than Python fsync JSON, ~313x faster than spawn-Python-per-event; single-event durable checkpoint ~1.47 ms vs 1.0 ms raw SQLite commit (parity-ish; wake 6 us).

---

## 11. Isolation parity round (final build, 30 Dec 2026)

Closing the gaps vs Docker found in the comparison:

- **Linux `hemesandbox` (130/130 checks):** Landlock ABI 3 filesystem **write-jail** (writes/creates/removes/truncates only inside the actor workspace + `/dev/null`; reads host-wide; `--fs-jail auto|strict|off`) and **cgroup v2** enforcement (`memory.max`, `memory.swap.max=0`, `memory.oom.group=1`, `pids.max`, cleanup after exit, `--no-cgroup`); when started outside the delegated user slice (`/init.scope`), the helper auto-reexecs through `systemd-run --user --scope` to enter a delegated cgroup. Files: `c/sandbox_fs.c/h`, `c/sandbox_cgroup.c/h`, `hemesandbox.c`; `scripts/build.sh` updated to compile the new sources.
- **Windows `hemesandbox.exe` (28/28 checks, 147,968 B, only `KERNEL32.dll`):** native launcher using **Job Objects** (`PROCESS_MEMORY`/`JOB_MEMORY` from `--memory-mb`, `ACTIVE_PROCESS` from `--pids-max`, optional `JOB_TIME`, `KILL_ON_JOB_CLOSE`, `DIE_ON_UNHANDLED_EXCEPTION`), handle-list stdio passthrough, parent-death watchdog (~5 ms), exit code/error semantics 125/126/127. Runtime on Windows now resolves/launches `bin\hemesandbox.exe` (env `HEMERA_SANDBOX_BIN` override; relative candidates) and falls back to plain process only if missing. `doctor` and `workers list` report the Job Object profile. Files: `c/hemesandbox_win.c`, `c/test_sandbox_win.ps1`, `c/README_WINDOWS.md`, `bin/hemesandbox.exe`.
- **Verification:** Linux integration 149/149, crash 117/117 (probe adapter updated to write its probe file inside its workspace, as the write-jail now enforces), bench 49/49, sandbox **130/130**, adapter 17/17, `blood test` 26/26; 100k scenarios correct; Windows 27/27 + `c/test_sandbox_win.ps1` 28/28.
- **Final numbers:** Linux built-in batch 200 events 4.6 ms (43,803 ev/s), wake p50 10 us, checkpoint p50 1.09 ms; Python adapter cold with Landlock+cgroup 68.5 ms p50 (was 35.8 ms without; systemd-run re-exec + isolation overhead; still ~7x faster than Docker Python 479 ms); Windows batch 19.8 ms (10,123 ev/s), wake 25.5 us, checkpoint 1.54 ms, Python adapter 92.4 ms p50; 100k counter run 31.2 ms (3.20M ev/s), notes run 47.7 ms (2.10M ev/s).
- **Remaining gaps vs Docker:** filesystem read isolation (no mount/rootfs jail; reads host-wide same uid), no OCI image build/pull/run ecosystem, no bridge networking/DNS/volumes/secrets, no full cgroup CPU/IO controllers or cgroup namespace, Windows has Job Object limits but no FS jail/restricted token/AppContainer, macOS still compatibility mode; process-class boundary is not VM-grade multi-tenant hardening (gVisor/microVM/Agent Substrate/E2B remain stronger for hostile tenants).

---

## 12. Full 10,000-event benchmark (final build, Linux + Windows)

`scripts/bench_10k.py` ran 5 scenarios x 10,000 events on fresh roots on both platforms (`hemera/tests/bench-10k-linux.json`, `bench-10k-windows.json`, report `hemera/tests/BENCHMARK_10K.md`); all scenarios `correct=true`.

| Scenario (10k events) | Linux | Windows native |
| --- | ---: | ---: |
| counter run / send | **12.8 ms (779,192 ev/s)** / 14.7 ms (680,456 ev/s) | 21.6 ms (462,982 ev/s) / 34.3 ms |
| notes (140 KB state) run / send | **11.7 ms (851,466 ev/s)** / 21.3 ms | 23.2 ms (431,732 ev/s) / 39.7 ms |
| counter crash (`kill -9` before run) run after restart | 12.6 ms, correct | 26.5 ms, correct |
| Python process adapter 10k mixed events (through sandbox) | 987 ms (10,130 ev/s), wake 70.1 ms, cp 4.48 ms | 788 ms (12,684 ev/s), wake 70.5 ms, cp 6.50 ms |
| 100 actors x 100 events (multi-actor) | create 588 ms, send 718 ms, run 529 ms (18,890 ev/s) | create 1,396 ms, send 1,574 ms, run 1,648 ms (6,067 ev/s) |

Remaining gaps identified by the 10k benchmark (in order): (1) process-adapter protocol is one synchronous JSON round-trip per event, no batch/pipelined delivery (builtins 0.78-0.85M ev/s vs adapter 10-12.7k ev/s, 65-85x); (2) no warm process-cell pool (Python first-event wake ~70 ms vs builtin 0.26-1.2 ms); (3) no daemon-side scheduler / multi-actor batch run API (100 actors x 100 events run at only 18.9k/6.1k ev/s because each run is a separate sequential CLI+RPC+snapshot); (4) checkpoint dominates medium runs (counter checkpoint 6.74 ms of 12.8 ms run); (5) large state stored up to 3x (notes 140 KB -> 622 KB dir); (6) no F2/F3 memory snapshot, timers/effects/outbox/DLQ; (7) isolation remains process-class: Linux Landlock write-jail only (reads host-wide), cgroup memory/pids only (no CPU/IO controllers, no cgroup namespace, needs delegated user scope), Windows Job Object limits without FS jail/AppContainer, macOS no sandbox; (8) no TLS/auth/OIDC/multi-node; (9) huge replies/states in one JSON string (1.4 MB at 100k).

---

## 13. Final optimization round: batch adapter protocol, `run-all`, and Blood vs Rust vs Python benchmark (30 Dec 2026)

- **AAP batch delivery:** runtime sends `{"t":"hello","protocol":1,"batch":true}` after `ready`; adapters that reply `hello_ack` with `batch:true` receive one `deliver_batch` frame with all pending events and reply one `ack_batch` (final state + last reply); legacy adapters fall back to per-event after a 250 ms probe. Python adapter updated (`_handle_deliver_batch`, canonicalizes state once per batch); 17/17 adapter tests still pass.
- **Multi-actor batch call:** RPC `actors.run_batch` + CLI `hemera run-all` runs every actor with pending events in one daemon call.
- **Measured effect (10k events):** adapter_10k Linux 987 ms -> **139.8 ms (71,516 ev/s)**; Windows 788 ms -> **149.7 ms (66,807 ev/s)**. multi_actor_10k run Linux 529 ms -> **132.2 ms (75,645 ev/s)**; Windows 1,648 ms -> **304.4 ms (32,853 ev/s)**. All 10k scenarios `correct=true` on both platforms.
- **Blood vs Rust vs Python benchmark:** `scripts/bench_languages.py`, identical ~56-86 LOC actor-kernel (parse TSV events, apply counter/notes, encode JSON, append+fsync journal, atomic snapshot) in `comparisons/kernel_{blood,rust,python}`; raw data `tests/bench-languages-linux.json`, report `hemera/tests/BLOOD_VS_RUST_VS_PYTHON.md`. Results (inner p50, 10k events, sync): counter Blood 1.34 ms / Rust 1.18 ms / Python 3.65 ms; notes Blood 2.16 ms / Rust 1.78 ms / Python 4.84 ms. Nosync 10k: Blood 0.31-0.54 ms / Rust 0.14-0.44 ms / Python 2.0-2.7 ms. 100k sync: counter 3.69 / 2.27 / 21.51 ms; notes 8.70 / 6.07 / 27.56 ms. Startup overhead Blood 0.54-0.77 ms, Rust 0.56-0.78 ms, Python 36.5-41.4 ms. Build: Blood 2.61 s (warm), Rust 0.54 s, Python 0 s. Binary: Blood 334 KB, Rust 363 KB, Python 1.9 KB script. Conclusion: Blood performs within **1.1-2.3x of Rust** and is **2.2-6.4x faster than Python in raw kernels (6.6-21.8x end-to-end incl. startup)**; full Hemera runtime is ~760-1000x faster than a Python SQLite-per-event runtime on 10k durable events.
- Regression status: Linux integration 149/149, crash 117/117, bench 49/49, sandbox 130/130, adapter 17/17, blood test 26/26; Windows suite 27/27 rebuilt (1,076,736 B); 10k Linux+Windows all correct; bench-10k JSONs and bench-languages JSON updated.

---

## 14. Blood kernel optimization - parity with Rust (30 Dec 2026)

The first Blood/Rust/Python kernel comparison showed Blood 1.1-2.3x slower than Rust. The Blood and Rust kernels were both rewritten in the same optimized style (single-pass byte scanning, direct JSON construction into one buffer, minimal temp+rename snapshot); Python stayed idiomatic. Latest results (`tests/bench-languages-linux.json`, `hemera/tests/BLOOD_VS_RUST_VS_PYTHON.md`):

- 10k counter nosync: **Blood 0.068 ms** vs Rust 0.070 ms (Blood faster) vs Python 1.796 ms.
- 10k notes sync: **Blood 1.612 ms** vs Rust 1.626 ms (parity) vs Python 4.099 ms.
- 10k counter sync: Blood 1.232 ms vs Rust 1.139 ms (+8% Rust) vs Python 3.333 ms.
- 10k notes nosync: Blood 0.320 ms vs Rust 0.313 ms (parity) vs Python 2.342 ms.
- 100k counter sync/nosync: Blood 1.558/0.425 ms vs Rust 1.526/0.438 ms (parity; Blood faster nosync).
- 100k notes sync/nosync: Blood 5.609/2.909 ms vs Rust 4.807/2.693 ms (Rust +17%/+8%) vs Python 26.5/23.1 ms.
- Binary: **Blood 252 KB** vs Rust 361 KB vs Python 1.9 KB script (+ interpreter). Startup: Blood 0.45-0.71 ms, Rust 0.50-0.79 ms, Python 33-38.5 ms. Build: Blood 0.86-2.6 s (cache/load dependent), Rust 0.14-0.54 s, Python 0 s.

Conclusion: Blood is now at **practical parity with Rust** (Blood wins several workloads, Rust keeps an 8-17% edge on 100 KB-1.4 MB growing-state notes) and is 2.4-6.2x faster than Python inner (16-21x end-to-end). No further runtime code changed in this sub-round; regression suites remain green from section 13 (integration 149/149, crash 117/117, bench 49/49, sandbox 130/130, adapter 17/17, blood test 26/26, Windows 27/27, 10k scenarios correct Linux+Windows).

---

## 15. Batch multi-actor lifecycle + journal compaction (30 Dec 2026)

- **Batch create**: `store_create_actor_batch` + RPC `actors.create_batch` + CLI `hemera actors create-batch <prefix> --count N [--adapter A]`. Creates builtin actors with fast atomic snapshots and one directory fsync. 100 actors: Linux 617 ms -> **24.1 ms** (25x); Windows 1,290 ms -> **179.6 ms** (7.2x).
- **Batch send across actors**: RPC `actors.send_batch` + CLI `hemera actors send-batch <file>` (lines `actor<TAB>kind<TAB>payload`), one RPC for all actors with one durable mailbox append per actor. 10k events / 100 actors: Linux 786 ms -> **281.1 ms** (2.8x); Windows 1,560 ms -> **393.7 ms** (4.0x). Remaining cost is 100 per-actor fsyncs (durability).
- **Run-all**: 100x100 events Linux **116.5 ms (85.8k ev/s)**; Windows **334.3 ms (29.9k ev/s)**; every actor reply `{"count":100}` verified.
- **Large-state journal compaction**: `finish_run` truncates redundant journal lines after the fresh atomic meta snapshot when state+reply >128 KiB. notes 10k data dir **622,143 B -> 300,781 B** (2.07x smaller; journal 0 B). State remains ~2.1x (meta snapshot + workspace file); content-addressed dedupe not implemented.
- **Final 10k Linux**: counter run 10.5 ms (954k ev/s), notes run 11.1 ms (901k ev/s), crash restart 11.9 ms, adapter 156.4 ms (63.9k ev/s, wake 125 ms), multi create 24.1 ms / send 281.1 ms / run 116.5 ms. **Windows**: counter 21.6 ms, notes 23.4 ms, crash 21.4 ms, adapter 150.2 ms (66.6k ev/s), multi create 179.6 ms / send 393.7 ms / run 334.3 ms. All `correct=true`. Binaries: `hemera` 1,092,000 B; `hemera.exe` 1,095,680 B.
- **Verification**: Linux integration 149/149, crash 117/117, bench 49/49, sandbox 130/130, adapter 17/17, blood test 26/26; Windows 27/27; 10k Linux + Windows all correct.
- **Not implemented in this round (honest)**: warm process/adapter pool (Python adapter wake still ~100-125 ms), F2/F3 memory snapshots, timers/effects/outbox/DLQ, TLS/auth/OIDC, multi-node/HA, streaming replies (16 MiB cap), read-jail/OCI/network isolation, Windows AppContainer/FS jail, macOS sandbox/hardware run, content-addressed state dedupe.

---

## 16. Warm adapter pool + daemon cgroup self-migration (30 Dec 2026)

- **Warm adapter pool (Linux):** new `adapters/adapter_pool.py` broker + native `c/hemepool.c` bridge (`bin/hemepool`, 16,960 B). Daemon starts one broker per root (`start_adapter_pool`, detached via spawn_stdin+close double-fork); broker watches the daemon with `os.pidfd_open` and exits immediately when the daemon dies, taking pooled workers with it (hemesandbox PDEATHSIG cascade). Runtime `run_process` spawns the tiny `hemepool` bridge when the socket/shim exist, forwarding the normal AAP JSON-line protocol to a warm sandboxed worker; `shutdown` returns the worker to the pool, unexpected disconnect discards/kills it. Workers keep the same sandbox flags (workspace, memory, pids, seccomp, namespaces, Landlock, cgroup). Opt-out: `HEMERA_DISABLE_ADAPTER_POOL=1`; direct spawn remains fallback.
- **Daemon cgroup self-migration:** on Linux when outside `/user.slice/user-*`, daemon `execve`s itself once via `systemd-run --user --scope --quiet` (same PID/parent; `HEMERA_DAEMON_CGROUP_REEXEC=1` guard, `HEMERA_DISABLE_CGROUP_REEXEC=1` opt-out), so per-spawn `systemd-run` probe/re-exec is skipped. `sandbox_cgroup.c` rmdir retry sleep 25 ms -> 2 ms. Windows build compiles because the Linux branch is target-pruned via `std.os.target() is .Linux`.
- **Benchmark results (10k, Linux / Windows, all `correct=true`):** counter run **8.5 ms (1.18M ev/s)** / 17.4 ms (576k); notes 140 KB run **9.8 ms (1.02M)** / 20.9 ms (478k); crash restart 12.7 / 22.4 ms; adapter cold 119.2 ms (83.9k, wake 100 ms) / 148.7 ms (67.3k); adapter **warm second 10k batch 63.0 ms (158.6k ev/s)** on Linux vs 163.6 ms Windows (no pool); small warm run wake **1.2-1.6 ms** (manual probe) vs ~52-100 ms cold; multi create 21.0 / 208.2 ms, send 266.2 / 399.1 ms, run-all 95.8 ms (104k ev/s) / 332.2 ms (30k ev/s). Binaries: Linux `hemera` 1,141,152 B, `hemepool` 16,960 B, `hemesandbox` 40,416 B; Windows `hemera.exe` 1,096,192 B.
- **Tests:** Linux integration 149/149, crash 117/117 (crash suite sets `HEMERA_DISABLE_ADAPTER_POOL=1` to keep its strict zero-process-after-run assertion; pool crash cleanup validated separately: daemon kill -9 -> broker/worker gone <0.4 s, restart+replay correct), bench 49/49, sandbox 130/130, adapter 17/17, blood test 26/26; Windows 27/27 + 10k all correct.
- **Still open:** pool is Linux-only (Windows/macOS cold spawn); F2/F3 memory snapshots; timers/effects/outbox/DLQ; TLS/auth/OIDC; multi-node/HA; streaming replies (16 MiB cap); read-jail/OCI/network isolation; Windows AppContainer/FS jail; macOS hardware/sandbox; content-addressed state dedupe.

---

## 17. Cross-platform warm pool + outbox/effects + DLQ + timers (30 Dec 2026)

- **Windows warm pool:** broker serves TCP loopback with per-broker token (`adapter-pool.addr`), daemon starts it as a direct child and keeps the PipeChild handle until exit; broker watches daemon PID via Win32 `OpenProcess`/`WaitForSingleObject`; native shim `c/hemepool_win.c` -> `bin/hemepool.exe` (142,336 B) authenticates and bridges stdio; `scripts/build_windows.ps1` builds it. Manual pool probe: Windows warm wake ~15-18 ms vs ~90 ms cold; Linux warm ~1.5 ms vs ~80 ms cold. Linux broker remains UDS + `bin/hemepool` (16,960 B).
- **Outbox/effects:** `ActorReply.effects` + `AdapterAck.effects`, builtin and Python `emit` event kind, durable `<actor>/outbox.log` with per-actor `next_outbox_id` (at-least-once), RPC `actor.outbox` / `actor.outbox.clear`, CLI `hemera actor outbox <name> [--clear]`.
- **DLQ:** RPC/CLI `actor.deadletter` moves pending failed events to `<actor>/dlq.log` (seq, kind, payload, error, failed_ns), advances `last_processed_seq` and commits; `hemera actor dlq <name> [--clear]`.
- **Durable timers:** `actor.timer.set` / `actor.timer.list`, timers persisted in `<actor>/timers.json`; due timers fire into mailboxes in `tick_timers` called at the start of every RPC and via `actors.tick` / `hemera tick [--run]` (request-driven, no idle scheduler). CLI `actor schedule`, `actor timers`.
- **Tests/docs updated:** `actors_tests.blood` ActorReply canonical JSON expectation includes `effects:[]`; crash suite and `test_windows.ps1` run direct-spawn mode (`HEMERA_DISABLE_ADAPTER_POOL=1`) to keep strict zero-leftover assertions (pool covered by bench/manual checks).
- **Final 10k (all `correct=true`):** Linux counter 8.9 ms (1.12M ev/s), notes 10.2 ms (983k), crash 12.4 ms, adapter cold 130.4 ms (76.7k; wake 110 ms) / warm 62.0 ms (161.3k), multi create 22.8 / send 277.8 / run 113.6 ms (88k). Windows counter 19.5 ms (513k), notes 22.5 ms (444k), crash 20.9 ms, adapter cold 205.7 ms (48.6k) / warm 89.6 ms (111.6k), multi create 171.8 / send 370.8 / run 333.5 ms. Binaries: Linux `hemera` 1,198,496 B, `hemepool` 16,960 B; Windows `hemera.exe` 1,164,288 B, `hemepool.exe` 142,336 B.
- **Verification:** Linux integration 149/149, crash 117/117, bench 49/49, sandbox 130/130, adapter 17/17, blood test 26/26; Windows 27/27; all 10k correct.
- **Still open:** F2/F3 memory snapshots; TLS/auth/OIDC; multi-node/HA; streaming replies (16 MiB cap); read-jail/OCI/network isolation; Windows filesystem jail/AppContainer; macOS sandbox/hardware test; content-addressed state dedupe; true idle background timer scheduler.

---

## 18. F2 process fidelity, OIDC EdDSA auth, chunked streaming, read-jail, blob dedupe, background timers, replication (30 Dec 2026)

- **F2 cooperative process fidelity**: runtime accepts `fidelity process` for builtins and AAP process adapters (serializable state through quiesce/restore + workspace) without degradation; actor_view reports `fidelity_actual=process`. F3 `fidelity memory` still refused/degraded with explicit message. Verified builtin + Python adapter across kill -9/restart.
- **Auth/OIDC**: `<root>/auth.token` (static bearer) and `<root>/auth.oidc.json` (EdDSA/Ed25519 JWT: alg, iss, aud, exp, signature via `std.crypto.ed25519_verify_bytes`); RPC `auth` field; client resolves `HEMERA_AUTH_TOKEN` or auth.token; `E_AUTH` otherwise. Verified valid/invalid/expired/wrong-aud + raw unauthenticated UDS rejection.
- **Streaming replies**: daemon sends `__HEMERA_CHUNKED__ <n> <bytes>` + base64 48 KiB chunks for replies >256 KiB (Unix and Windows TCP); client reassembles; 300 KB notes reply verified intact. Request line cap still 4 MiB.
- **Linux read-jail**: `sandbox_fs_apply_jail_ex` + `--read-jail`/`--read-allow PATH` (regular-file rules use READ_FILE|EXECUTE without READ_DIR); runtime enables by default on Linux (`HEMERA_READ_JAIL=0` opt-out) and passes system dirs + absolute-token parent/grandparent (needed for drvfs /mnt/c); broker adds same flags for warm workers. `c/test_read_jail.sh` 8/8.
- **Content-addressed blobs**: SHA-256 state blobs for >4096 B states under `<root>/blobs/<hash>` referenced by `ActorMeta.state_blob`; meta/journal stay small; identical states share blobs. notes_10k data dir 282,412 B (blob 140 KB + workspace 140 KB; meta 746 B, journal 1,534 B). Bug fixed: re-normalize states loaded from blobs on commit (both state and state_blob set).
- **Background timers**: broker `_timer_loop` scans timers.json and calls `actors.tick` over UDS/TCP; idle daemon fires timers with no client traffic (verified mailbox populated + timers.json empty during sleep).
- **Primary->standby replication**: daemon appends mutating RPC wire to `repl.log` when `replica.addr` exists; broker `_replica_loop` forwards lines to standby daemon (`repl.ack` offset, `replication.status` RPC/CLI `replica status`). Verified sync pending=0, standby state/reply match, manual failover writes on standby after primary kill -9.
- **Tests/benchmarks**: `scripts/test_advanced.sh` 21/21 (timers, F2/F3, dedupe, streaming, auth/OIDC, replication, read-jail); Linux suites 149/117/49/130/17/26; Windows suite 27/27 + 10k correct. Final 10k Linux: counter 8.0 ms (1.248M ev/s), notes 9.5 ms (1.05M), crash 10.1 ms, adapter cold 120.8 ms / warm 57.4 ms (174.2k ev/s), multi create 22.2 / send 267.6 / run 100.3 ms (99.7k). Windows: counter 20.9 ms, notes 22.3 ms, adapter 205.4/94.4 ms, multi 166.0/382.4/326.8 ms. Binaries: Linux hemera 1,403,296 B, hemesandbox 40,544 B, hemepool 16,960 B; Windows hemera.exe 1,390,592 B, hemepool.exe 142,336 B.
- **Remaining blockers/gaps**: F3 full memory snapshot requires CRIU/root or VM/gVisor (unavailable here: no criu, no sudo); Windows AppContainer/filesystem jail not implemented; macOS untested (no Apple hardware); OCI/network/volumes not implemented; HA is async standby + manual failover (no election/quorum/fencing); OIDC EdDSA local config only (no RS256/JWKS discovery); blob GC missing; request streaming still line-capped at 4 MiB.

---

## 19. Request streaming, TLS front, OIDC RS256/JWKS, Windows AppContainer (30 Dec 2026)

- **Streaming requests**: `encode_chunked_wire` in client; Unix `read_conn_line` and TCP `read_conn_line_tcp` reassemble `__HEMERA_CHUNKED__ <chunks> <bytes>` headers + base64 lines; verified 300 KB notes add plaintext and over TLS.
- **TLS front**: broker `_tls_loop`/`_tls_handle` reads `<root>/tls.json` {bind,port,cert,key}, starts TLS 1.2+ listener (`<root>/tls.addr`), reassembles chunked requests, injects Windows transport token, proxies to local daemon and relays response verbatim. Verified verified-certificate ping and chunked 300 KB request/response via `scripts/test_tls_oidc.sh` (9/9).
- **OIDC RS256/JWKS**: `OidcConfig.jwks_uri`; broker `_jwks_loop` fetches JWKS (urllib http/https system CAs) to `<root>/auth.jwks.json`; daemon `load_jwks` + `verify_rs256_parts` (BigInt modpow, PKCS#1 v1.5 SHA-256 DigestInfo, alg/kid/iss/aud/exp) + EdDSA path. Verified valid RS256 and rejection of wrong aud/kid/tampered.
- **Windows AppContainer**: `hemesandbox_win.c` `--appcontainer` creates AppContainer profile, grants workspace FILE_ALL_ACCESS and parent dirs RX with `TreeSetNamedSecurityInfoW`, launches with `PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES`; build_windows.ps1 compiles hemesandbox.exe (userenv/advapi32). `c/test_appcontainer_win.ps1` 5/5 (inside write allowed, outside read/write denied, default unchanged). Runtime/broker opt-in `HEMERA_WIN_APP_CONTAINER=1`; Python install dir ACL limitation documented.
- **Final 10k**: Linux counter 8.5 ms (1.17M ev/s), notes 9.9 ms (1.01M), adapter cold 132.7 / warm 57.1 ms (175k ev/s), multi 21.7/270.8/103.5 ms; Windows counter 25.2 ms, notes 32.7 ms, adapter 211.6/89.4 ms, multi 183.7/410.1/326.2 ms. Binaries Linux hemera 1,460,640 B, hemesandbox 40,544 B, hemepool 16,960 B; Windows hemera 1,448,960 B, hemesandbox 150,528 B, hemepool 142,336 B.
- **Suites**: Linux 149/117/49/130/17/26 + advanced 21/21 + read-jail 8/8 + TLS/OIDC 9/9; Windows 27/27 + sandbox_win 28/28 + appcontainer_win 5/5; all 10k correct.
- **Blocked**: F3 memory (needs CRIU/root or VM/gVisor; unavailable), macOS hardware, OCI/volumes/network policy, automatic HA election/quorum, blob GC.

---

## 20. Volumes, blob GC, HA leader lease + fencing (30 Dec 2026)

- **Volumes**: `sandbox_fs_apply_jail_ex` takes rw_paths (full Landlock access) and reuses existing allow_paths for `--volume-ro`; `hemesandbox --volume PATH` / `--volume-ro PATH`; runtime/broker parse `HEMERA_VOLUMES` env. read-jail tests 14/14.
- **Blob GC**: `store_gc_blobs` reference scan over meta.json + journal.log (state_blob), removes unreferenced `<root>/blobs/*`; `admin.gc` RPC + `hemera gc`; finish_run truncates journal whenever large-state snapshot written (jsize>0 instead of >256 KiB). Verified 2 versions -> GC removes 1, actor state intact.
- **HA**: broker `_ha_loop` holds flock lease from `ha.json {lease_path}`, writes `leader.active` + term at `<lease>.term`; daemon `ha_write_allowed` rejects mutations E_NOT_LEADER without leader.active unless request `replica=1`; forwarder sets replica=1; `replica status` reports leader. Test: primary lock, standby reject, replicated apply, auto-promote after kill -9, fencing on old primary restart, term >=2. POSIX-only.
- **OCI blocker verified**: docker/podman/runc/buildah/ctr/nerdctl absent, uid 1000, no sudo; Linux isolation = namespaces (user/mount/pid/net/uts/ipc) + Landlock read/write allowlists + cgroup memory/pids.
- **Final 10k**: Linux counter 8.4 ms (1.19M ev/s), notes 11.7 ms, adapter cold 126.1 / warm 57.4 ms (174k ev/s), multi 102.0 ms (98k ev/s), notes dir 280,877 B; Windows counter 20.2 ms, notes 24.0 ms, adapter 211.5/93.1 ms, multi 338.3 ms. All correct. Tests: Linux 149/117/49/130/17/26 + read-jail 14/14 + advanced 31/31 + TLS/OIDC 9/9; Windows 27/27 + sandbox_win 28/28 + appcontainer_win 5/5.
- **Blocked**: F3 (CRIU/root/VM), macOS, OCI images/volumes, Windows HA lease, distributed consensus.

---

## 21. Final benchmarks: Blood vs Rust vs Python and Hemera vs Node.js vs Docker (30 Dec 2026)

- **Blood/Rust/Python actor kernel (rerun, `scripts/bench_languages.py`, `tests/bench-languages-linux.json`, `tests/BLOOD_VS_RUST_VS_PYTHON.md`)**: 10k counter sync Blood **1.201 ms** / Rust 1.163 / Python 3.651; 10k notes sync Blood 1.632 / Rust 1.530 / Python 4.219; 10k counter nosync Blood **0.067** / Rust 0.079 / Python 1.802; 100k counter sync Blood 1.524 / Rust 1.513 / Python 19.811; 100k notes sync Blood 5.745 / Rust 4.912 / Python 27.782. Startup: Blood 0.49-0.69 ms, Rust 0.54-0.85 ms, Python 35.7-38.3 ms. Build: Blood 1375 ms, Rust 602 ms, Python 0; binary Blood 252,320 B, Rust 360,800 B, Python 1,906 B script. Blood ~parity with Rust, 2.3-6.2x faster than Python raw at 10k, 3.5-13x at 100k.
- **Hemera vs Node.js vs Docker (`scripts/bench_node_runtimes.py`, `scripts/bench_docker_windows.py`, `tests/bench-runtimes-linux.json`, `tests/bench-docker-windows.json`, `tests/HEMERA_VS_NODE_DOCKER.md`)**: Node.js v22 kernel (same workload) 10k sync counter 3.709 ms inner / 35.753 ms outer, notes 7.521 / 41.365 ms; 100k sync counter 6.205 / 38.453 ms, notes 29.620 / 64.265 ms. Hemera Linux full durable 10k actor run **8.4 ms counter / 11.7 ms notes** (send 16.9/19.2 ms): ~4.3x faster end-to-end than spawning Node, ~2.3x slower than Node raw compute-only for counter but adds persistent actor daemon/RPC/recovery. Hemera sandboxed Python adapter 10k cold/warm 126.1/57.4 ms Linux, 211.5/93.1 ms Windows. Docker Desktop Windows (warm images, `--network none`): `alpine:3.20 true` 362.5 ms p50 / 388.3 p95; durable state append+sync container 373.8 / 436.0 ms; `python:3.12-alpine` cold 416.7 / 459.6 ms. Hemera ~45x faster per 10k run than one Docker container-per-run baseline, and sandboxed Python cold start ~3.3x faster Linux / ~2x Windows than Python-in-Docker. Caveat: Docker measured on Windows host (WSL2 backend) vs Linux WSL2 Hemera/Node; directional.

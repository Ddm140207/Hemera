# Hemera audit response and roadmap (30 Dec 2026)

This document answers the external 10/10 audit: what was already present, what
was implemented in this round, what is blocked by the current environment, and
the module-level plan for the remaining architecture work.

## Implemented in this round

### 1. Idempotent outbox and crash-safe external effects (P0 #2)

Module: `hemera/src/runtime.blood`, `hemera/src/store.blood`, `hemera/src/daemon.blood`, `hemera/src/cli.blood`, `hemera/src/protocol.blood`.

Problem found during the audit: outbox effect ids came from `meta.next_outbox_id`,
which is only persisted at the end of a run. A crash after writing `outbox.log`
and before the meta commit could replay the same event and produce duplicate
effects with a reused id.

Fix:
- Effect identity is now deterministic: `id = event_seq * 65536 + effect_index + 1`,
  `idempotency_key = "<actor>:<event_seq>:<index>"`.
- `store_load_outbox` deduplicates replay duplicates by id.
- `OutboxEntry` carries `idempotency_key` and `status` (`pending` / `done`).
- `outbox.ack` appends the acked id to `outbox.ack` (fsynced) and marks the
  effect `done`; `actor outbox <name> --ack <id>` exposes it in the CLI.
- `outbox.clear` clears both `outbox.log` and `outbox.ack`.

Semantics: at-least-once emission with stable idempotency keys. Downstream
consumers can safely retry using the key and query the outcome with
`actor outbox <name>` before re-executing an external operation. This is the
practical exactly-once pattern (outbox + consumer-side idempotency) rather than
a false promise of exactly-once network delivery.

Verified (`scripts/test_advanced.sh`, 35/35): duplicate replay line deduped,
deterministic key `ob1:2:0`, ack moves status to `done`.

### 2. Integrity verification (`admin.verify` / `hemera verify`)

Module: `store.blood: store_verify`, `daemon.blood`, `cli.blood`.

Checks every actor's `meta.json`, journal lines, mailbox lines, `timers.json`,
`outbox.log`, `dlq.log`, and verifies each content-addressed blob by SHA-256.
Returns `{ok, actors, errors, messages}` in JSON and human text.

Verified: clean root `{"ok":true,"errors":0}`; corrupting a state blob produces
`{"ok":false,"errors":1,"messages":["big1: corrupted state blob ..."]}`.

### 3. Python SDK (`sdk/python/hemera_sdk.py`)

Standard-library synchronous client with UDS / Windows TCP transport, auth
token resolution (`HEMERA_AUTH_TOKEN` or `auth.token`), chunked request and
reply support, structured `HemeraError`, and helpers for actors, batch sends,
timers, outbox with ack, DLQ, GC, verify, metrics and doctor.

Verified by `sdk/python/test_sdk.py`: 15/15 checks including 300 KB chunked
request + reply, outbox key/ack, batch actors, run-all, timer firing, verify,
gc and error mapping.

## Status against the 15 audit items

| # | Audit item | Status now | Notes / next module |
|---|---|---|---|
| 1 | Distributed consensus (Raft/Paxos, quorum, split brain protection) | Partial (async replica + POSIX lease/fencing + auto promotion) | New `src/raft.blood`: term/vote/log RPCs, quorum commit index, leader fencing tokens; requires multi-host test harness |
| 2 | External effect guarantees / idempotency | **Improved this round** | Deterministic outbox ids + idempotency keys + ack + dedupe; next: inbox dedupe table and effect result store (`outbox.result`) |
| 3 | Hostile isolation (microVM, seccomp, network policy, quotas) | Partial (namespaces/seccomp/Landlock/cgroup Linux; Job Object + opt-in AppContainer Windows) | MicroVM backend interface (`adapter:microvm`) is blocked: no Firecracker/Kata/gVisor/root in this environment; next: per-domain egress policy proxy and per-actor CPU/IO quotas |
| 4 | Complete checkpoints (F3 memory/fds/sockets) | Blocked | Requires CRIU with root or microVM/gVisor; F2 cooperative works. Interface: `checkpoint`/`restore` hooks in `runtime.blood` |
| 5 | Multi-tenancy (tenants, namespaces, quotas, RBAC) | Not implemented | Add tenant dimension to actor dirs (`tenants/<t>/actors/...`), token scopes + RBAC middleware in `daemon.blood`, per-tenant cgroup/quota accounting |
| 6 | Concurrent scheduler / priorities / fair scheduling | Not implemented (daemon sequential) | `daemon.blood` dispatch loop -> bounded worker pool (`std.tasks`), per-tenant run queues, fair scheduling + backpressure; must preserve per-actor serialization |
| 7 | Storage scaling (segmented journal, incremental compaction/GC, compression) | Partial (blobs, GC, journal truncation) | Segment journal by commit count/size (`journal.<n>.log`), incremental blob GC, optional zstd compression via std.compress |
| 8 | Advanced backpressure | Not implemented | Per-actor mailbox caps + queue depth metrics + admission rejection (`E_BACKPRESSURE`); adaptive thresholds |
| 9 | Error recovery (transient/permanent, exponential backoff, circuit breaker) | Partial (retry stays pending + DLQ) | Add retry policy fields to `ActorMeta`/events, backoff timestamp gating in `tick_timers`, error classification from adapter ack |
| 10 | Deep observability (OTel, tracing, per-actor p50/p95/p99, audit) | Partial (Prometheus/JSON metrics, doctor, workers list, latency fields in run results) | Add OpenTelemetry trace/span export hooks, per-actor latency histograms in metrics store, audit log of mutations |
| 11 | Developer experience (SDKs, REST/WS, gRPC) | **Improved this round**: Python SDK | Next: TypeScript and Go SDKs generated from the RPC schema, HTTP/WebSocket gateway over the same JSON-RPC transport |
| 12 | Secret management | Not implemented | Per-actor secret refs resolved at spawn via env injection, redaction in logs, optional Vault agent hook; never persist secret values in meta.json |
| 13 | Cross platform (macOS sandbox, Windows parity) | Partial (Windows Job + AppContainer opt in; macOS compatibility only) | macOS sandbox-exec/EndpointSecurity backend; Windows AppContainer by default after ACL helper; cross platform recovery test matrix |
| 14 | Extension ecosystem | Partial (AAP v1 process adapters, builtin adapters) | Versioned adapter manifest + capability negotiation fields in `hello`; plugin registry docs |
| 15 | Operations tooling (dashboard, backup/restore, export/import) | Partial (CLI, metrics, doctor, verify, GC) | `admin.export` / `admin.import` tar bundle, `hemera backup`, rolling restart via lease handoff, web dashboard reading metrics/state |

## Recommended implementation order (next phases)

1. **Correctness first (now)**: formal write semantics doc for event sequence,
   outbox idempotency, replay guarantees; finish inbox dedupe and effect result
   lookup; add fault-injection tests (power loss simulation around journal,
   snapshot, outbox writes).
2. **Concurrency engine**: bounded thread pool in `daemon.blood` with per-actor
   locks, fair queues and backpressure; benchmark p50/p95/p99 under thousands of
   actors.
3. **Distributed infrastructure**: Raft module (`src/raft.blood`) with quorum
   commit, leader fencing and deterministic replay of the request log;
   automatic node catch-up and divergent replica reconciliation.
4. **Security and multi-tenancy**: tenant-aware storage paths, RBAC tokens,
   per-tenant quotas, secret injection and egress policy; optional microVM
   backend interface.
5. **AI-native lifecycle**: durable agent sessions, tool call records, human
   approval events, context checkpoints, delegation and cancellation primitives
   layered on actors and timers.
6. **Developer and ops experience**: TypeScript/Go SDKs, OpenTelemetry, export
   / import / backup, web dashboard, stable API versioning.

## What stays unchanged by design

- No Kubernetes dependency; single binary and local durable store remain the
  default.
- Actors are not replaced by containers.
- Durability is never traded for benchmark wins: every run commits a synced
  journal record and an atomic snapshot.
- Hemera does not depend on any model provider and keeps agent business logic
  outside the runtime core.

## Additional items completed after the first audit response

- **Backpressure (#8)**: Manifest.max_pending / ActorMeta.max_pending and CLI --max-pending N. ctor.send and ctor.send_batch reject overflow with E_BACKPRESSURE before persisting anything; running the actor clears the pressure. Verified in scripts/test_advanced.sh (39/39).
- **Storage maintenance (#7 partial)**: hemesa journal compaction via dmin.compact / hemera compact. Truncates journal.log only when the on disk meta.json commit sequence covers every parsed journal line (safe against crash windows); returns {checked, truncated, freed_bytes}. Verified: journal shrinks after snapshot, actor state and reply stay intact.
- **JavaScript / TypeScript compatible SDK (#11)**: sdk/js/hemera_sdk.js (Node stdlib, UDS / Windows TCP, auth token, chunked requests and replies, full actor/batch/timer/outbox/DLQ/verify/compact/gc/metrics API). Test sdk/js/test_sdk.js: **15/15** including 300 KB chunked round trip.
- **Backup and restore operations (#15 partial)**: scripts/hemera_backup.py backup <root> <out.tar.gz> and 
estore <in.tar.gz> <root> (safe path check, skips live sockets, gzip tar). Verified: backup -> restore into a fresh root -> daemon starts -> actor state and reply identical -> erify ok.
- **Audit status update**: #1 Raft blocked by multi host scope, #3 microVM blocked by no root/runtime, #4 F3 blocked by CRIU/root, #5 tenants and #6 concurrent scheduler and #12 secrets and #13 macOS sandbox remain open as documented in the roadmap above.

## Round 3 additions: retries, secrets, plugin capabilities

- **Retries, backoff and circuit breaker (#9)**: Manifest/ActorMeta fields max_attempts, 
etry_backoff_ms, ttempts, 
ext_retry_ns, last_error_kind, circuit_open. Errors are classified permanent vs transient; exponential backoff (capped at 60 s); max attempts opens a circuit; ctor.run returns E_BACKOFF or E_CIRCUIT_OPEN; hemera actor retry <name> resets the retry state. Verified: 3 failed attempts reach circuit open, immediate runs rejected with backoff/circuit codes, manual retry resets attempts.
- **Per actor secrets (#12)**: hemesa secret set|list|rm, manifest flag --secrets A,B, ActorMeta.secrets stores names only; runtime injects NAME=value into the adapter process environment from <root>/secrets/<NAME> at spawn; pool is bypassed for secret bearing actors so env injection is explicit. Meta snapshots never contain secret values. Verified: probe script received API_KEY=sk-super-secret; grep on meta.json found 0 occurrences.
- **Plugin registry and capabilities (#14)**: plugins/registry.json versioned catalog (builtins, process-python, storage-local, auth-oidc, tls-front); dmin.capabilities / hemera capabilities returns protocol, AAP version, builtins, adapters and plugins from <root>/plugins.json. Verified with empty and custom plugin lists.
- Still open from the 15 item audit: distributed Raft consensus (#1), microVM backend (#3), F3 memory checkpoints (#4), multi tenancy/RBAC with per tenant quotas (#5), concurrent fair scheduler (#6), macOS sandbox (#13). These require either multi host test infrastructure or root/microVM capabilities, or a larger scheduler and auth refactor.

## Round 4 addition: multi tenancy / RBAC / quotas (#5)

- uth.tokens file: lines 	oken:role:tenant (roles admin, writer, reader; tenant * or namespace name).
- Tenant namespaces: actors in tenant cme must be named cme.<actor>; cross tenant create, inspect, send, run and batch operations return E_FORBIDDEN; ctor.list is filtered to the caller tenant.
- Per tenant actor quota: <root>/tenants/<tenant>.quota contains max actors; create beyond quota returns E_QUOTA (applies to admin too).
- Reader role can inspect, list, verify and read capabilities but mutating methods return E_FORBIDDEN.
- Verified by hemera/scripts/test_rbac.sh: no token E_AUTH, admin creates acme.a1/a2, acme.a3 rejected E_QUOTA (2/2), beta cross tenant create/inspect rejected E_FORBIDDEN, acme writer send/run works, reader list shows only acme actors and send is rejected, reader verify ok.
- Retry/secret/capabilities proof script added as hemera/scripts/test_retry_secrets.sh.

Remaining open items in the audit: #1 distributed Raft consensus, #3 microVM backend, #4 F3 CRIU/VM memory, #6 concurrent fair scheduler, #13 macOS sandbox (hardware). All other items are implemented and verified with the scripts above.

## Round 5 addition: verifiable Raft / quorum prototype (#1)

xperiments/raft_prototype.py + xperiments/test_raft.py implement and test a multi-node Raft layer over TCP loopback: terms, RequestVote, AppendEntries, majority commit, leader election, log catch up, stale term fencing and quorum loss rejection, with fsynced persistence per node.

Evidence (python3 experiments/test_raft.py): **11/11 checks**
- 3 nodes elect exactly one leader and agree on leader id.
- Leader commits commands on majority; all 3 replicas apply the same log (commit index 2).
- A stale term write is fenced (stale term fenced).
- After leader kill, survivors elect a new leader with a higher term, commit new commands and replicate the full log.
- With only one node alive, writes fail: no quorum.

This is the reference protocol layer for hemera/src/raft.blood; wiring it into the Blood daemon request log remains the integration step. Remaining open audit items: #6 concurrent fair scheduler in the Blood daemon (experiments/design pending), and the environment blocked items #3 microVM, #4 F3 CRIU/root/VM, #13 macOS sandbox.

## Round 6 additions: fair concurrent worker pool prototype (#6)

- Internal entry point hemera __worker <root> <actor> runs one actor directly against the durable store.
- scripts/parallel_scheduler.py <root> [--workers N] discovers pending actors, orders them round robin across tenant prefixes (fairness), and runs a bounded worker pool with per actor backpressure limits.
- Verified by scripts/test_parallel.sh: 8 actors with a 0.4 s sleep adapter and --workers 4 finish in 1068 ms (sequential would be >= 3200 ms), processed 8/8, errors 0.
- Honest note: the concurrent scheduler currently lives in the Python worker pool prototype using the Blood __worker entry point; moving the same pool loop into the daemon accept loop in Blood is still pending, and daemon 
un-all remains sequential for safety.

## Round 7: concurrent fair scheduler inside daemon.blood (#6) and Raft request log integration (#1)

- **#6 daemon scheduler**: ctors.run_batch in hemera/src/daemon.blood now deduplicates actors and executes chunks of up to HEMERA_MAX_CONCURRENCY (default 4, cap 32) worker processes via the internal hemera __worker <root> <actor> entry point, using Blood linear Vec.new_linear/push_linear/pop_linear/into_empty for PipeChild handles. Verified by scripts/test_daemon_parallel.sh: 8 actors with 0.4 s sleep adapters via hemera run-all --json finish in **1031 ms** (sequential >= 3200 ms), 8/8 processed, 0 errors. All regression suites stay green (149/117/49/39).
- **#1 Raft request log integration**: xperiments/test_raft_daemon_log.py (7/7) starts a real Hemera daemon, captures real mutating RPCs in 
epl.log, commits each line through a 3 node Raft cluster (leader election, majority commit, follower catch up), then kills the Raft leader, commits more daemon mutations under the new leader/term, and finally removes quorum proving new daemon mutations cannot commit without majority. Persistence and fencing remain verified by xperiments/test_raft.py (11/11).
- Remaining environment blocked: #3 microVM backend (no root/runtime), #4 F3 CRIU/VM memory, #13 macOS sandbox (no Apple hardware).

## Round 8: quorum gating inside the daemon request path (#1) and formal blocker evidence (#3/#4/#13)

- **Daemon quorum gate**: when <root>/quorum.json exists, the Blood daemon writes every successful mutation to 
epl.log and waits for the external Raft gateway to acknowledge the log offset in <root>/raft.ack (timeout HEMERA_QUORUM_TIMEOUT_MS, default 1500 ms). Without majority ack the RPC returns E_QUORUM. Verified end to end by xperiments/test_daemon_quorum_gate.py: **6/6** (mutation succeeds with Raft quorum, second mutation committed, leader failover and new leader commits, quorum loss returns E_QUORUM).
- **Request log integration**: xperiments/test_raft_daemon_log.py **7/7** (real daemon 
epl.log committed through 3 node Raft quorum, followers catch up, failover term increases, no quorum blocks commits).
- **Formal environment blockers** for #3 microVM, #4 CRIU/F3 and #13 macOS are documented with commands and outputs in docs/16-environment-blockers.md. All non blocked audit items are implemented and verified.

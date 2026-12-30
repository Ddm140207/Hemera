# 14 — Code Review and Adversarial Test Report

**Project:** Hemera 0.1.0 prototype ("Lamp")  
**Review date:** 2026-12-30 (UTC)  
**Implementation reviewed:** `C:\Users\pator\Desktop\HEMERA\hemera`  
**Test environment:** WSL2 Ubuntu 24.04, kernel `6.6.87.2-microsoft-standard-WSL2`, x86_64, non-root user `diego`  
**Review structure:** Master Agent "Review" + 3 worker subagents (Worker 1: Blood core; Worker 2: C sandbox/security; Worker 3: black-box adversarial tests), with final Master re-verification on the final snapshot.

---

## 1. Scope, snapshot and method

### 1.1 Files read

- Blood core: `hemera/src/store.blood`, `runtime.blood`, `daemon.blood`, `client.blood`, `cli.blood`, `main.blood`, `protocol.blood`, `util.blood`, `actors.blood` (plus `actors_tests.blood`, `util_tests.blood`).
- C sandbox: `hemera/c/hemesandbox.c`, `sandbox_ns.c/.h`, `sandbox_policy.c/.h`, `c/README.md`, `c/test_sandbox.sh`.
- Adapter: `hemera/adapters/python_adapter.py`, `adapters/README.md`, `adapters/test_python_adapter.py`.
- Design/contracts: `docs/06-architecture.md`, `docs/08-mvp-specification.md`, `hemera/examples/README.md`, `hemera/scripts/build.sh`.
- Standard-library durability contract: `blood show --docs std.sys.Fs.write`, `blood show --docs std.sys.Fs.write_atomic` (Blood 0.0.27).

### 1.2 Final snapshot reviewed

The implementation was rebuilt several times while this review was running (00:31–00:51 local). **Every open finding and every "fixed during review" verification below was re-run against this final snapshot**:

| Artifact | SHA-256 | mtime (local, -0600) |
|---|---|---|
| `hemera` (binary, 1,034,656 bytes) | `4bddfc1be397650e4cd97c4d947c10a3051a8e8ae5105b97bc5b7282c5f1fafb` | 2026-12-30 00:51:31 |
| `bin/hemesandbox` (26,968 bytes) | `9af964dc8e78c5e80f243d111f4e2a496a4b02e2ad6bd6f61c4a11808f269a2b` | 2026-12-30 00:51:31 |
| `src/daemon.blood` | `79936824c1fece1b6df6e95996c4ea7e67e6538693f28ba5e2f9582b911e5428` | 2026-12-30 00:48:20 |
| `src/runtime.blood` | `a44b05249d16b35e3d037212bf1423b47c86d8413a501ec1cdbb9ef5083c45a7` | 2026-12-30 00:50:22 |
| `src/store.blood` | `37f8cd53db52d9f81201c4aea33b5d2227d42a8535ff934ec833ff239c815e27` | 2026-12-30 00:47:56 |
| `src/cli.blood` | `9a9614455b1cd7712a65a6352b62b97410e57359882ed02d2b24bc0d784e1cb7` | 2026-12-30 00:32:46 |
| `src/client.blood` | `95c48b4e0454c3902092a910dbeab62f5bd39877ff29e7397d59ddc88572d984` | 2026-12-30 00:33:14 |
| `src/protocol.blood` | `0278802a0c42c1ef9305f78daf31e4c0fdefbaea4240f7be2554b4acef3e2452` | 2026-12-30 00:32:40 |
| `src/util.blood` | `ab3ba46e9158b27ce4ca18ee9c59e8e4734e7caf399a88457de796a0a94d9beb` | 2026-12-30 00:28:08 |
| `c/hemesandbox.c` | `d01aff48ee1790ed6ab8f1b7fd2470b9bafb2b50948f924f748443505bedf298` | 2026-12-30 00:36:10 |
| `c/sandbox_ns.c` | `d42591737ee8dbbed88ef501000a0cd7151fbe30f46eb22d9ba130d741860aa8` | 2026-12-30 00:27:18 |
| `c/sandbox_policy.c` | `4d712e43aa614ce9a21208ce90e1e5af1a81e22d024860489b32972c3fcbc220` | 2026-12-30 00:50:31 |
| `adapters/python_adapter.py` | `0d1e2f4339a8370eb213dceeaca57dfecf79667d1bbe7d966cbbfc46e76d89b0` | 2026-12-30 00:49:01 |

### 1.3 Snapshot drift and what it means for the findings

The first snapshot read at 00:31 had **several Critical/High defects** (listed and verified fixed in §4): `ack.error` event loss, non-fsync store writes, SIGPIPE daemon crash, recovery aborted by an orphan directory, unbounded adapter line buffering, PDEATHSIG cleared by an allowed `prctl`, socket permissions/peer credential gap, false cgroup reporting, and Python-adapter edge-value crashes.

While this review was in progress, another implementation pass fixed those issues across multiple rebuilds (00:39, 00:47, 00:51). They are **not open findings against the final snapshot**; they are documented with exact final verification in §4 so the work is not lost and so the earlier fixes can be regression-tested. The open findings in §3 are what remains on the final hashes above.

No repository source, binary, script or other document was modified by the review. Scratch files/data roots were under `/tmp`; all test daemons and adapters were killed.

### 1.4 What was run

- Master: final-snapshot WSL harnesses in `/tmp/hemera-master-*` (SIGPIPE, idle UDS, modes under umask 022 and 000, `ack.error`, generation/metrics, `doctor`/`workers`, Python-adapter key/value/restore edges, `prctl` escape, seccomp compatibility, 64 MiB line, orphan-dir recovery + metrics, spawn failure, manifest validation, CLI flag stripping, `--inproc`, raw RPC/name/manifest/concurrency matrix, hang timeout, kill -9/restart with queued events).
- Worker 1: Blood core review plus interim-snapshot repros (all re-checked or carried into §4 as fixed; remaining observations are Master-verified).
- Worker 2: C sandbox/security and Python-adapter review; C rebuilt cleanly with `blood-cc -O2 -Wall -Wextra -Werror`; sandbox suite and adapter suite rerun on final (`c/test_sandbox.sh` **88/88 PASS**, `adapters/test_python_adapter.py` **17/17 PASS**); seccomp/prctl/rlimit/namespace probes.
- Worker 3: black-box UDS/CLI adversarial matrix (raw Python sockets), including malformed RPC, name boundaries, manifest cases, process-adapter failures, concurrency and client-disconnect variants (the disconnect-crash and cgroup items were later re-verified as fixed by Master).

### 1.5 Severity scale

- **Critical** — silent data loss or direct compromise of a stated security boundary.
- **High** — serious availability/containment/data defect; fix proactively.
- **Medium** — real correctness/security/observability defect with preconditions or workarounds.
- **Low** — validation/spec/compatibility/edge drift; limited impact.
- **Info** — minor documentation, portability or hygiene issue.

**Open findings on the final snapshot:** 0 Critical, 1 High, 4 Medium, 9 Low, 5 Info. **No documented prototype limitation** (no TLS, no F2/F3, no scheduler/timers/DLQ, synchronous request handling, no filesystem jail per `c/README`) is counted as a defect except where the implementation's own promise/behavior contradicts it; e.g., the synchronous model is accepted, but an unbounded blocking read that freezes the whole daemon is counted.

---

## 2. Findings — summary (open on final snapshot)

| ID | Severity | Finding | Status |
|---|---|---|---|
| H-01 | High | Idle/incomplete UDS connection blocks the entire sequential daemon indefinitely | Confirmed |
| M-01 | Medium | Data-root/workspace directory and workspace-file permissions still umask-dependent | Confirmed |
| M-02 | Medium | Python adapter crashes on a lone surrogate in `put` key, creating a permanent poison event | Confirmed (direct + e2e) |
| M-03 | Medium | Manifest/resource validation accepts unknown keys, bogus enums/schema and `memory_mb=0` (disabled RLIMIT_AS) | Confirmed |
| M-04 | Medium | Generation and `hemera_checkpoints_total` double-count events | Confirmed |
| L-01 | Low | `metrics` still fails on an orphan actor directory (startup recovery itself is fixed) | Confirmed |
| L-02 | Low | Seccomp "basic" kills `id`, `ls -l`, `os.getgroups()` and xattr probes | Confirmed |
| L-03 | Low | CLI parsing/error drift (global flag stripping, unknown flags ignored, text errors under `--json`) | Confirmed |
| L-04 | Low | Process command tokenizer splits only on literal spaces; quoted arguments impossible | Confirmed (code) |
| L-05 | Low | Workspace `notes.json` write still uses non-fsync `write_atomic` (meta/mailbox now durable) | Confirmed (code + std docs) |
| L-06 | Low | Crash window leaves processed events in mailbox / `send` advances `next_seq` before mailbox write | Suspected (code reading only) |
| L-07 | Low | `--inproc` is a flag check only: accepted for process adapters, no TRUSTED marker, drops `--json` | Confirmed |
| L-08 | Low | Spawn failure still reported as `E_IO` with `last_error="recovered after unclean shutdown"` | Confirmed |
| L-09 | Low | `init` ignores `node.json` write failure; `doctor` initialized check is shallow | Confirmed (code) |
| I-01 | Info | `ioctl` allowlisted unfiltered while README says "terminal-`ioctl`" | Confirmed (code) |
| I-02 | Info | Adapter inherits daemon fd 7 → `/dev/ptmx` (listener/conn/lock fds are not leaked) | Observed (Worker 2, not re-probed final) |
| I-03 | Info | Actor IDs are predictable timestamp/schema strings, not 128-bit random | Confirmed |
| I-04 | Info | Documentation mismatch: `c/README` documents no filesystem jail; docs/06/08 still describe one | Confirmed |
| I-05 | Info | `E_UNKNOWN_METHOD` echoes the full method string (1 MiB request → 1 MiB response) | Confirmed |

---

## 3. Open findings — detail

### H-01 — High — Idle/incomplete UDS connection blocks the entire sequential daemon indefinitely

**Where:** `hemera/src/daemon.blood:243-258` (`read_conn_line` uses blocking `std.os.read` with no timeout or byte deadline), `:300-307` (`accept` → synchronous `handle_conn` before next accept), `:260-281` (blocking writes with no timeout); `hemera/src/client.blood:38-67` (client read has no timeout either).  
**Status:** Confirmed on the final binary (Master and Worker 1/3).

**Evidence.**

```text
# Client connects to hemerad.sock and sends nothing for 4 s:
$ python3 idle_client.py "$R/hemerad.sock" 4 &
$ timeout 2 ./hemera --root "$R" ping
ping while idle: rc=124 elapsed_ms=2009 out=''
# after the idle client closes:
after idle close alive=yes ping=pong
```

Worker 3 additionally held a partial request (`{"id":61,` with no newline): a second client got no response within 1.5–2 s and CLI ping hit its 3.01 s timeout; the daemon eventually resumes only when the stalled connection is closed. A hanging adapter (sleeps before `ready`) blocks the daemon for the full ~15 s timeout:

```text
hang: rc=1 elapsed=15s out='error [E_ADAPTER]: adapter read failed'
hang inspect: status=SUSPENDED pending=1 events=0 last_error='adapter read failed'
ping after hang: pong
```

**Impact.** One stalled local client freezes every RPC and actor operation for all users; a CLI waiting on it hangs forever (no read timeout). Sandboxed adapters can reach the host UDS (documented no-filesystem-confinement limit; Worker 2/3 exchanged `pong:ping` from inside the sandbox), so a buggy adapter can hold a connection open and block the daemon it runs under. The **synchronous, single-request-at-a-time model is not the defect**; the defect is that a client that never completes a request holds the accept loop forever with no read deadline.

**Suggested fix.** Apply per-connection read/write deadlines (nonblocking/poll or `SO_RCVTIMEO`/`SO_SNDTIMEO`), close incomplete connections after a short timeout, add a client-side response timeout, and optionally serve connections concurrently while serializing store mutations. Add a regression test with a held partial request.

---

### M-01 — Medium — Data-root/workspace directory and workspace-file permissions are still umask-dependent

**Where:** `hemera/src/store.blood:14-17` (`store_ensure_root` uses `make_dir_all` with ambient umask, no chmod), `hemera/src/store.blood:121` (`make_dir_all(actor_workspace_path)`), `hemera/src/runtime.blood:193` (`write_atomic` workspace file, mode 0644 per Blood docs), `hemera/src/cli.blood:194-201` (init, no chmod); intended contract `docs/06-architecture.md:433` ("0700 on `$HEMERA_HOME`"). The new protections at `daemon.blood:262` (`SO_PEERCRED` UID equality), `:284` (`ignore_sigpipe`), and `:298` (socket mode `0600`) are good and verified.

**Status:** Confirmed on the final binary.

**Evidence (final).**

```text
# default umask 022:
755 .../root
755 .../root/actors
755 .../root/actors/notes
600 .../root/actors/notes/meta.json
600 .../root/actors/notes/mailbox.json
755 .../root/actors/notes/workspace
644 .../root/actors/notes/workspace/notes.json
600 .../root/hemerad.sock

# umask 000:
777 .../root
777 .../root/actors
777 .../root/actors/notes
600 .../root/actors/notes/meta.json
644 .../root/actors/notes/workspace/notes.json
600 .../root/hemerad.sock
```

**Impact.** The Critical/High RPC path from the interim snapshot is closed: socket is `0600`, peer UID must equal the daemon euid, and meta/mailbox are `0600`. Residual issues remain: under the default umask another local user can list actor names and read workspace files such as `notes.json` (`0644` inside `0755` dirs); under a permissive umask (`000`) the root/actors/workspace dirs are `0777`, so another local user can unlink/replace the socket, metadata, workspace files or directory entries (sabotage/DoS) even though they cannot read `0600` meta/mailbox or issue RPCs. The documented `0700` root guarantee is still not met.

**Suggested fix.** Create/chmod `$HEMERA_HOME`, `actors/<name>`, and `workspace` to `0700` and sensitive workspace files to `0600` explicitly, independent of ambient umask; consider rejecting a data root whose mode grants group/other access. Add a permissions test under umasks 022 and 000.

---

### M-02 — Medium — Python adapter crashes on a lone surrogate in `put` key, creating a permanent poison event

**Where:** `hemera/adapters/python_adapter.py:181-192` (`put` validates `_json_safe(value)` at `:189` but never validates `decoded["key"]` before storing it at `:191`), `:44-51` (`_json_safe` helper), `:133-135` (`_emit` strict UTF-8 stdout at `:255`), `:199-222` (`_handle_deliver` builds/emits the ack outside `_apply`'s `try`), `:283-286` (top-level catches only `BrokenPipeError`/`KeyboardInterrupt`).  
**Status:** Confirmed on the final snapshot (direct and end-to-end).

**Evidence (direct, `master_adapter_edges.py`).**

```text
== put key surrogate ==
ready: {"t":"ready","name":"python-kv","state_version":1}
out: {"t":"restored"}
rc: 1
stderr_tail: ['    sys.stdout.write(_compact(message) + "\\n")',
              "UnicodeEncodeError: 'utf-8' codec can't encode character '\\ud800' in position 92: surrogates not allowed"]
```

**Evidence (end-to-end, final binary).**

```text
$ ./hemera --root $R actor send py --kind put --payload '{"key":"\ud800","value":1}' --json
{"id":1,"seq":1,"kind":"put","payload":"{\"key\":\"\\ud800\",\"value\":1}",...}
$ ./hemera --root $R actor run py --json
error [E_ADAPTER]: adapter closed its pipe or timed out     (rc=1)
$ ./hemera --root $R actor inspect py --json
{"name":"py",...,"status":"SUSPENDED","generation":1,"pending_events":1,"events_processed":0,...,"last_error":"adapter closed its pipe or timed out",...}
$ ./hemera --root $R actor run py --json
error [E_ADAPTER]: adapter closed its pipe or timed out     (rc=1; pending stays 1)
```

**What is already fixed (verified final):** `put` of a lone surrogate in **value**, `put` of `1e400`, and a restored state containing a lone surrogate now return graceful error acks or fall back to fresh state (see §4, F-09). Only the `put` **key** path remains unvalidated.

**Impact.** Contradicts `adapters/README.md:39-43,203-210` ("never crashes ... Bad deliver event or payload: never a crash, never a dropped ack"). One user-supplied event permanently blocks that actor: every retry re-delivers the same event and crashes the adapter; no DLQ/purge exists, so manual state/mailbox repair is needed.

**Suggested fix.** Validate the key as well (`_json_safe(decoded["key"])` or an explicit UTF-8 encodability check) before storing; wrap reply/state serialization and `_emit` in the handler's defensive `try/except` so any serialization failure returns an error ack with the unchanged canonical state instead of exiting; add tests for surrogate key, value and restore.

---

### M-03 — Medium — Manifest/resource validation still accepts invalid policies and disabled limits

**Where:** `hemera/src/daemon.blood:101-130` (only name, adapter and `fidelity_require` are checked), `hemera/src/protocol.blood:6-19` (`Manifest` defaults for every field), `hemera/src/store.blood:74-84` (only name + `fidelity_require`), `hemera/src/cli.blood:128-137` (exit code 1 for every error); `hemera/c/sandbox_policy.c:110-131` (`RLIMIT_AS` skipped when 0).  
**Status:** Confirmed on the final snapshot (Master, Worker 1/2/3).

**Evidence (final binary).**

```text
$ cat unk.json
{"name":"unk","adapter":"builtin:counter","unknown_key":123,"on_degrade":"whatever","fallback":"nonsense","schema":999}
$ ./hemera --root $R actor create unk -f unk.json
created actor unk (id act-...-999, status SUSPENDED)   unk_rc=0

$ cat zero.json   # {"name":"zero","adapter":"process","command":"python3 /bin/true","memory_mb":0}
$ ./hemera --root $R actor create zero -f zero.json
created actor zero ...   zero_mem_rc=0
# Worker 2 measured the C helper for --memory-mb 0: RLIMIT_AS == (-1, -1) (unlimited)

$ cat silent.json # {"name":"silent","adapter":"builtin:counter","on_degrade":"silent","fallback":""}
$ ./hemera --root $R actor create silent -f silent.json
created actor silent ...   silent_rc=0

$ ./hemera --root $R actor create notes   # duplicate of an existing actor
error [E_EXISTS]: actor already exists   dup_rc=1   (FR-5 expects exit 2)

# Correctly rejected (rc 1 E_MANIFEST): malformed JSON, non-objects, wrong field types,
# negative/overflow numeric fields, bogus fidelity_require, unknown adapter, empty process command.
```

Worker 3 additionally found accepted (rc 0): `{}` (empty manifest → default `builtin:notes`), partial `{"adapter":"builtin:counter"}`, `schema:2`, `fallback:"memory"` with `require:"logical"`, `fidelity_prefer:"bogus"`, a 500 KB `command`, and `memory_mb:u64::MAX` (creates fine, fails every run with helper exit 125). `store_create_actor` hard-codes initial status `"SUSPENDED"` (`store.blood:100`) though FR-5 says `CREATED` (also observed in §4 F-07 output).

**Impact.** Silent misconfiguration and broken policy invariants: typos/unknown keys accepted, `on_degrade:"silent"` without fallback accepted, invalid `fallback`/`fidelity_prefer`/`schema` accepted, and `memory_mb:0` silently disables the memory cap (FR-25). Duplicate-create exit code and initial status drift from FR-5. This is the main remaining configuration-safety gap.

**Suggested fix.** Add an explicit manifest validator at create: reject unknown keys, require `schema == 1` and required fields, validate `adapter`, `fidelity_require`, `fidelity_prefer`, `fallback`, `on_degrade`, enforce `fallback <= require` and `silent ⇒ explicit fallback`, enforce sane bounds on `memory_mb`/`pids_max`/`idle_timeout_s` and max lengths for `command`/`name`; treat manifest `memory_mb == 0` as invalid or as the default (reserve 0 for CLI helpers); map `E_EXISTS` to exit 2; align initial status with spec.

---

### M-04 — Medium — Generation and `hemera_checkpoints_total` double-count events

**Where:** `hemera/src/runtime.blood:197,317` (`generation += 1` per event) and `:160` (`generation += 1` again in `finish_run`); `hemera/src/daemon.blood:69` (`checkpoints += m.generation - 1`).  
**Status:** Confirmed on the final binary.

**Evidence (final binary).**

```text
$ ./hemera --root $R actor create gen >/dev/null   # builtin:notes
$ ./hemera --root $R actor send gen --kind add --payload '{"text":"a"}' >/dev/null
$ ./hemera --root $R actor send gen --kind add --payload '{"text":"b"}' >/dev/null
$ ./hemera --root $R actor run gen --json
{"name":"gen","processed":2,"generation":4,"status":"SUSPENDED",...,"reply":"{\"added\":\"b\",\"count\":2}"}
$ ./hemera --root $R metrics --json
{"actors":3,"suspended":3,"failed":0,"events_processed":3,"checkpoints":5,...}
```

`docs/08-mvp-specification.md:157` expects generation 3 after two adds; `docs/06-architecture.md:255-259` defines one generation per committed checkpoint. Three events across the test actors produced `checkpoints: 5`. (Builtin `notes` and process adapters both double-increment; Worker 1/3 reproduced on both.)

**Impact.** `generation` is not a checkpoint generation and `hemera_checkpoints_total` inflates roughly by events + runs; documented demo output and observability contract do not match, and generation-based fencing/GC assumptions would be wrong.

**Suggested fix.** Increment `generation` once per checkpoint commit (or keep a separate event counter) and track checkpoints with an explicit counter instead of `generation - 1`.

---

### L-01 — Low — `metrics` still fails on an orphan actor directory (startup recovery itself is fixed)

**Where:** `hemera/src/daemon.blood:60-74` (`metrics_counts` calls `store_load_meta(root, names[i])?` without per-actor catch), `hemera/src/store.blood:58-69` (`store_list_actor_names` returns every directory); recovery at `runtime.blood:360-377` now skips unreadable directories (fixed, §4 F-04).  
**Status:** Confirmed on the final binary.

**Evidence (final).** Kill -9 during a running process actor (`live` left `RUNNING`), create `actors/000/workspace` (simulating the create crash window), restart:

```text
restart: hemerad: listening root=... recovered=1 socket=...
inspect live: {"status":"SUSPENDED",...,"pending_events":1,"last_error":"recovered after unclean shutdown",...}
workers list: workers: 0 active cells (actors registered: 2; all idle)
metrics --json: error [E_IO]: could not compute metrics     metrics_rc=1
```

**Impact.** Recovery of real actors and worker reporting are fixed, but Prometheus/JSON metrics remain unavailable after the same crash residue until the orphan directory is manually removed; `registered_actors` also counts the orphan.

**Suggested fix.** In `metrics_counts` (and any other directory-wide aggregation such as registered count), skip directories without readable `meta.json` and log/count a skipped entry rather than failing the whole request.

---

### L-02 — Low — Seccomp "basic" still kills `id`, `ls -l`, `os.getgroups()` and xattr probes

**Where:** `hemera/c/sandbox_policy.c:298-388` (allowlist); `c/README.md:145` claims coverage "for normal adapter work".  
**Status:** Confirmed on the final binary (Master + Worker 2).

**Evidence (final `bin/hemesandbox`).**

```text
$ bin/hemesandbox --seccomp basic /usr/bin/id        → rc=159 (Bad system call)
$ bin/hemesandbox --seccomp basic /bin/ls -l /       → rc=159
# Worker 2: python3 -c 'import os; os.getgroups()' → rc=159; getxattr/lgetxattr probes → rc=159
# cat/stat/ls/date/env/python and the reference python-kv flow work.
```

Missing benign read-only syscalls include `getgroups` (115), `getxattr` (191), `lgetxattr` (192), `listxattr`/`llistxattr`.

**Impact.** Common coreutils/libc queries die with `SIGSYS` (159), confusing adapter authors and contradicting the README wording; not an escape.

**Suggested fix.** Add the benign query syscalls to the allowlist or narrow the README claim and document the exact limits.

---

### L-03 — Low — CLI parsing/error drift: global flags stripped from values; unknown flags ignored; `--json` errors are text

**Where:** `hemera/src/cli.blood:104-126` (`strip_root_and_json` scans all argv), `:79-87` (`flag_value` accepts any token pair, no unknown-flag rejection), `:128-137` (`print_response` always prints plain text on error), `:221` (`--inproc` takes precedence over `--json`), `:236` (`--kind` defaults to `"message"`).  
**Status:** Confirmed on the final binary (Master, Worker 1/3).

**Evidence (final and Worker 3).**
- Final binary: `actor send c1 --kind add --payload --json` → mailbox event has `"payload":""` (the `--json` token was removed as a global flag before parsing). `--payload --root /tmp/.../root` similarly removes the payload and consumes the next token as the data root.
- Worker 3: `actor send notes --kind add --paylod '{"text":"typo"}'` exits 0 and queues `payload:""`; later run returns `{"error":"invalid payload"}`. `actor send notes` with no `--kind` queues kind `message` though help lists `--kind K`. `hemera --root` (missing value) → `unknown command: --root` rc 2. `--json actor inspect ghost` prints plain-text `error [E_NOT_FOUND]: actor not found: ghost` on stderr, nothing on stdout.

**Impact.** Typos silently enqueue wrong/empty payloads, global flags can alter payload values or root selection, and `--json` consumers cannot parse failures. Low likelihood for well-formed JSON payloads, but automation-hostile.

**Suggested fix.** Parse global flags only before the command (or per subcommand), stop treating value tokens of `--kind`/`--payload`/`--command` as globals, reject unknown flags/missing option values, require or document `--kind`, and emit structured JSON errors under `--json`.

---

### L-04 — Low — Process command tokenizer splits only on literal spaces; quoted arguments impossible

**Where:** `hemera/src/runtime.blood:46-54` (`split_command` splits on `" "`, drops empty tokens).  
**Status:** Confirmed by code reading (Worker 2 adjacent observation); not an injection vector.

**Evidence.** `command = "python3 /tmp/my adapter.py"` becomes `["python3", "/tmp/my", "adapter.py"]`; no quoting/escaping syntax. Tokens are passed as separate argv entries after `--` to `hemesandbox`; shell metacharacters are not interpreted and cannot become helper options, but paths/arguments containing spaces or quotes cannot be expressed.

**Impact.** Legitimate adapters installed under paths with spaces cannot be configured; documentation/examples use simple paths.

**Suggested fix.** Support a manifest argv array (preferred) or a quoting parser; keep `execvp`/no-shell semantics.

---

### L-05 — Low — Workspace `notes.json` write still uses non-fsync `write_atomic` (meta/mailbox now durable)

**Where:** `hemera/src/runtime.blood:193` (`std.sys.Fs.write_atomic` for builtin notes workspace file); `store.blood:35-36,55` now correctly use `std.sys.Fs.write` for meta/mailbox (fixed, §4 F-02).  
**Status:** Confirmed by code + Blood API docs; not reproduced under power loss.

**Evidence.** Blood docs for `write_atomic`: "Provides rename atomicity without calling `fsync`"; `Fs.write` does temp file, fsync, rename, parent-dir sync (quoted in §4 F-02). `runtime.blood:193` still calls `write_atomic` for `notes.json`; process-adapter workspace files are written by the adapter and not fsynced by the daemon either.

**Impact.** After `actor run` returns, a host power loss can lose/revert the workspace `notes.json` (F1 artifact) while actor metadata/state is durable. For builtin notes the state in meta can regenerate the file on a later event, but the workspace observed immediately after recovery may be stale; process-adapter workspace files have no snapshot commit at all (prototype F1 limit).

**Suggested fix.** Use `Fs.write`/`write_durable` for runtime-managed workspace files (or explicitly document workspace durability boundaries); a real F1 snapshot/commit belongs to the workspace lifecycle work.

---

### L-06 — Low — Crash window leaves processed events in mailbox; `send` advances `next_seq` before mailbox write

**Where:** `hemera/src/runtime.blood:165-167` (meta `SUSPENDED` save then mailbox clear), `:119-125` (early return when pending empty, no compaction), `:206-208` (builtin clears before `finish_run`); `hemera/src/daemon.blood:163-169` (`next_seq` saved in meta then event appended in a separate durable write).  
**Status:** Suspected (code reading only; not fault-injected; both writes are now fsynced).

**Evidence.** If the process crashes after `runtime.blood:165` (meta has advanced `last_processed_seq`) but before `:167` clears `mailbox.json`, the next load sees no event with `seq > last_processed_seq` and `run_actor` returns at `:119-125` without compacting, leaving processed events in the mailbox until a later event-bearing run. If `store_save_mailbox` fails in `actor.send` after the meta save, the RPC returns `E_IO` but `next_seq` already advanced (sequence gap; no acknowledged event was lost because the failure returns before success).

**Impact.** Stale mailbox history and sequence gaps after rare failure windows; much less severe than pre-fix non-durable writes. No acknowledged event loss via this path alone.

**Suggested fix.** Compact the mailbox against persisted `last_processed_seq` whenever loading/running; persist `next_seq` + event in one atomic unit (single-file transaction/SQLite) or roll back on mailbox failure.

---

### L-07 — Low — `--inproc` is a flag check only: accepted for process adapters, no TRUSTED marker, drops `--json`

**Where:** `hemera/src/daemon.blood:118-121` (`is_inproc` only checks `allow_trusted`), `hemera/src/protocol.blood:89-112` (`ActorView` has no trusted/isolation field), `hemera/src/cli.blood:221` (`--inproc` takes precedence over `--json`).  
**Status:** Confirmed on the final binary (Master + Worker 3).

**Evidence (final).**

```text
$ ./hemera --root $RP daemon --allow-trusted &   # with --allow-trusted
$ ./hemera --root $RP actor create inp --adapter process --command true --inproc --json
created actor inp (id act-...-1, status SUSPENDED)     # plain text: --json dropped
inproc_rc=0
$ ./hemera --root $RP actor inspect inp --json
{"name":"inp","id":"act-...-1","adapter":"process","status":"SUSPENDED",...}   # no trusted/isolation field
```

Without daemon `--allow-trusted`, `--inproc` correctly returns `E_TRUSTED` rc 1. `flag:"inproc"` is accepted even for `adapter:"process"`; the class is neither stored nor shown.

**Impact.** Spec FR-32 requires `inproc` to be clearly marked and excluded from default paths (`inspect` shows TRUSTED badge); operators cannot tell which actors are trusted, and `--inproc` masks `--json`. The prototype has no in-process execution anyway, so current security impact is mislabeling/enforcement drift.

**Suggested fix.** Persist/validate `isolation_class`, reject `inproc` for adapters that cannot run trusted, surface `trusted`/`isolation_class` in inspect/list/workers output, and do not let `--inproc` override `--json`.

---

### L-08 — Low — Spawn failure still reported as `E_IO` with `last_error="recovered after unclean shutdown"`

**Where:** `hemera/src/runtime.blood:261` (`spawn_stdin(cmd)?` propagates `IoError`), `hemera/src/daemon.blood:177-180` (any `IoError` from `run_actor` invokes `recover_actors` and returns `E_IO: storage error while running actor`).  
**Status:** Confirmed on the final binary.

**Evidence (final; `HEMERA_SANDBOX_BIN` points to an existing non-executable regular file).**

```text
$ HEMERA_SANDBOX_BIN=$RS.badbin ./hemera --root $RS actor run sp --json
error [E_IO]: storage error while running actor     spawn_rc=1
$ ./hemera --root $RS actor inspect sp --json
{"name":"sp",...,"status":"SUSPENDED","generation":1,"pending_events":1,"events_processed":0,...,"last_error":"recovered after unclean shutdown",...}
$ ./hemera --root $RS workers list
workers: 0 active cells (actors registered: 1; all idle)
```

The earlier phantom-`RUNNING`/phantom-worker state is fixed (status becomes `SUSPENDED`, workers 0), but the cause/message are wrong: a spawn/exec setup error is classified as a storage `E_IO`, and the actor records `"recovered after unclean shutdown"` because the daemon calls global `recover_actors` for any `IoError`. The event remains pending, so work is not lost.

**Impact.** Misleading diagnostics and recovery accounting; operators cannot distinguish a bad `hemesandbox` path/permission (a cell launch failure) from store corruption or an actual unclean shutdown. Low severity after the phantom-state fix.

**Suggested fix.** Catch spawn/`make_dir_all` errors inside `run_actor`/`run_process` and call `record_error` with an accurate message; return `E_ADAPTER`/`E_CELL` for launch failures instead of `E_IO`; do not invoke global recovery for unrelated per-run I/O errors.

---

### L-09 — Low — `init` ignores `node.json` write failure; `doctor` initialized check is shallow

**Where:** `hemera/src/cli.blood:194-201` (`write_atomic` result for `meta/node.json` is discarded and init returns 0), `hemera/src/daemon.blood:79-86` (`initialized` checks existence of `meta/`), `hemera/src/store.blood:19-21` (`store_is_initialized` checks `meta` dir).  
**Status:** Confirmed by code reading.

**Evidence.** `let _ = try { ... write_atomic(node.json) ... false } catch { _ => false }` ignores failure and still prints "initialised Hemera data root"; `doctor` reports `initialized: true` whenever `meta/` exists, which daemon startup creates even without `hemera init`. (`sandbox_binary` no longer uses the hard-coded `/mnt/c/...` path — fixed in `runtime.blood:56-78`; it resolves `/proc/self/exe` sibling `bin/hemesandbox` first.)

**Impact.** `init` can report success on a failed metadata write; diagnostics cannot distinguish an initialized root from a daemon-created directory. Low.

**Suggested fix.** Propagate the `node.json` write error from `init`; have `doctor` check `meta/node.json` (and parse schema) rather than the directory alone.

---

### I-01 — Info — `ioctl` allowlisted unfiltered while README says "terminal-`ioctl`"

**Where:** `hemera/c/sandbox_policy.c:304` (`__NR_ioctl` allowed with no argument filter), `hemera/c/README.md:142` ("terminal-`ioctl`").  
**Status:** Confirmed by code reading.

**Evidence.** The seccomp filter allows every `ioctl` request code. In the daemon runtime stdin/stdout are pipes and stderr is `/dev/null`, so practical exposure is low; any inherited terminal/pty fd would allow all ioctl commands. **Suggested fix:** filter ioctl request codes in BPF via `args[1]` or reword the README.

---

### I-02 — Info — Adapter inherits daemon fd 7 → `/dev/ptmx`

**Where:** daemon spawn path (`std.sys.spawn_stdin` at `runtime.blood:261`); not a defect in `hemesandbox.c`.  
**Status:** Observed by Worker 2 on the interim snapshot (not re-probed on final; spawn path/fd handling unchanged). Inside an adapter: stdin/stdout pipes, stderr `/dev/null`, **fd 7 → `/dev/ptmx`**; daemon listener/connection/lock fds were not leaked (CLOEXEC).  
**Impact.** Minor fd-hygiene leak; inheriting a pty master could keep a pty alive or expose terminal ioctls (see I-01). **Suggested fix:** mark internal pty/terminal fds `CLOEXEC` or close non-stdio fds before exec.

---

### I-03 — Info — Actor IDs are predictable timestamp/schema strings, not 128-bit random

**Where:** `hemera/src/util.blood:79-82` (`new_id` = `"$prefix-$t-$salt"`), used by `store_create_actor` (`store.blood:86`).  
**Status:** Confirmed (final inspect IDs `act-<ns>-<schema>`, e.g. `act-1761091339437-1` and `act-...-999`).

FR-6 specifies "internal id is 128-bit random (ULID-like)". IDs leak creation time and uniqueness relies on the monotonic clock + single sequential daemon. Names are the primary address and there is no ID-based authorization, so impact is low. **Suggested fix:** generate a 128-bit CSPRNG ID (ULID-like) and keep timestamps out of the identifier.

---

### I-04 — Info — Documentation mismatch: no filesystem confinement despite docs/06/08 cell claims

**Where:** `hemera/c/README.md:188-196` explicitly documents "No filesystem confinement" (`--workspace` is only `chdir`); `docs/08-mvp-specification.md` FR-29/FR-30 still describe a read-only rootfs/workspace-only cell and per-cell host-file isolation; `docs/06-architecture.md:386-402` describes pivot/mount setup.  
**Status:** Confirmed by code and Worker 2/3 probes (host README readable, `/tmp` writable, `/proc/self/cgroup = 0::/init.scope`). **Not counted as a sandbox-escape bug** because `c/README` documents the limitation; the top-level MVP/architecture docs still promise the stronger profile and `doctor` previously reinforced it. **Suggested fix:** align docs/06/08 with the implemented profile (or implement rootfs/pivot/Landlock before marking FR-29/FR-30 met).

---

### I-05 — Info — `E_UNKNOWN_METHOD` echoes the full method string (1 MiB request → 1 MiB response)

**Where:** `hemera/src/daemon.blood:240` (`"unknown method: ${req.method}"`), `:267-280` (JSON-encodes/writes response); RPC cap 4 MiB at `:255`.  
**Status:** Confirmed by Worker 3. A 1 MiB method string produced `E_UNKNOWN_METHOD` with the full 1 MiB echoed in `message`; 3 MiB requests are accepted and would echo up to the 4 MiB cap. Local UDS only. **Suggested fix:** truncate/summarize `req.method` (e.g., max 120 bytes plus length/ellipsis).

---

## 4. Fixed during review (verified on the final snapshot; not open findings)

These defects were present on interim snapshots (first observed on `hemera` `7c489f33…` / `bin/hemesandbox` `67a5c63e…`) and were fixed by the implementation before/while this review completed. Each row was re-checked on the final snapshot (`4bddfc1b…` / `9af964dc…`). **They are the Critical/High findings of the earlier snapshot; none remains open on the final snapshot.**

| ID | Earlier finding (interim snapshot) | Fix in final snapshot | Final verification (exact observed output) |
|---|---|---|---|
| F-01 | **Critical** — `ack.error` silently lost events (run rc 0, `processed>0`, pending 0, events_processed 0, mailbox `[]`) | `runtime.blood:305-311` now aborts child, calls `record_error("adapter error on event …")`, leaves the event and later events in the durable mailbox; daemon returns `E_ADAPTER` | `run err --json` → `error [E_ADAPTER]: adapter error on event 1: simulated adapter error`, `run_rc=1`; inspect `status=SUSPENDED pending_events=1 events_processed=0 last_error="adapter error on event 1: simulated adapter error"`; `mailbox.json` still contains the event |
| F-02 | **High** — Store commits used non-fsync `write_atomic` + split meta/mailbox writes | `store.blood:35-36,55` use `std.sys.Fs.write` (temp file, fsync, rename, parent-dir fsync); docs updated | `blood show --docs std.sys.Fs.write` confirms fsync/rename/parent-dir sync; `store.blood` calls it for meta and mailbox. Residual workspace write → L-05 |
| F-03 | **High** — Client disconnect killed daemon via `SIGPIPE` (exit 141) | `daemon.blood:284` `std.sys.Process.ignore_sigpipe()` | `connect(); close()` then `sleep 0.4`: `alive=yes ping=pong`; after idle client close: `alive=yes ping=pong` |
| F-04 | **High** — One orphan actor directory aborted all startup recovery (recovered=0, RUNNING phantom, metrics E_IO) | `runtime.blood:360-377` per-actor `try/catch { continue }` skips unreadable dirs | restart log `recovered=1`; `inspect live` → `status=SUSPENDED`, `last_error="recovered after unclean shutdown"`; `workers list` → `0 active cells`; residual metrics → L-01 |
| F-05 | **High** — Adapter protocol line was unbounded in daemon memory | `runtime.blood:80-101` caps line at `16_777_216` bytes (`adapter protocol line exceeds 16 MiB`) | 64 MiB no-newline adapter: run rc 1 `error [E_ADAPTER]: adapter protocol line exceeds 16 MiB`; daemon `VmHWM` 2,560 kB → 18,944 kB (bounded), stayed alive |
| F-06 | **High** — Sandboxed adapter could clear `PR_SET_PDEATHSIG` via allowed `prctl` and survive daemon `SIGKILL` | `c/sandbox_policy.c:343-553` replaces blanket `__NR_prctl` with safe-option argument filter; `PR_SET_PDEATHSIG`/`PR_SET_SECCOMP` return `EPERM` | Direct: `prctl_ret -1 errno 1 EPERM 1`; adapter clearing PDEATHSIG then daemon `SIGKILL`: surviving processes `(none)`; `c/test_sandbox.sh` 88/88 includes teardown tests |
| F-07 | **High** — Socket/data access depended on umask; no peer-UID check (umask 000 → 0777 socket) | `daemon.blood:262` `std.os.unix_peer(conn)?.uid() == current_euid()`; `:298` `unix_listen_with_mode(sock, 64, 0o600)`; `Fs.write` creates meta/mailbox `0600` | Final modes: socket `600`, meta/mailbox `600`, peer UID check in code; residual dirs/workspace → M-01 |
| F-08 | **Medium** — `doctor`/`workers list` falsely claimed cgroup limits; profile not honest | `daemon.blood:85` `security_profile: process (namespaces+seccomp+rlimits; no cgroup, no fs jail) - NOT hardened for hostile multi-tenancy`; `:221` `cell class: process (namespaces + seccomp basic + rlimits; no cgroups in prototype)` | Final `doctor`/`workers list` outputs match the honest wording; C code has no cgroup use |
| F-09 | **Medium** — Python adapter crashed on `1e400`, lone surrogate in value, or corrupt restored state (poison event) | `python_adapter.py:44-51` `_json_safe` (canonical JSON + UTF-8 check); `:69-78` finite-float parser + `_loads`; `:85-104` validate restored state; `:175-190` validate `inc` result and `put` value | Direct final: `put value surrogate` → ack `{"error":"invalid payload"}` rc 0; `put value 1e400` → ack `{"error":"invalid payload"}` rc 0; `restore state surrogate` → `restored`, fresh count 1, stderr "falling back to fresh state". Residual `put` key → M-02 |
| F-10 | Earlier fixes verified: data-root lock; actor-name validation; fail-closed sandbox if helper missing (`HEMERA_ALLOW_UNSANDBOXED`); top-level `PDEATHSIG`; structured `metrics --json`; hard-coded sandbox path removed | `daemon.blood:283-290,91-97`; `runtime.blood:218-235,56-78`; `hemesandbox.c` PDEATHSIG chain | Second daemon exits 1 `another daemon already holds ...hemerad.lock`; traversal/malformed names `E_NAME`; normal daemon SIGKILL leaves `(none)` surviving; missing helper refused; final metrics JSON structured; `sandbox_binary` uses `/proc/self/exe` sibling first |

---

## 5. Adversarial test matrix (final snapshot unless noted)

All rows below were observed on the final snapshot (`hemera` `4bddfc1b…`, `bin/hemesandbox` `9af964dc…`) or by Worker 3 on `7c489f33…` where marked W3-7c. `$R` is a fresh `/tmp/hemera-master-*` root. Outputs are trimmed; `...` means omitted fields/bytes.

| # | Area / case | Command or probe | Observed output / status | Verdict |
|---|---|---|---|---|
| 1 | Valid ping | raw UDS `{"id":1,"method":"ping"}\n` | `{"id":1,"ok":true,...,"result":"pong"}` | Pass |
| 2 | Invalid JSON | `not json\n` | `E_BAD_REQUEST` "request is not valid JSON for the Hemera RPC schema" | Pass |
| 3 | Non-object / empty / NUL / bad UTF-8 / wrong `id` type | `[1,2,3]\n`, `\n`, `{"id":9,"method":"ping"}\x00\n`, `\xff\xfe\n`, `{"id":"x","method":"ping"}\n` | `E_BAD_REQUEST`; bad UTF-8 message `request is not UTF-8` | Pass |
| 4 | Missing method / empty object / unknown method / extra field | `{"id":7,"method":""}\n`, `{}`, `{"id":8,"method":"no.such.method"}`, `{"id":3,"method":"ping","extra":"x"}` | `E_UNKNOWN_METHOD` (id echoed if decoded), extra field ignored → `pong` | Acceptable; permissive decode noted in M-03 |
| 5 | Multiple requests in one connection | two `ping` lines in one `sendall` | Only first answered (`id:1 pong`), second discarded | Pass by one-request-per-connection design |
| 6 | Oversized request >4 MiB | `ping` + 4 MiB+8 KiB payload string | `E_BAD_REQUEST`, `request too large` | Pass |
| 7 | 16 concurrent sends | 16 raw `actor.send` threads to same actor | `ok=16/16 seqs=[1..16]`; inspect `pending=16 events=0 gen=1`; daemon alive | Pass |
| 8 | 30/100 concurrent pings (W3-7c) | concurrent raw pings | 30/30 in 0.02 s; 100/100 in 0.05 s | Pass |
| 9 | Traversal/bad names | raw `actor.create` names `../evil`, `/abs`, `unicodé`, empty, 100×`a`, `has space`, `ctrl\x01`, `..`, `.hidden`, 65×`a`; Worker 3 30 traversal attempts across 6 methods + 18 malformed names | All `E_NAME` (30/30, 18/18 on W3-7c; final Master matrix same for create) | Pass |
| 10 | Valid boundary names / duplicate | 64×`a`, `valid_1`, `valid.1-2`; duplicate `valid_1`; duplicate CLI `notes` | Created `status SUSPENDED`; duplicate RPC `E_EXISTS`; CLI duplicate `error [E_EXISTS]: actor already exists` rc 1 | Pass (status/exit drift in M-03) |
| 11 | Missing actor / traversal send | `actor.{send,inspect,run,suspend,delete}` name `missing`; `actor.send` name `../x` | `E_NOT_FOUND` all five; `../x` → `E_NAME` | Pass |
| 12 | Malformed manifest / wrong types / bogus fidelity | `{bad`, `command:123`, `fidelity_require:"bogus"` | `E_MANIFEST` (rc 1) with clear messages | Pass |
| 13 | Permissive manifest validation | unknown key, `on_degrade:"whatever"`, `fallback:"nonsense"`, `schema:999`; `memory_mb:0`; `on_degrade:"silent", fallback:""`; `{}`; partial manifest (Worker 3) | All created rc 0; `memory_mb:0` yields `RLIMIT_AS=(-1,-1)` (Worker 2) | Defect M-03 |
| 14 | Process adapter: nonexistent command | `--command no-such-hem-mera-cmd`; send; run | `error [E_ADAPTER]: adapter closed its pipe or timed out` rc 1; event pending, daemon alive | Pass |
| 15 | Process adapter: immediate exit / garbage / wrong handshake (W3-7c/Worker 1) | `true`, writes `this is not json`, writes `{"t":"hello"}` | `E_ADAPTER` (`adapter closed its pipe or timed out` / `malformed ready line` / `did not say ready`), pending retained, daemon alive | Pass |
| 16 | Process adapter hangs | adapter sleeps before `ready`; `timeout 25 actor run` | rc 1, elapsed **15 s**, `E_ADAPTER: adapter read failed`; inspect `SUSPENDED pending=1`; ping after = `pong` | Timeout works; blocks daemon during wait (H-01) |
| 17 | Adapter `ack.error` | custom adapter acks event 1 with `"error":"simulated adapter error"`; run; inspect; mailbox; rerun | `error [E_ADAPTER]: adapter error on event 1: simulated adapter error` rc 1; inspect `SUSPENDED pending=1 events=0 last_error=...`; mailbox retains event; rerun same error | Fixed (F-01) |
| 18 | 64 MiB unterminated adapter line | stream 64 MiB `'A'` no newline; run | rc 1 `E_ADAPTER: adapter protocol line exceeds 16 MiB`; daemon `VmHWM` 2,560 kB → 18,944 kB; alive | Fixed/bounded (F-05) |
| 19 | Client connect+close / early disconnect | raw UDS `connect(); close()`; ping | alive=yes, ping=pong; Worker 3's send-then-close/RST/SHUT_RD variants no longer kill daemon after fix | Fixed (F-03) |
| 20 | Idle / partial client | connect, send nothing 4 s; concurrent `timeout 2 ping`; Worker 3 held `{"id":61,` | `rc=124 elapsed_ms=2009 out=''`; after close alive=yes ping=pong | **Defect H-01** |
| 21 | Generation / metrics | notes actor, 2 `add`, 1 `run`; `metrics --json` | run `processed:2 generation:4`; metrics `events_processed:3 checkpoints:5` for 3 events | Defect M-04 |
| 22 | Python adapter key surrogate | `put` payload `{"key":"\ud800","value":1}` direct + e2e | direct rc 1 `UnicodeEncodeError ... surrogates not allowed`; e2e `E_ADAPTER: adapter closed its pipe or timed out` rc 1, `pending=1`, repeats | **Defect M-02** |
| 23 | Python adapter value / float / restore edges | `put` value `\ud800`; `put` value `1e400`; restore state `{"count":0,"kv":{"k":"\ud800"}}` | value surrogate → ack `{"error":"invalid payload"}` rc 0; `1e400` → same; restore → `restored`, fresh count 1, stderr fallback | Fixed (F-09) |
| 24 | `prctl` clear PDEATHSIG | direct helper `prctl(1,0,0,0,0)`; e2e adapter clears then daemon `SIGKILL` | direct `prctl_ret -1 errno 1 EPERM 1`; survivors after daemon kill `(none)` | Fixed (F-06) |
| 25 | Normal daemon SIGKILL | process adapter sleeping; `kill -9` daemon; inspect survivors | no surviving helper/adapter (F-10) | Fixed |
| 26 | Seccomp compatibility | `bin/hemesandbox --seccomp basic /usr/bin/id`; `/bin/ls -l /`; Worker 2 getgroups/xattr probes | `id_rc=159`, `ls_rc=159` (Bad system call); getgroups/xattr 159; cat/stat/python work | Defect L-02 |
| 27 | Sandbox introspection / cgroup | Worker 2/3 probe inside cell | hostname `hemera-cell`, pid=1 ppid=0, CapEff=0, NoNewPrivs=1, Seccomp=2; RLIMIT_AS 256 MiB/NPROC 64; `/proc/self/cgroup=0::/init.scope`; host README readable, `/tmp` writable; host TCP unreachable; host AF_UNIX reachable | Pass for namespaces/seccomp/rlimits; no FS jail/cgroup per c/README (I-04) |
| 28 | `doctor` / `workers list` | `doctor`; `workers list` | `security_profile: process (namespaces+seccomp+rlimits; no cgroup, no fs jail) ...`; `cell class: process (namespaces + seccomp basic + rlimits; no cgroups in prototype)` | Fixed (F-08) |
| 29 | Permissions default / umask 000 | init+daemon, create/send/run notes; `stat -c '%a %n'` under umask 022 and 000 | 022: root/actors/workspace 755, meta/mailbox/socket 600, notes.json 644; 000: dirs 777, meta/mailbox/socket 600, notes.json 644 | **Defect M-01** |
| 30 | Kill -9 during queued events + restart | create notes, send 3 `add`, kill -9, restart, inspect/run | socket exists after kill; restart log `recovered=0`; pre-run `SUSPENDED pending=3`; run `processed:3 generation:5`; notes.json `{"notes":["n1","n2","n3"]}` | Pass (process-crash; power-loss durability now F-02/L-05) |
| 31 | Kill -9 running actor + orphan dir | slow adapter running (`RUNNING`), kill daemon, `mkdir actors/000/workspace`, restart | log `recovered=1`; inspect live `SUSPENDED pending=1 last_error="recovered after unclean shutdown"`; workers `0 active cells`; `metrics --json` → `E_IO` rc 1 | Fixed F-04; residual L-01 |
| 32 | Spawn failure | `HEMERA_SANDBOX_BIN=<644 file>`; create/send/run process actor | `error [E_IO]: storage error while running actor` rc 1; inspect `SUSPENDED pending=1 last_error="recovered after unclean shutdown"`; workers 0 active | Defect L-08 |
| 33 | Duplicate daemon same root | start B while A live | B exits 1 `hemerad: another daemon already holds .../hemerad.lock`; A alive; ping `pong` | Fixed (F-10) |
| 34 | Socket deleted while daemon live (W3-7c) | `rm $R/hemerad.sock`; CLI ping | ping fails after 3 s retries; daemon process stays alive (unlinked inode); restart required | Expected operator restart; informational |
| 35 | CLI flag stripping / defaults (final + W3-7c) | `actor send c1 --kind add --payload --json`; W3: no `--kind`, `--paylod` typo, `--json` error, `--root` no value | final payload `""`; W3: kind `message`, typo queues payload `""`, plain stderr error, `unknown command: --root` rc 2 | Defect L-03 |
| 36 | `--inproc` | with/without `--allow-trusted`; `--inproc --json`; inspect | without flag `E_TRUSTED` rc 1; with flag creates process adapter, plain output, inspect has no trusted field | Defect L-07 |
| 37 | Process command quoting | code reading `split_command("python3 /tmp/my adapter.py")` | Tokens `["python3","/tmp/my","adapter.py"]`; not shell-injected | Defect L-04 |
| 38 | Sandbox test suite / adapter suite | `bash c/test_sandbox.sh`; `python3 adapters/test_python_adapter.py` | **88/88 PASS**; **17/17 PASS** | Pass; suite does not cover M-02 `put` key surrogate |
| 39 | 1 MiB unknown method (W3-7c) | `{"id":71,"method":"MMM…(1 MiB)"}` | `E_UNKNOWN_METHOD` with full 1 MiB echoed in `message` | Info I-05 |
| 40 | Signal / SIGTERM graceful shutdown / delete/GC / fidelity memory notify | not exercised in this pass | Not tested | Not covered; out of scope/time |

**Notes on behavior not counted as bugs:** idle-vs-active sequential handling itself is the documented synchronous design; multiple requests on one connection serve only the first; missing method returns `E_UNKNOWN_METHOD`; extra RPC fields are ignored; deletion of the live socket requires restart; adapter stderr is redirected to `/dev/null` by the daemon (AAP allows capture/ignore). Not implemented by design/scope: TLS, F2/F3, scheduler/timers/DLQ/auto-suspend/outbox/effects, multi-node.

---

## 6. What is solid

- **Durability of metadata/mailbox (now fixed):** `store_save_meta`/`store_save_mailbox` use `std.sys.Fs.write` (fsync file + rename + parent-dir fsync, confirmed by Blood docs), and `actor send` returns only after both writes. `kill -9` recovery keeps queued events and workspace state; residual workspace-file caveat is L-05.
- **RPC parser robustness:** malformed/non-object/empty/NUL/non-UTF-8/oversized/wrong-type requests return structured `E_BAD_REQUEST`; unknown methods `E_UNKNOWN_METHOD`; missing actors `E_NOT_FOUND`; 16 concurrent send clients got unique contiguous seqs; 30/100 concurrent ping probes succeeded; 3 MiB accepted and >4 MiB rejected as `request too large` without harming the daemon; EOF-without-newline/half-close handled.
- **Actor-name path safety:** strict validator (`util.blood:53-72`) + gate on all actor-scoped RPCs (`daemon.blood:91-97`); Worker 3's 30 traversal attempts across six methods, 18 malformed names and 11 valid boundary names all behaved correctly; no filesystem escapes.
- **Connection lifecycle safety (now fixed):** `ignore_sigpipe()` prevents client early-close/RST/SHUT_RD from crashing the daemon; closing a stalled connection no longer kills it. (A held connection still blocks until closed — open H-01.)
- **Process-adapter isolation failures:** nonexistent command/binary, immediate exit, garbage/wrong handshake, and 15 s hang return `E_ADAPTER` with event pending, correct `SUSPENDED` status, and daemon alive; `ack.error` now aborts the run and retains the event; 16 MiB protocol-line cap prevents unbounded memory growth (peak ~19 MB in the 64 MiB test).
- **Crash recovery:** startup skips orphan/unreadable actor dirs and recovers `RUNNING` actors to `SUSPENDED` (`recovered=1`); workers list correctly shows 0 active cells; second daemon is refused by the exclusive data-root lock; stale socket is removed on restart; normal daemon SIGKILL tears down the entire helper/adapter chain.
- **Sandbox core (within documented limits):** user/mount/PID/net/UTS/IPC namespaces, private mount propagation, hostname `hemera-cell`, capability drop (`CapEff=0`), `NoNewPrivs=1`, `Seccomp=2`, `clone` namespace-flag filter + `clone3 → ENOSYS`, safe `prctl` option allowlist (PDEATHSIG clear returns EPERM), rlimits (`CORE=0`, `NOFILE=1024`, `NPROC`/`AS` enforced), no host TCP routing, helper C rebuilt cleanly with `-Wall -Wextra -Werror`, helper disassembly matched shipped binary, fail-closed when helper missing, `c/test_sandbox.sh` 88/88.
- **Socket access control (now fixed):** socket mode `0600`, `SO_PEERCRED` UID check, meta/mailbox `0600`; peer mismatch returns without reading; `doctor`/`workers list` report the active profile honestly.
- **Python adapter standard paths:** valid sessions, Unicode, `put`/`get`/`inc`, invalid payload errors, malformed lines, invalid restore fallback, EOF/shutdown exit 0 all work; value-level surrogate/`1e400`/huge-int and restored-state validation now pass (only `put` key surrogate remains, M-02).

---

## 7. Recommended fix order

1. **H-01** — add UDS read/write deadlines/timeouts (or concurrent connection handling with serialized writes) and a client response timeout.
2. **M-02** — validate `put` key for UTF-8/JSON safety and wrap ack/checkpoint serialization in the handler's defensive path.
3. **M-03** — strict manifest validator (unknown keys, `schema == 1`, enums, fidelity combos, resource bounds, `memory_mb=0`); duplicate-create exit code 2.
4. **M-01** — explicit `0700` root/actor/workspace dirs and `0600` workspace-sensitive files independent of umask.
5. **M-04** — one generation increment per checkpoint; explicit checkpoint counter.
6. **L-01..L-09** — metrics skip unreadable dirs; seccomp benign allowlist additions; CLI parsing/JSON errors; argv manifest; workspace durable writes; compact mailbox/atomic send; inproc class/marker; accurate spawn error; init/diagnostic checks.
7. **I-01..I-05** — ioctl arg filter; fd hygiene; random IDs; doc alignment for FS confinement; method echo cap.
8. **Regression suite** — add tests for: held partial UDS connection, `put` surrogate key, manifest rejection matrix, permissions under umask 000/022, generation/metrics, `ack.error` retention, helper-missing fail-closed, prctl escape, 16 MiB+ line, orphan-dir recovery + metrics.

---

*End of report. Only this document was created/modified by the review; no source, binary, scripts or other docs were touched.*

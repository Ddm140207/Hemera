# Hemera 0.1 — Implementation Reference

Reference for the **implemented** Hemera 0.1 prototype: CLI, daemon, RPC wire
protocol, on-disk store, execution/commit protocol, built-in actors, AAP v1
and `hemesandbox`. It is derived from the source tree (`hemera/src/*.blood`,
`hemera/adapters/`, `hemera/c/`, `hemera/examples/`) and verified against the
built binary (`hemera` 0.1.0, Blood 0.0.27) by live probes on WSL2
(Ubuntu 24.04) using isolated data roots.

Where the proposed design in `docs/06-architecture.md` differs from the code,
this document describes the code; see §14. Discrepancies with other shipped
docs are listed in §15.

> **Revision note (supersedes earlier probe notes).** The current tree contains
> behavior that older notes described differently:
>
> - The daemon **does** take an exclusive per-root lock (`<root>/hemerad.lock`).
>   A second daemon on the same root exits 1 and leaves the socket alone.
> - `fidelity_require = "process"` or `"memory"` **is** enforced at run time
>   (refuse or degrade; §7.2).
> - `metrics --json` returns a `MetricsCounts` object, and the idle metric is
>   `hemera_idle_compute_millis` (not `prometheus_text_available` /
>   `hemera_idle_actors_zero_compute`).
> - A process adapter is **refused** when `hemesandbox` cannot be found, unless
>   `HEMERA_ALLOW_UNSANDBOXED=1` is set (§7.4).
> - `suspended_count` starts at `1` at actor creation.
> - The client connection error uses a plain ASCII hyphen:
>   `cannot connect to hemerad at <sock> - is ... running?`

---

## Contents

1. [Binary, modes and root resolution](#1-binary-modes-and-root-resolution)
2. [CLI](#2-cli)
3. [Daemon (`hemerad`)](#3-daemon-hemerad)
4. [RPC wire protocol](#4-rpc-wire-protocol)
5. [Data model and JSON shapes](#5-data-model-and-json-shapes)
6. [Storage layout and commit protocol](#6-storage-layout-and-commit-protocol)
7. [Execution semantics](#7-execution-semantics)
8. [Fidelity model](#8-fidelity-model)
9. [Built-in actors](#9-built-in-actors)
10. [AAP v1 (Actor Adapter Protocol)](#10-aap-v1-actor-adapter-protocol)
11. [`hemesandbox`](#11-hemesandbox)
12. [Observability: metrics, workers, doctor, logs](#12-observability-metrics-workers-doctor-logs)
13. [Security model and known gaps](#13-security-model-and-known-gaps)
14. [Deviations from `docs/06-architecture.md`](#14-deviations-from-docs06-architecturemd)
15. [Shipped docs vs. implementation](#15-shipped-docs-vs-implementation)

---

## 1. Binary, modes and root resolution

| Item | Value |
|---|---|
| Product | Hemera **0.1.0** ("prototype"), built with Blood 0.0.27 (`package.blood`: `version: "0.1.0"`, entry `hemera.main`) |
| Main binary | `hemera/hemera` — one Linux ELF 64-bit x86-64 (PIE, dynamically linked, stripped; 1,018,272 bytes at this build) |
| Sandbox helper | `hemera/bin/hemesandbox` — separate Linux ELF x86-64 (26,968 bytes), built from `hemera/c/` |
| Modes | One executable: CLI client (default), daemon (`hemera daemon`), built-in AAP adapter process (`hemera __adapter <kind>`) |
| Host requirement | Linux (Unix domain sockets; user namespaces for the sandbox). No Windows/macOS build |

The daemon keeps **no authoritative in-memory state**: every request reloads
`meta.json`/`mailbox.json` from the data root.

### 1.1 Global argument stripping

`main()` calls `strip_root_and_json(args)` over the whole argv (program name is
not included in `std.os.args()`). The function scans left to right:

| Token pattern | Effect |
|---|---|
| `--root` followed by another token | Both consumed; `root_explicit = <next token>` (**last** occurrence wins) |
| `--root` as the final token (no value) | Not recognized; left in `rest` as an ordinary token |
| `--root=DIR` | Not recognized; left in `rest` (and typically causes a usage error or is ignored) |
| `--json` (anywhere) | Consumed; `want_json = true` |

Stripping happens **before** command dispatch, so `--root DIR` and `--json`
work before, between, or after other arguments. Because `--json` is removed
unconditionally, it cannot be used as a flag value (for example as a payload).

The remaining tokens (`rest`) are dispatched on `rest[0]`.

### 1.2 Root resolution

`resolve_root(root_explicit)` in `util.blood`:

1. `root_explicit` if it is non-empty (`--root ""` counts as not supplied).
2. `$HEMERA_HOME` if set and non-empty.
3. `$HOME/.hemera` if `HOME` is set and non-empty.
4. `/tmp/.hemera` if `HOME` is unset or empty.

Roots are used verbatim (no normalization, no `~` expansion). The socket is
always `<root>/hemerad.sock`.

### 1.3 Environment variables read by the implementation

| Variable | Read by | Meaning |
|---|---|---|
| `HEMERA_HOME` | CLI (`resolve_root`) | Default data root when `--root` is absent |
| `HOME` | CLI (`resolve_root`) | Fallback base for `~/.hemera` |
| `HEMERA_SANDBOX_BIN` | daemon (`sandbox_binary`, process path) | If non-empty and the path exists, used as the sandbox launcher |
| `HEMERA_ALLOW_UNSANDBOXED` | daemon (`run_process`) | Only the exact value `1` permits direct (unsandboxed) spawn when `hemesandbox` is not found |
| `HEMERA_SANDBOX_TRACE` | `hemesandbox` | Non-empty and not `0`: one trace line to stderr before `exec` |

---

## 2. CLI

### 2.1 Exit codes and streams

| Code | Meaning | Stream |
|---|---|---|
| `0` | Success (including `help`, `version`) | stdout |
| `1` | RPC error (`error [CODE]: message`), client/connection error (`error: message`), unreadable manifest file, `init` root-creation failure | stderr |
| `2` | CLI usage error: no arguments (usage text goes to **stdout**), unknown command, unknown `actor` subcommand, missing actor name | stderr (except no-args usage on stdout) |

Error printing (`cli.blood`):

- RPC error response (`ok == false`): `error [<code>]: <message>\n` on stderr, exit 1.
- Client-side failure (cannot connect, write/read/decode): `error: <message>\n` on stderr, exit 1. No JSON error envelope, even with `--json`.
- Success: `print_response` writes `<result>\n` to stdout and exits 0. A stdout write failure exits 1.
- Several daemon results already end in `\n` (`actor.create` text, `actor.run`/`resume` text, `actor.list` non-empty text, `workers list` text, `metrics` text), so the CLI output for them ends with a **blank line**.
- The client never inspects `ok` JSON itself; it prints `resp.result` verbatim.

Every CLI RPC request uses `id = 1` and `name = ""` unless noted.

### 2.2 Usage text (verbatim, printed by `hemera help` / `-h` / `--help` and by `hemera` with no arguments)

```text
hemera 0.1.0 — persistent actor kernel (single node)

USAGE
  hemera [--root DIR] <command> [args]

COMMANDS
  init [--dev]                       initialise a data root
  daemon [--allow-trusted]           run hemerad in the foreground
  actor create <name> [-f file.json | --adapter A --command C ...]
  actor list                         list actors
  actor inspect <name>               show actor state and fidelity
  actor run <name>                   process pending events, then suspend
  actor resume <name>                restore and process pending events
  actor suspend <name>               mark the actor suspended (idempotent)
  actor send <name> --kind K [--payload JSON]
  actor delete <name>                delete actor and its workspace
  workers list                       list active worker cells
  metrics                            Prometheus metrics text
  doctor                             environment checks
  version                            print version

GLOBAL FLAGS
  --root DIR    data directory (default $HEMERA_HOME or ~/.hemera)
  --json        machine-readable output where supported
```

### 2.3 Command summary

| Command | Executed | RPC method | `req.flag` | CLI notes |
|---|---|---|---|---|
| *(none)* | locally | — | — | Usage to stdout, exit 2 |
| `version`, `--version`, `-V` | locally | — | — | stdout `hemera 0.1.0 (prototype; Blood 0.0.27)`, exit 0; no daemon, root ignored |
| `help`, `--help`, `-h` | locally | — | — | Usage text stdout, exit 0; no daemon |
| `init [--dev]` | locally | — | — | §2.5; no daemon; `--dev` ignored |
| `daemon [--allow-trusted]` | in-process | — | — | §3; foreground; `--allow-trusted` exact-token flag; other flags ignored |
| `__adapter [notes\|counter\|echo]` | in-process | — | — | §10.5; default `notes`; no validation of kind |
| `actor create <name> ...` | RPC | `actor.create` | `"inproc"` if `--inproc`, else `"json"` if `--json`, else `""` | §2.6 |
| `actor list` | RPC | `actor.list` | `"json"` or `""` | §4.5 |
| `actor inspect <name>` | RPC | `actor.inspect` | `"json"` or `""` | §4.5 |
| `actor send <name> [--kind K\|-k K] [--payload JSON]` | RPC | `actor.send` | `"json"` or `""` | kind default `message`, payload default `""`; `--kind` beats `-k` |
| `actor run <name>` | RPC | `actor.run` | `"json"` or `""` | synchronous; §7 |
| `actor resume <name>` | RPC | `actor.resume` | `"json"` or `""` | identical to `actor.run` |
| `actor suspend <name>` | RPC | `actor.suspend` | `"json"` or `""` | idempotent |
| `actor delete <name>` | RPC | `actor.delete` | `"json"` or `""` | daemon ignores the flag; always text |
| `workers list` | RPC | `workers.list` | `"json"` or `""` | `workers` with no/some other subcommand still sends `workers.list` |
| `metrics` | RPC | `metrics` | `"json"` or `""` | |
| `doctor` | RPC | `doctor` | `"json"` or `""` | |
| `ping` | RPC | `ping` | always `""` | `--json` ignored; prints `pong` |
| anything else | locally | — | — | stderr ``error: unknown command: <cmd> (try `hemera help`)``, exit 2 |

`--json` is a single global boolean for the whole invocation; there is no
per-subcommand `--json` parsing. It changes the response only where the daemon
checks `req.flag == "json"` (§4.5).

### 2.4 Command-flag scanning rules

`flag_value`, `has_flag`, `parse_u64_arg` in `cli.blood` are simple scans over
`rest` (which still contains the command/subcommand/name tokens):

- A flag is matched only as an **exact token** with a following token:
  `hemera actor create n --adapter builtin:echo` works; `--adapter=builtin:echo`
  does not (the token is ignored and the default is used).
- First occurrence that has a following token wins. Values may start with `-`.
- Unknown flags and stray positional tokens are ignored.
- `parse_u64_arg`: non-numeric value → the default is used.
- `actor create` name: `rest[2]` if present, non-empty, and not starting with
  `-`; otherwise "missing name".

### 2.5 Local commands

**`version` / `--version` / `-V`** → stdout:

```text
hemera 0.1.0 (prototype; Blood 0.0.27)
```

**`init [--dev]`** (no daemon required):

1. `store_ensure_root(root)`: `mkdir -p <root>/actors` and `<root>/meta`. Failure → stderr `error: cannot create data root <root>`, exit 1.
2. Atomically writes `<root>/meta/node.json` with exactly `{"schema":1,"version":"0.1.0"}`. A write failure here is **swallowed** (still exits 0).
3. Prints to stdout (3 lines) and exits 0:

```text
initialised Hemera data root at <root>
next: hemera daemon --root <root> &
      hemera actor create notes --root <root>
```

- Idempotent (re-runs overwrite `node.json`).
- `--dev` is accepted by nobody and ignored. No example actor, no config, no daemon start, no cgroups, no directory permissions change (`mkdir` default mode with umask).

**`actor` without/with a bad subcommand:**

| Situation | stderr | Exit |
|---|---|---|
| `hemera actor` (no sub) | `error: usage: hemera actor  <name>` (double space: sub is empty) | 2 |
| `hemera actor <sub>` where `<sub>` is a valid command but no name follows (or the token after it starts with `-`) | `error: usage: hemera actor <sub> <name>` | 2 |
| `hemera actor create` with no name | `error: usage: hemera actor create <name> [flags]` | 2 |
| `hemera actor frobnicate x` | `error: unknown actor subcommand: frobnicate` | 2 |

### 2.6 `actor create`

```text
hemera [--root DIR] [--json] actor create <name> [-f FILE | --file FILE]
        [--adapter A] [--command C] [--fidelity F] [--prefer P]
        [--fallback B] [--on-degrade D] [--idle-timeout-secs N]
        [--memory-mb N] [--pids-max N] [--inproc]
```

Manifest construction (`build_manifest_text`):

| Flag | Field | Default | Notes |
|---|---|---|---|
| `-f FILE` / `--file FILE` | sent as the manifest string | — | If `-f` has a value it wins over `--file` and every other flag. File text is read and sent **verbatim**. Read failure → stderr `error: cannot read manifest file <file>`, exit 1 (local, no daemon contact) |
| `--adapter A` | `adapter` | `builtin:notes` | |
| `--command C` | `command` | `""` | |
| `--fidelity F` | `fidelity_require` | `workspace` | |
| `--prefer P` | `fidelity_prefer` | value of `--fidelity` | |
| `--fallback B` | `fallback` | value of `--fidelity` | |
| `--on-degrade D` | `on_degrade` | `notify` | |
| `--idle-timeout-secs N` | `idle_timeout_s` | `0` | non-numeric → `0` |
| `--memory-mb N` | `memory_mb` | `256` | non-numeric → `256` |
| `--pids-max N` | `pids_max` | `64` | non-numeric → `64` |
| *(implicit)* | `schema` = `1`, `name` = `<name>`, `workspace` = `true` | | |

Without `-f`/`--file`, the CLI encodes that 12-field manifest as JSON and sends
it as `req.manifest` together with `req.name = <name>`.

`--inproc` sets the RPC flag to `"inproc"` (taking precedence over `--json`,
which is then ignored for this request). The daemon only checks that the
request flag is `"inproc"` and that it was started with `--allow-trusted`;
nothing about `inproc` is persisted and no separate execution path exists.

### 2.7 `actor send`

`kind = --kind` value if present with a value, else `-k` value, else `message`;
`payload = --payload` value else `""`. Payload is opaque text (normally JSON).

### 2.8 `workers`, `metrics`, `doctor`, `ping`

- `hemera workers list`: any `workers ...` invocation sends `workers.list`; the subcommand is not validated.
- `metrics`, `doctor`, `ping`: no arguments parsed (extra tokens ignored).

---

## 3. Daemon (`hemerad`)

`hemera daemon [--allow-trusted]` runs in the foreground (`daemon_main`).

### 3.1 Startup sequence

1. **Prepare root** — `store_ensure_root(root)` creates `<root>/actors` and `<root>/meta`. Failure → stderr `hemerad: cannot prepare data root <root>`, exit 1.
2. **Acquire data-root lock** — non-blocking exclusive lock on `<root>/hemerad.lock` (`std.sys.Fs.try_lock_path(lock_path, .Exclusive)`).
   - Open/lock error → stderr `hemerad: cannot open data root lock`, exit 1.
   - Lock already held → stderr `hemerad: another daemon already holds <root>/hemerad.lock`, exit 1. The existing socket is **not** touched.
   - The lock file is left in place on exit; the OS lock is released on process exit (and explicitly on the listen-failure path). Observed on disk: `try_lock_path` materialises the backing file as `<root>/.hemerad.lock.lock`.
3. **Recover actors** — `recover_actors(root)` (§6.6). Errors are swallowed (`recovered = 0`).
4. **Remove stale socket** — if `<root>/hemerad.sock` exists it is removed (errors ignored).
5. **Listen** — `unix_listen(sock, 64)`. Failure → stderr `hemerad: cannot listen on <sock> (errno <N>)`, release lock, exit 1.
6. **Log** one line to **stderr**:
   `hemerad: listening root=<root> recovered=<N> socket=<sock>`
7. **Accept loop** — `accept` (on error: continue) → `handle_conn` → close connection → repeat. A dead-code branch (`root.len() > 1_000_000_000`) would exit 0, but is unreachable.

### 3.2 Connection model

- **Single-threaded, strictly sequential.** One connection is handled to completion before the next `accept`. No threads, no worker pool, no async.
- **One request per connection**: read one newline-terminated line → decode → dispatch → write one JSON line → close.
- **No read timeout on the client connection.** A client that connects and never sends `\n` blocks the whole daemon. While a `actor.run`/`resume` executes a process adapter, every other RPC waits (up to 15 s per protocol line read, §7.4).
- **Request limit** (`read_conn_line`): accumulated bytes may not exceed 4,194,304 (4 MiB); checked after each `read` of up to 4096 bytes when no newline was seen. Anything after the first newline in a read chunk is discarded.
- **No signal handling**: `SIGTERM`/`SIGINT` use default disposition (process dies; no graceful quiesce, no socket unlink; the next daemon start removes the stale socket). No `SIGCHLD` handling (children are closed synchronously in the run).
- **No TLS, no authentication, no peer-credential checks.** Protection is whatever the filesystem permissions of the data root and socket provide (the daemon does not `chmod` or `chown` anything).
- **No runtime/concurrency limits** (no cgroups, no memory budget, no admission control).

### 3.3 Per-connection error handling (`handle_conn`)

| Condition | RPC response |
|---|---|
| Socket read error | `id 0`, `E_BAD_REQUEST`, message `socket read failed` |
| Line exceeds 4 MiB | `id 0`, `E_BAD_REQUEST`, message `request too large` |
| Line is not valid UTF-8 | `id 0`, `E_BAD_REQUEST`, message `request is not UTF-8` |
| Empty line / EOF with no bytes / invalid JSON / wrong JSON types | `id 0`, `E_BAD_REQUEST`, message `request is not valid JSON for the Hemera RPC schema` |
| Valid request | dispatched; response echoes `req.id` |

Response-write failures are ignored (the connection is closed anyway).

Before dispatch, every `actor.*` method **except `actor.create` and
`actor.list`** validates `req.name` with `valid_name`; an invalid name returns
`E_NAME` with message `invalid actor name` (the shorter message, not the
create message). This happens even before the method is identified, so e.g.
`actor.inspect` with `../x` gives `E_NAME`, not `E_NOT_FOUND`.

---

## 4. RPC wire protocol

### 4.1 Transport and framing

- Unix domain stream socket at `<root>/hemerad.sock`.
- One request per connection. Request: one UTF-8 JSON object, compact, followed
  by `\n`. Response: one UTF-8 JSON object, compact, followed by `\n`.
- Not JSON-RPC 2.0: no `jsonrpc` member, no batch, no notifications, no
  server push, no version negotiation, no idempotency keys.
- All seven request fields and all five response fields are always emitted;
  missing fields in an incoming request decode to their defaults, unknown
  fields are ignored.

### 4.2 `RpcRequest`

Key order as serialized: `id, method, name, manifest, kind, payload, flag`.

| Field | Type | Default | Used by |
|---|---|---|---|
| `id` | u64 | `0` | Echoed in the response; not validated for uniqueness |
| `method` | string | `""` | Method name (§4.5) |
| `name` | string | `""` | Actor name for `actor.create` (and name cross-check), `actor.inspect`, `actor.send`, `actor.run`, `actor.resume`, `actor.suspend`, `actor.delete` |
| `manifest` | string | `""` | `actor.create`: JSON text of a `Manifest`. Empty string → all manifest defaults |
| `kind` | string | `""` | `actor.send` event kind |
| `payload` | string | `""` | `actor.send` event payload (opaque text) |
| `flag` | string | `""` | `"json"` selects JSON/text output where supported; `"inproc"` is the trust gate on `actor.create`; other values ignored |

### 4.3 `RpcResponse`

Key order: `id, ok, error, message, result`.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `id` | u64 | `0` | `req.id`; `0` for `E_BAD_REQUEST` |
| `ok` | bool | `false` | `true` on success |
| `error` | string | `""` | Error code on failure (`""` on success) |
| `message` | string | `""` | Human-readable message (`""` on success) |
| `result` | string | `""` | Always a **string**: plain text or embedded JSON text (`""` on failure) |

There is no `hint` field and no structured error payload.

Example (raw socket exchange):

```json
{"id":1,"method":"ping","name":"","manifest":"","kind":"","payload":"","flag":""}
{"id":1,"ok":true,"error":"","message":"","result":"pong"}
```

### 4.4 Client-side failures (`client.blood`)

The CLI (`client_call`) connects with `connect_wait`: up to 150 attempts spaced
20 ms (~3 s) to tolerate daemon startup. Failures never become RPC error
codes; the CLI prints `error: <message>` on stderr and exits 1.

| Condition | Message |
|---|---|
| Connect failed after 150 tries | ``cannot connect to hemerad at <sock> - is `hemera daemon --root <root>` running?`` |
| Write failed | `write to hemerad failed` |
| Connection closed / EOF with no bytes | `hemerad closed the connection without responding` |
| Response is not UTF-8 | `hemerad response is not UTF-8` |
| Response is not valid `RpcResponse` JSON | `hemerad sent a malformed response` |

The client reads until the first `\n` or EOF, with a hard cap of 67,108,864
bytes (64 MiB) on the accumulated response. The connection is closed after
one response; a response larger than the cap is truncated and then fails to
decode (`hemerad sent a malformed response`).

### 4.5 Methods

`want_json` below means `req.flag == "json"`. `actor.delete` and `ping` never
check the flag. Request-flag values other than `"json"` (except `"inproc"` on
`actor.create`) have no effect.

| Method | Inputs | Success `result` (text) | `result` with `flag == "json"` | Possible error codes |
|---|---|---|---|---|
| `ping` | — | `pong` | `pong` (flag ignored) | — |
| `actor.create` | `name`, `manifest`, `flag` | `created actor <name> (id <id>, status <status>)\n` | `ActorView` JSON | `E_MANIFEST`, `E_NAME`, `E_ADAPTER`, `E_TRUSTED`, `E_EXISTS`, `E_IO` |
| `actor.list` | `flag` | `no actors registered` or header + rows (below) | array of `ActorView` | `E_IO` |
| `actor.inspect` | `name`, `flag` | 15 `key: value` lines (below) | `ActorView` JSON | `E_NAME`, `E_NOT_FOUND`, `E_IO` |
| `actor.send` | `name`, `kind`, `payload`, `flag` | `queued event seq=<seq> kind=<kind>` | `ActorEvent` JSON | `E_NAME`, `E_NOT_FOUND`, `E_IO` |
| `actor.run` | `name`, `flag` | run result text (below) | `RunResult` JSON | `E_NAME`, `E_NOT_FOUND`, `E_IO`, `E_ADAPTER` |
| `actor.resume` | `name`, `flag` | identical to `actor.run` | identical | same |
| `actor.suspend` | `name`, `flag` | `actor <name> is SUSPENDED (pending_events=<p>, compute=0)` | `{"name":"<name>","status":"SUSPENDED","pending_events":<p>}` (literal text) | `E_NAME`, `E_NOT_FOUND`, `E_IO` |
| `actor.delete` | `name` | `deleted <name>` | text (flag ignored) | `E_NAME`, `E_NOT_FOUND`, `E_IO` |
| `workers.list` | `flag` | workers text (below) | `{"registered_actors":<n>,"active_cells":[...]}` (literal text) | — (load errors are skipped) |
| `metrics` | `flag` | Prometheus text (§12.1) | `MetricsCounts` JSON | `E_IO` |
| `doctor` | `flag` | doctor text (§12.3) | `{"ok":true,"root":"<root>"}` (literal text) | `E_IO` |
| anything else | — | — | — | `E_UNKNOWN_METHOD`, message `unknown method: <method>` |

#### `actor.create` checks, in order

1. Decode `req.manifest` (only when non-empty) as `Manifest`. Decode failure → `E_MANIFEST` `manifest is not valid JSON for the Hemera schema`. Partial manifests decode with defaults; unknown keys are ignored.
2. If `manifest.name == ""` → `m.name = req.name`.
3. If `req.name != ""` and `m.name != req.name` → `E_MANIFEST` `manifest name does not match the actor name argument`.
4. `valid_name(m.name)` false → `E_NAME` `invalid actor name (use 1-64 chars of A-Z a-z 0-9 _ - .)`.
5. Adapter must be `builtin:notes`, `builtin:counter`, `builtin:echo`, or (`adapter == "process"` and `command != ""`). Otherwise → `E_ADAPTER` `adapter must be builtin:notes, builtin:counter, builtin:echo, or process with a command`.
6. If `req.flag == "inproc"` and daemon lacks `--allow-trusted` → `E_TRUSTED` `in-process actors require the daemon flag --allow-trusted`.
7. `store_create_actor`: ensure root dirs; if `<root>/actors/<name>/meta.json` exists → `E_EXISTS` `actor already exists`; if `fidelity_require` not in {`logical`, `workspace`, `process`, `memory`} → `E_MANIFEST` `fidelity_require must be logical|workspace|process|memory`; build meta (id `act-<now_ns>-<manifest.schema>`, status `SUSPENDED`, generation 1, next_seq 1, last_processed_seq 0, state `""`, state_version 1, suspended_count 1); `mkdir -p <root>/actors/<name>/workspace`; save `meta.json` atomically. IO failure → `E_IO` `could not persist actor metadata`; encode failure → `E_IO` `could not encode actor metadata`.
8. Response: `ActorView` when `req.flag == "json"`, otherwise the text line ending in `\n`. If building the `ActorView` fails after creation, the fallback text is `created <name>` (no id/status, no newline).

Other `actor.create` behavior:

- Empty `req.manifest` and `req.name = "x"` creates a `builtin:notes` actor with all defaults.
- Manifest name valid without `req.name` is accepted (raw RPC only; the CLI always sends both).
- `req.flag == "inproc"` supersedes `"json"` because the daemon compares `flag == "json"`.
- `--inproc` / flag `"inproc"` only satisfies the gate; it is not stored in `meta.json` or the manifest. Built-in adapters always execute in the daemon process regardless.

#### `actor.list`

- Names come from `store_list_actor_names`: every **directory** directly under
  `<root>/actors/` (filesystem order, not sorted). Directories whose
  `meta.json` or `mailbox.json` cannot be loaded as a valid view are skipped
  silently. A directory without `meta.json` (interrupted create) is counted by
  `workers.list` but skipped here.
- Empty: text `no actors registered`.
- Non-empty text (exact, with trailing newline):

```text
NAME	ADAPTER	STATUS	GEN	PENDING	EVENTS	BYTES
<name>	<adapter>	<status>	<generation>	<pending_events>	<events_processed>	<state_bytes>
```

  Columns are separated by literal TAB; `BYTES` is `state_bytes`
  (`meta.state.len()`). `PENDING` counts mailbox events with
  `seq > last_processed_seq`.

#### `actor.inspect`

- Load failure: `std.sys.IoError` → `E_NOT_FOUND` `actor not found: <name>`; any other decode/parse error → `E_IO` `could not read actor metadata`. View failure (e.g. corrupt mailbox) → `E_IO` `could not read actor state`.
- Text result: exactly these 15 lines in this order (see §5.4 for field meanings). The raw `state` string is **not** shown; read `<root>/actors/<name>/meta.json` (or `workspace/notes.json` for notes).

```text
name: <name>
id: <id>
adapter: <adapter>
status: <status>
generation: <generation>
pending_events: <pending>
events_processed: <events_processed>
fidelity_required: <fidelity_require>
fidelity_actual: <logical if require == logical, else workspace>
degraded_count: <degraded_count>
state_bytes: <state.len()>
last_wake_us: <last_wake_us>
last_checkpoint_us: <last_checkpoint_us>
last_error: <last_error>
last_reply: <last_reply>
```

#### `actor.send`

1. Load meta; any failure → `E_NOT_FOUND` `actor not found: <name>`.
2. Load mailbox; failure → `E_IO` `could not read mailbox`.
3. `seq = meta.next_seq`; `meta.next_seq += 1`; `meta.updated_ns = now_ns()`; save meta atomically; failure → `E_IO` `could not persist actor record`.
4. Append `ActorEvent { id: seq, seq: seq, kind: req.kind, payload: req.payload, created_ns: now_ns() }` to the in-memory array; save mailbox atomically; failure → `E_IO` `could not persist mailbox` (the meta save is **not** rolled back: the sequence number stays consumed).
5. `result`: text `queued event seq=<seq> kind=<kind>`, or with `"json"` the `ActorEvent` JSON. Does not wake or run anything.

#### `actor.run` / `actor.resume`

Identical code path (`run_actor`, §7). Not found check: `store_actor_exists`
(`meta.json` exists) false or error → `E_NOT_FOUND` `actor not found: <name>`.
Storage exceptions from `run_actor` map to `E_IO`:

| Exception | Message |
|---|---|
| `IoError` | `storage error while running actor` |
| `Malformed` | `malformed state or mailbox data` |
| `json.Bad` | `corrupt JSON in actor state or mailbox` |

If `run_actor` returns `status == "ERROR"` → `E_ADAPTER` with `message = res.error`,
`result = ""` (the `RunResult` is **not** returned; actor-side state is already
persisted as described in §7). Otherwise text/JSON result as below.

Text result (trailing newline in result):

```text
actor: <name>
processed: <processed>
generation: <generation>
status: <status>
wake_us: <wake_us>
checkpoint_us: <checkpoint_us>
state_bytes: <processed_bytes>
reply: <reply>
```

(`state_bytes:` prints `RunResult.processed_bytes`.)

#### `actor.suspend`

Load failure (any) → `E_NOT_FOUND` `actor not found: <name>`. If
`status != "SUSPENDED"`: set `status = "SUSPENDED"`, `updated_ns = now_ns()`,
save meta (failure → `E_IO` `could not persist actor record`). If already
`SUSPENDED`, no write happens. `pending_events` is recomputed (a read error
there is swallowed as `0`). Does not touch mailbox, generation, error fields or
`last_wake_us`. Text: `actor <name> is SUSPENDED (pending_events=<p>, compute=0)`.

#### `actor.delete`

`meta.json` missing → `E_NOT_FOUND` `actor not found: <name>`. Otherwise
`remove_tree(<root>/actors/<name>)` (meta, mailbox, workspace); failure →
`E_IO` `could not delete actor`. Result `deleted <name>` regardless of
`--json`. No tombstone, no GC, no pending-event check.

#### `workers.list`

See §12.2.

#### `metrics`

See §12.1. `MetricsCounts` errors (any actor's meta fails to load/parse) →
`E_IO` `could not compute metrics`.

#### `doctor`

See §12.3. Failure → `E_IO` `doctor failed`.

### 4.6 Error codes

These nine codes are the only ones emitted. Every RPC error has `ok=false`,
`error=<code>`, `message=<text>`, `result=""`.

| Code | Emitted by | Messages observed in source |
|---|---|---|
| `E_MANIFEST` | `actor.create` | `manifest is not valid JSON for the Hemera schema`; `manifest name does not match the actor name argument`; `fidelity_require must be logical\|workspace\|process\|memory`; `invalid actor name` (unreachable via `dispatch`, guarded earlier) |
| `E_NAME` | pre-dispatch name check; `actor.create` | `invalid actor name`; `invalid actor name (use 1-64 chars of A-Z a-z 0-9 _ - .)` |
| `E_ADAPTER` | `actor.create`; `actor.run`/`resume` (any `RunResult.status == "ERROR"`, i.e. fidelity refusal or process-adapter failure) | `adapter must be builtin:notes, builtin:counter, builtin:echo, or process with a command`; plus the exact error strings in §7.5/§7.2 |
| `E_TRUSTED` | `actor.create` with `flag == "inproc"` on a daemon without `--allow-trusted` | `in-process actors require the daemon flag --allow-trusted` |
| `E_EXISTS` | `actor.create` | `actor already exists` |
| `E_NOT_FOUND` | `actor.inspect` (IoError only), `actor.send`, `actor.run`/`resume`, `actor.suspend`, `actor.delete` | `actor not found: <name>` |
| `E_IO` | all storage/parse paths | `could not persist actor metadata`, `could not encode actor metadata`, `cannot list actors`, `could not read actor metadata`, `could not read actor state`, `could not read mailbox`, `could not persist actor record`, `could not persist mailbox`, `storage error while running actor`, `malformed state or mailbox data`, `corrupt JSON in actor state or mailbox`, `could not delete actor`, `could not compute metrics`, `doctor failed` |
| `E_BAD_REQUEST` | `handle_conn` | `socket read failed`, `request too large`, `request is not UTF-8`, `request is not valid JSON for the Hemera RPC schema` |
| `E_UNKNOWN_METHOD` | `dispatch` fallback | `unknown method: <method>` |

Not implemented: `E_LOCKED`, `E_PROTOCOL_VERSION`, `E_HINT`, `E_TIMEOUT`,
`E_NOT_INITIALIZED`, `E_DEGRADED`, any DLQ/lease/fencing codes. A second
daemon fails at the process level with stderr output and exit 1, not with an
RPC code.

### 4.7 What `--json` changes (summary)

| Command / method | Without `--json` | With `--json` |
|---|---|---|
| `actor.create` | text line ending `\n` | `ActorView` (`--inproc` overrides back to text) |
| `actor.list` | `no actors registered` / TSV table | `[]` / array of `ActorView` |
| `actor.inspect` | 15 text lines | `ActorView` |
| `actor.send` | text | `ActorEvent` |
| `actor.run`, `actor.resume` | text block | `RunResult` (also when zero pending) |
| `actor.suspend` | text | literal JSON object |
| `actor.delete` | `deleted <name>` | same (ignored) |
| `workers list` | text | literal JSON object |
| `metrics` | Prometheus text | `MetricsCounts` |
| `doctor` | text | `{"ok":true,"root":"<root>"}` |
| `ping` | `pong` | `pong` (ignored) |
| `init`, `version`, `help`, `daemon`, `__adapter` | unaffected | unaffected |

---

## 5. Data model and JSON shapes

All structs derive `std.Json`: encoding is compact JSON containing **every**
field in declaration order (defaults included).

### 5.1 `Manifest` (input only, `req.manifest` or file)

| Field | Type | Default | Used by the implementation |
|---|---|---|---|
| `schema` | u64 | `1` | Only used as the salt in the actor id `act-<created_ns>-<schema>`. Not copied to `meta.schema` (always 1), not validated |
| `name` | string | `""` | Actor identity; filled from `req.name` if empty; must equal `req.name` when both are non-empty |
| `adapter` | string | `"builtin:notes"` | `builtin:notes`, `builtin:counter`, `builtin:echo`, or `process` (requires non-empty `command`). Stored in `meta.adapter`; selects the built-in in-process handler or the process path |
| `command` | string | `""` | For `adapter == "process"`: non-empty at create; at run split on single spaces (no shell, no quoting), tokens passed to `hemesandbox` after `--` (or `exec`-style direct spawn only when unsandboxed is allowed). Stored in `meta.command`. Ignored for built-ins |
| `fidelity_require` | string | `"workspace"` | Validated in {`logical`, `workspace`, `process`, `memory`} at create. Reported as `fidelity_required`. Actual fidelity = `logical` iff require is `logical`, else `workspace`. At run: `process`/`memory` trigger the degradation gate (§7.2) |
| `fidelity_prefer` | string | `"workspace"` | Stored only (`meta.fidelity_prefer`); never read |
| `fallback` | string | `"workspace"` | Read only when `fidelity_require` is `process` or `memory`: must be `logical` or `workspace` to permit degradation. Does **not** change the code path or the reported `fidelity_actual`. Stored in `meta.fallback` |
| `on_degrade` | string | `"notify"` | Read only when `fidelity_require` is `process` or `memory`: `"fail"` refuses the run (E_ADAPTER); every other value (including `notify`, `silent`, typos) allows it and increments `degraded_count` |
| `idle_timeout_s` | u64 | `0` | Stored only (`meta`, `ActorView`); no idle suspension exists |
| `memory_mb` | u64 | `256` | Process path only: `hemesandbox --memory-mb <N>` → `RLIMIT_AS` MiB (0 = unset). Ignored for built-ins |
| `pids_max` | u64 | `64` | Process path only: `hemesandbox --pids-max <N>` → `RLIMIT_NPROC` (0 = hemesandbox default 64). Ignored for built-ins |
| `workspace` | bool | `true` | Stored in `meta.workspace`, echoed in `ActorView.workspace`. The workspace directory is created at actor create for every actor regardless of this value; there is no capture/restore |

Unknown manifest keys are ignored. Wrong types or malformed JSON fail decoding
→ `E_MANIFEST`. The three shipped examples (`hemera/examples/*.manifest.json`)
use all twelve keys in this order; `notes` and `counter` use
`builtin:notes`/`builtin:counter`, `python-kv` uses `process` with
`python3 /mnt/c/Users/pator/Desktop/HEMERA/hemera/adapters/python_adapter.py`.

### 5.2 Actor name rules (`valid_name`)

1–64 **bytes**; first byte in `[A-Za-z0-9_]`; remaining bytes in
`[A-Za-z0-9._-]`. No `/`, `\`, spaces, `..` prefix, or non-ASCII. Enforced at
`actor.create` and (with a shorter message) on every other actor-scoped RPC.

### 5.3 `ActorMeta` — exact content of `<root>/actors/<name>/meta.json`

Key order as serialized:
`schema, id, name, adapter, command, fidelity_require, fidelity_prefer,
fallback, on_degrade, idle_timeout_s, memory_mb, pids_max, workspace, status,
generation, next_seq, last_processed_seq, state, state_version,
degraded_count, last_error, created_ns, updated_ns, last_checkpoint_us,
last_wake_us, events_processed, wake_count, suspended_count, state_bytes,
workspace_bytes, last_reply`.

| Field | Struct default | Set / changed by |
|---|---|---|
| `schema` | `1` | Always 1 |
| `id` | `""` | At create: `act-<now_ns>-<manifest.schema>` |
| `name` | `""` | At create |
| `adapter` | `""` | At create from manifest |
| `command` | `""` | At create from manifest |
| `fidelity_require` | `"logical"` | At create from manifest |
| `fidelity_prefer` | `"logical"` | At create from manifest |
| `fallback` | `""` | At create from manifest |
| `on_degrade` | `"notify"` | At create from manifest |
| `idle_timeout_s` | `0` | At create from manifest |
| `memory_mb` | `256` | At create from manifest |
| `pids_max` | `64` | At create from manifest |
| `workspace` | `true` | At create from manifest |
| `status` | `"CREATED"` | Create writes `SUSPENDED`. `RUNNING` while a run with pending events is in flight. `SUSPENDED` at finish, on run error, on recovery, on suspend. (`CREATED` and `FAILED` are never written by any code path) |
| `generation` | `0` | `1` at create. `+1` per applied event (built-in every event; process each non-error ack) and `+1` once in `finish_run` |
| `next_seq` | `1` | `+1` in `actor.send` before the event is saved |
| `last_processed_seq` | `0` | Built-in: `ev.seq` for every event. Process: `ev.seq` only for non-error acks. Never advanced for `ack.error` events |
| `state` | `""` | Adapter state string (F0); built-in `handle()` output; process `ack.state`, then `checkpoint.state` if non-empty |
| `state_version` | `1` | Set from `ack.state_version` / quiesce `state_version` only when `> 0`; built-ins always leave it |
| `degraded_count` | `0` | `+1` each run that passes the degradation gate (require `process`/`memory` and allowed to degrade) |
| `last_error` | `""` | Set by `ack.error`, `record_error`, recovery. Cleared (`""`) by each later successful process ack. Never cleared on success of a later run by itself |
| `created_ns` | `0` | `now_ns()` at create |
| `updated_ns` | `0` | `now_ns()` on every meta save |
| `last_checkpoint_us` | `0` | `checkpoint_us` from the last `finish_run` |
| `last_wake_us` | `0` | `wake_us` from the last `finish_run` |
| `events_processed` | `0` | `+1` per applied event (not for `ack.error`) |
| `wake_count` | `0` | `+1` when a run with pending events passes the fidelity gate and marks `RUNNING` |
| `suspended_count` | `0` | `1` at create; `+1` at every `finish_run`; `+1` on startup recovery |
| `state_bytes` | `0` | `state.len()` set in `finish_run` (not updated per event during a run) |
| `workspace_bytes` | `0` | Never updated (always 0) |
| `last_reply` | `""` | Built-in: every event's `reply`. Process: every non-error ack's `reply` |

`now_ns()` is `std.sys.Clock.now()` (u64 nanoseconds; observed values tracked
uptime rather than a Unix epoch — treat `*_ns` fields as opaque timestamps).

### 5.4 `ActorView` (result of `actor.create --json`, `actor.inspect`,
`actor.list --json`)

Key order: `name, id, adapter, status, generation, pending_events,
events_processed, wake_count, fidelity_required, fidelity_actual,
degraded_count, last_error, last_reply, state_bytes, workspace,
idle_timeout_s, last_checkpoint_us, last_wake_us, created_ns, updated_ns`.

| Field | Source |
|---|---|
| `name`, `id`, `adapter`, `status`, `generation`, `events_processed`, `wake_count`, `degraded_count`, `last_error`, `last_reply`, `workspace`, `idle_timeout_s`, `last_checkpoint_us`, `last_wake_us`, `created_ns`, `updated_ns` | Same-named `ActorMeta` fields |
| `pending_events` | Mailbox events with `seq > meta.last_processed_seq` |
| `fidelity_required` | `meta.fidelity_require` |
| `fidelity_actual` | `"logical"` if `meta.fidelity_require == "logical"`, otherwise `"workspace"` (also for `process`/`memory` requirements) |
| `state_bytes` | `meta.state.len()` (computed live) |

Not present in `ActorView`: `state` (raw), `command`, `memory_mb`,
`pids_max`, `fallback`, `fidelity_prefer`, `on_degrade`, `next_seq`,
`last_processed_seq`, `suspended_count`, `state_version`, `workspace_bytes`.

### 5.5 `ActorEvent` (mailbox element; `actor.send --json` result)

Key order: `id, seq, kind, payload, created_ns`. `id` and `seq` are both the
per-actor sequence number (`next_seq` at send time). `created_ns` is `now_ns()`
taken after the meta save.

### 5.6 `RunResult` (`actor.run`/`resume --json` result)

Key order: `name, processed, generation, status, wake_us, checkpoint_us,
processed_bytes, error, reply`.

| Field | Meaning |
|---|---|
| `name` | Actor name |
| `processed` | Number of pending events attempted in this run (built-in: every pending event; process: every delivered event including `ack.error` ones) |
| `generation` | `meta.generation` after the run (or unchanged on zero pending / error) |
| `status` | `SUSPENDED` on success; the current `meta.status` on zero pending; `ERROR` internally on failure (converted to `E_ADAPTER`, never returned) |
| `wake_us` | `(after first event commit - t_wake0) / 1000`; `0` when zero pending; for process includes spawn/handshake |
| `checkpoint_us` | Duration of the finish-run commit pair; `0` when zero pending |
| `processed_bytes` | `meta.state_bytes` after finish (state string length in bytes) |
| `error` | Always `""` in returned results |
| `reply` | `meta.last_reply`; **`""` when zero pending** even if `last_reply` is set |

### 5.7 `MetricsCounts` (`metrics --json` result)

Key order: `actors, suspended, failed, events_processed, checkpoints,
degraded_resumes, state_bytes, idle_compute_millis`.

| Field | Computation |
|---|---|
| `actors` | Actor directories whose meta loaded during iteration |
| `suspended` | Count with `status == "SUSPENDED"` or `status == "CREATED"` |
| `failed` | Count with `status == "FAILED"` (always 0; no code writes `FAILED`) |
| `events_processed` | Sum of `meta.events_processed` |
| `checkpoints` | Sum of `meta.generation - 1` for actors with `generation > 1` |
| `degraded_resumes` | Sum of `meta.degraded_count` |
| `state_bytes` | Sum of `meta.state.len()` |
| `idle_compute_millis` | Always 0 (never incremented) |

---

## 6. Storage layout and commit protocol

### 6.1 On-disk layout

```text
<root>/
├── hemerad.sock                    # UDS listener (created by daemon; stale one removed at start)
├── .hemerad.lock.lock              # backing file of the exclusive lock on <root>/hemerad.lock (persists)
├── meta/
│   └── node.json                   # {"schema":1,"version":"0.1.0"} written by `hemera init`
└── actors/
    └── <name>/
        ├── meta.json               # ActorMeta (single commit point; atomic replace)
        ├── mailbox.json            # JSON array of ActorEvent; missing or blank file = empty
        └── workspace/              # created at actor create (always); process adapters run with cwd here
            └── notes.json          # builtin:notes only: canonical state, rewritten per event before meta commit
```

There is no SQLite database, no object/blob store, no `tmp/`, `cells/`,
`logs/`, `run/`, `node.key`, `hemerad.pid`, audit journal, or generation
history. `hemera daemon` creates `<root>/actors` and `<root>/meta` if missing
but does not write `node.json` (only `init` does).

### 6.2 Files and encoding

- `meta/node.json`: literal `{"schema":1,"version":"0.1.0"}` (no trailing newline), written atomically by `init`.
- `meta.json`: compact JSON encoding of `ActorMeta` (§5.3).
- `mailbox.json`: compact JSON array of `ActorEvent`. Missing file, or text that is blank/whitespace, loads as `[]`. Written as `[]` (two bytes) when emptied.
- `notes.json`: compact JSON `{"notes":[...]}` (same bytes as the F0 `state` string).
- Writes use `std.sys.Fs.write_atomic`, documented in `store.blood` as atomic replace with fsync (write temp → fsync → rename). `meta.json` is the single commit point for actor state: `state`, `generation`, counters, `last_error` and `last_processed_seq` move together in one atomic replace of that file.
- `remove_tree` (delete) removes the whole actor directory.

### 6.3 Operation write ordering

| Operation | Order of durable writes |
|---|---|
| `actor.create` | `mkdir -p actors/<name>/workspace` → save `meta.json` |
| `actor.send` | save `meta.json` (`next_seq+1`, `updated_ns`) → save `mailbox.json` (append event) |
| `actor.run` (built-in, N pending) | save `meta.json` (`RUNNING`, `wake_count+1`) → for each event: write `workspace/notes.json` if the reply names a file → save `meta.json` (state, `last_reply`, `last_processed_seq`, `events_processed+1`, `generation+1`) → save `mailbox.json` (`[]`) → `finish_run`: save `meta.json` (`SUSPENDED`, `generation+1`, `suspended_count+1`, `state_bytes`, `last_wake_us`) → save `mailbox.json` (`[]`) → save `meta.json` (`last_checkpoint_us`, `updated_ns`) |
| `actor.run` (process, N pending) | save `meta.json` (`RUNNING`, `wake_count+1`) → for each event: save `meta.json` (non-error ack: state, reply, `last_processed_seq`, `events_processed+1`, `generation+1`, `last_error=""`; error ack: `last_error` only) → apply quiesce state in memory → `finish_run` (same finish sequence as built-in: meta save, mailbox save, meta save) |
| `actor.run` with zero pending | **no writes** |
| `actor.run` refused by fidelity gate | one save `meta.json` (`SUSPENDED`, `last_error`, `updated_ns`); status was never set to RUNNING |
| `actor.suspend` (not already SUSPENDED) | one save `meta.json` (`SUSPENDED`, `updated_ns`) |
| `actor.suspend` (already SUSPENDED) | no writes |
| `actor.delete` | `remove_tree(actors/<name>)` |
| daemon start recovery | one save `meta.json` per actor found `RUNNING` |

Total meta saves for a completed built-in run of N events: N + 3 (RUNNING, N
event commits, 2 in `finish_run`); mailbox saves: 2 (the pre-finish `[]` and
the one inside `finish_run`). Process runs: N + 3 when every ack is
non-error; `ack.error` acks still save meta (with `last_error`) but do not
advance generation/events.

### 6.4 Sequence allocation and pending definition

- `next_seq` starts at 1. Each `actor.send` uses the current `next_seq`,
  stores it in both `id` and `seq`, and increments `next_seq`.
- An event is **pending** iff `ev.seq > meta.last_processed_seq`.
- `pending_events` in views and `actor.suspend` counts pending events in the
  mailbox.
- Events with `seq <= last_processed_seq` are skipped by a run (dedupe) and
  dropped when the mailbox is next compacted (`[]` at the end of a completed
  run).

### 6.5 Crash windows (what is and is not atomic)

- **create before `meta.json` save:** leftover `actors/<name>/workspace`
  directory without `meta.json`. `actor.list`/`inspect` ignore it
  (`E_NOT_FOUND`), `actor.create` may reuse the name, `workers.list`
  `registered_actors` counts the directory, `metrics` counts only loadable
  metas.
- **send between meta save and mailbox save:** sequence number consumed with
  no event; `next_seq` has a gap; `E_IO` is returned but `next_seq` is not
  rolled back.
- **built-in event commit between `notes.json` write and `meta.json` save:**
  workspace file is ahead of committed state; the next event handled for the
  actor rewrites `notes.json` from `meta.state` before its commit. There is no
  atomic coupling between workspace files and `meta.json`.
- **after an event meta save, before mailbox compaction:** event is skipped on
  the next run (`seq <= last_processed_seq`); mailbox is compacted at the end
  of the next completed run.
- **after finish `meta.json` save #1, before #2:** `SUSPENDED`, generation,
  `state_bytes`, `last_wake_us` are committed; `last_checkpoint_us` remains
  the old value.
- **process run crash (daemon killed) while `RUNNING`:** meta may already
  contain committed acks; startup recovery flips `RUNNING → SUSPENDED` and
  sets `last_error = "recovered after unclean shutdown"`. The mailbox was not
  compacted, so events with `seq > last_processed_seq` remain pending (committed
  events are skipped, uncommitted ones are processed next run).

### 6.6 Startup recovery (`recover_actors`)

Run by the daemon after acquiring the lock, before listening:

- For each actor directory whose `meta.json` loads with `status == "RUNNING"`:
  set `status = "SUSPENDED"`, `last_error = "recovered after unclean shutdown"`,
  `suspended_count += 1`, `updated_ns = now_ns()`, save `meta.json`; increment
  the returned count (printed as `recovered=<N>`).
- Nothing else is recovered: no mailbox compaction, no generation change, no
  workspace reconciliation, no orphan-process killing beyond `hemesandbox`'s
  `PR_SET_PDEATHSIG` (which kills the sandbox chain when the daemon dies), no
  removal of stale temp files, no scan for corrupt JSON (an error aborts the
  loop and the daemon logs `recovered=0`).

---

## 7. Execution semantics

`run_actor(root, name)` in `runtime.blood`; used by both `actor.run` and
`actor.resume`.

### 7.1 Flow

1. Load `meta.json` and `mailbox.json` (parse errors propagate to `E_IO`, §4.5).
2. `pending = [ev for ev in mailbox if ev.seq > meta.last_processed_seq]`.
3. **If `pending` is empty:** return immediately, no writes, no status change,
   no adapter spawn:
   `RunResult { name, processed: 0, generation: meta.generation, status: meta.status, wake_us: 0, checkpoint_us: 0, processed_bytes: 0, error: "", reply: "" }`.
   (With `--json` this is still printed as a `RunResult`; `reply` is `""`.)
4. **Fidelity gate** (§7.2) — may call `record_error` and return `ERROR`.
5. Mark `RUNNING`: `status = "RUNNING"`, `wake_count += 1`, `updated_ns = now_ns()`, save `meta.json`.
6. Dispatch by adapter string: `starts_with("builtin:")` → in-process `run_builtin`; otherwise → `run_process`.
   (`actor.create` only admits `builtin:notes|counter|echo` and `process`, so
   the only non-builtin adapter string possible via the API is `process`.)
7. Adapter path ends in `finish_run` (success) or `record_error` (failure, §7.4/§7.6).

### 7.2 Fidelity gate (runs only when `pending` is non-empty)

```
req_f = meta.fidelity_require
if req_f in {"process", "memory"}:
    fb_ok = meta.fallback in {"logical", "workspace"}
    if meta.on_degrade == "fail" or not fb_ok:
        record_error("fidelity <req_f> unavailable: no F2/F3 backend registered; set on_degrade=notify and fallback=logical|workspace to allow degradation")
        -> RunResult.status "ERROR" -> RPC E_ADAPTER (exit 1)
    meta.degraded_count += 1        # persisted by the RUNNING save below
# req_f in {"logical", "workspace"}: no gate, no degradation counter
```

- `on_degrade == "silent"` (or any value other than `"fail"`) does not change
  behavior relative to `"notify"`.
- `fallback == "logical"` is accepted by the gate but does not select another
  execution path and does not change the reported `fidelity_actual`
  (`"workspace"` for any non-`logical` requirement).
- `fidelity_prefer` is never consulted.
- With `on_degrade = "fail"` the actor ends `SUSPENDED` (never left `RUNNING`),
  `wake_count` is not incremented, `generation` is unchanged, `last_error` is
  set, pending events stay queued, and each subsequent `run` repeats the same
  refusal.
- With `on_degrade = "fail"` and `workspace`/`logical` requirement the gate is
  not evaluated at all (the field only applies to `process`/`memory`).

Verified: `--fidelity memory --on-degrade notify --fallback workspace` runs and
shows `degraded_count: 1`, `fidelity_required: memory`, `fidelity_actual:
workspace`; the same with `--on-degrade fail` returns
`error [E_ADAPTER]: fidelity memory unavailable: no F2/F3 backend registered; ...`
and leaves `pending_events: 1`, `generation: 1`, `wake_count: 0`, `last_error` set.

### 7.3 Built-in path (`run_builtin`)

`t_wake0 = now_ns()` is taken after the `RUNNING` save. For each pending event
in mailbox order:

1. `reply = handle(meta.adapter, meta.state, ev.kind, ev.payload)` (§9). Never fails; error conditions are encoded in `reply`.
2. `meta.state = reply.state`; `meta.last_reply = reply.reply`.
3. If `reply.file_name != ""`: `mkdir -p workspace` and `write_atomic(workspace/<file_name>, reply.file_content)`. (`builtin:notes` sets `notes.json` on **every** event, including error replies; counter and echo never set a file.)
4. `last_processed_seq = ev.seq`; `events_processed += 1`; `generation += 1`; `updated_ns = now_ns()`.
5. Save `meta.json` — the per-event commit point.
6. `processed += 1`; after the first event `wake_us = (now_ns() - t_wake0) / 1000`.

After the loop: save `mailbox.json = []`, then `finish_run` (§7.6).

Built-in error replies (`{"error":"..."}`) are **normal replies**: the run
succeeds (rc 0), the event is counted in `processed`/`events_processed`, the
generation advances, `last_reply` holds the error JSON, and `state` is
unchanged (re-serialized canonically). There is no per-event error field.

Generation after a built-in run with N pending: `G_old + N + 1`. Example: a
new actor (generation 1) with two events ends at generation 4.

### 7.4 Process path (`run_process`)

Setup:

1. `tokens = command.split(" ")`, empty parts dropped. No shell, no quoting, no escaping. If `tokens` is empty (e.g. command is only spaces) → `record_error("process adapter has an empty command")`.
2. `mkdir -p <root>/actors/<name>/workspace`.
3. `sandbox = sandbox_binary()` (§7.7). If the returned path does not exist:
   - `HEMERA_ALLOW_UNSANDBOXED == "1"` → direct spawn of `tokens[0]` with `cwd = workspace`, args `tokens[1..]`, **no isolation**.
   - otherwise → `record_error("hemesandbox not found; refusing to run a process adapter unsandboxed (set HEMERA_ALLOW_UNSANDBOXED=1 only for development)")`.
4. Sandboxed spawn command (exact runtime invocation):
   `hemesandbox --workspace <ws> --memory-mb <meta.memory_mb> --pids-max <meta.pids_max> --seccomp basic -- <tokens...>`
   (`--seccomp basic` is always passed; `--no-sandbox` and `--cpu-secs` are never passed.)
5. Spawn with stdin/stdout piped and stderr set to `std.sys.Stream.Null` (the adapter's stderr is discarded, not inherited or captured); `t_wake0 = now_ns()` after spawn.

Protocol sequence (each `child_read_line` has a **15 s timeout per line**,
`ADAPTER_TIMEOUT_NS = 15_000_000_000`; total run time is not bounded):

| Step | Runtime writes | Runtime reads (≤ 15 s) | Acceptance | Failure messages |
|---|---|---|---|---|
| 1 Ready | — | one line → `AdapterAck` | `t == "ready"` | read error `adapter read failed`; EOF/timeout `adapter closed its pipe or timed out`; bad UTF-8 `adapter wrote invalid UTF-8`; bad JSON `adapter sent malformed ready line`; wrong `t` `adapter did not say ready` |
| 2 Restore | `{"t":"restore","state":"<meta.state>"}` | one line | `t == "restored"` | `adapter write failed during restore`; read errors as above; `adapter sent malformed restored line`; `adapter failed to restore` |
| 3 Deliver (per pending event, in order) | `{"t":"deliver","event":{"event_id":<ev.id>,"seq":<ev.seq>,"kind":"<k>","payload":"<p>"}}` | one line | `t == "ack"` and `event_id == ev.id` | `adapter write failed during deliver`; read errors; `adapter sent malformed ack`; `adapter ack mismatch` |
| 4 Quiesce | `{"t":"quiesce"}` | one line | `t == "checkpoint"` **or** `t == "ack"` | `adapter write failed during quiesce`; read errors; `adapter sent malformed checkpoint`; `adapter did not checkpoint on quiesce` |
| 5 Shutdown | `{"t":"shutdown"}`, then close stdin, then close child (wait) | — | exit status is not checked | errors ignored |

Per-event handling after step 3's ack is validated:

- **`ack.error == ""`** (success): `last_reply = ack.reply`; `state = ack.state`;
  if `ack.state_version > 0` → `state_version = ack.state_version`;
  `last_processed_seq = ev.seq`; `events_processed += 1`; `generation += 1`;
  `last_error = ""`; `updated_ns = now_ns()`; save `meta.json`.
- **`ack.error != ""`** (adapter-reported event error): `last_error = ack.error`;
  `updated_ns = now_ns()`; save `meta.json`. **Not** done: state/reply update,
  `last_processed_seq` advance, `events_processed`/`generation` increment.
- Either way `processed += 1`; after the first delivered event,
  `wake_us = (now_ns() - t_wake0) / 1000` (includes adapter spawn/handshake).
- A meta save failure → abort child → `record_error("could not persist actor record")`.
- **Consequence of `ack.error`:** the event is reported as processed in
  `RunResult.processed`, the run completes normally (`E_ADAPTER` is **not**
  returned; `error [E_ADAPTER]` only appears when the run itself aborts),
  `RunResult.reply` is the last successful reply (or the previous `last_reply`),
  and `finish_run` clears the mailbox. Therefore a completed run does **not**
  redeliver the errored event despite `last_processed_seq` not advancing and
  `pending_events` reading `events with seq > last_processed_seq` (0 after
  compaction). The errored event would only reappear as pending if the run
  aborts before `finish_run` (adapter failure on a later event, or daemon
  crash), because the mailbox is compacted only at the end.

After the quiesce line:

- If `cp.state != ""` → `meta.state = cp.state` (an empty checkpoint state
  leaves the last `ack.state`, or the restored state, in place).
- If `cp.state_version > 0` → `meta.state_version = cp.state_version`.
- Write `{"t":"shutdown"}`, close stdin, close the child (`child.close()`
  waits/reaps; nonzero exit status is ignored), then call `finish_run`.
- The checkpoint state is committed only by `finish_run`'s first meta save.

Failure handling (any failure in the table above, or mid-run save failure):

1. `abort_child(child)` → `child.abort()` (kills the child; `hemesandbox`'s
   `PDEATHSIG` chain tears down the sandbox).
2. `record_error(root, name, meta, message)`:
   `status = "SUSPENDED"`; `last_error = message`; `updated_ns = now_ns()`;
   save `meta.json`. Returns `RunResult { processed: 0, generation: current,
   status: "ERROR", wake_us: 0, checkpoint_us: 0, processed_bytes: 0,
   error: message }`.
3. Daemon converts `status == "ERROR"` to RPC `E_ADAPTER` with
   `message = error`, `result = ""`; CLI prints
   `error [E_ADAPTER]: <message>` and exits 1.

State after a failed process run: `SUSPENDED`; events committed before the
failure keep their per-event meta commits (state, `last_processed_seq`,
`events_processed`, `generation`); events from the failing point onward stay
in `mailbox.json` (`pending_events > 0`); `wake_count` stays incremented;
`generation` has no `finish_run` increment and `suspended_count` is unchanged.
Verified with an adapter that emits `ack.error` for both events: `processed:
2`, `generation: 2` (one finish increment only), `last_processed_seq: 0`,
`events_processed: 0`, `last_error: "boom on 2"`, mailbox `[]`, state and
`state_version` taken from the quiesce checkpoint. Verified with an adapter
that prints a non-JSON ready line: `E_ADAPTER adapter sent malformed ready
line`, `generation: 1`, `pending_events: 1`, `last_error` set,
`wake_count: 1`, `suspended_count: 1`, mailbox intact.

### 7.5 Process-adapter error strings (exact)

All become `E_ADAPTER` messages when returned through `actor.run`/`resume`.

| Source | String |
|---|---|
| Fidelity gate | `fidelity process unavailable: no F2/F3 backend registered; set on_degrade=notify and fallback=logical\|workspace to allow degradation` (or `fidelity memory unavailable: ...`) |
| Command split | `process adapter has an empty command` |
| Sandbox missing | `hemesandbox not found; refusing to run a process adapter unsandboxed (set HEMERA_ALLOW_UNSANDBOXED=1 only for development)` |
| `child_read_line` | `adapter read failed`, `adapter closed its pipe or timed out`, `adapter wrote invalid UTF-8` |
| Ready | `adapter sent malformed ready line`, `adapter did not say ready` |
| Restore | `adapter write failed during restore`, `adapter sent malformed restored line`, `adapter failed to restore` |
| Deliver | `adapter write failed during deliver`, `adapter sent malformed ack`, `adapter ack mismatch` |
| Persist | `could not persist actor record` |
| Quiesce | `adapter write failed during quiesce`, `adapter sent malformed checkpoint`, `adapter did not checkpoint on quiesce` |

### 7.6 `finish_run` and `record_error`

`finish_run(root, name, meta, processed, wake_us)`:

- If `processed > 0`:
  1. `t_cp0 = now_ns()`.
  2. `status = "SUSPENDED"`; `generation += 1`; `suspended_count += 1`; `state_bytes = state.len()`; `last_wake_us = wake_us`; `updated_ns = now_ns()`; save `meta.json`.
  3. Save `mailbox.json = []`.
  4. `checkpoint_us = (now_ns() - t_cp0) / 1000`; `last_checkpoint_us = checkpoint_us`; `updated_ns = now_ns()`; save `meta.json`.
- If `processed == 0`: no writes (not reachable from the current callers, because `finish_run` is only reached with at least one pending event; built-in always processes all pending, process increments `processed` for every delivered event).
- Returns `RunResult { name, processed, generation, status, wake_us, checkpoint_us, processed_bytes: meta.state_bytes, error: "", reply: meta.last_reply }`.

`record_error` is described in §7.2/§7.4: it leaves `generation`,
`events_processed`, `last_processed_seq`, mailbox and workspace untouched and
returns a `RunResult` with `status = "ERROR"` that the daemon converts to
`E_ADAPTER`.

### 7.7 Sandbox lookup (`sandbox_binary`)

Evaluated on each process run:

1. `$HEMERA_SANDBOX_BIN`, if set, non-empty, and the path exists.
2. `bin/hemesandbox` relative to the **daemon's current working directory**, if it exists.
3. Hard-coded absolute path `/mnt/c/Users/pator/Desktop/HEMERA/hemera/bin/hemesandbox` (exists in the build checkout; the fallback is a developer path, not relocatable).
4. Otherwise the path is reported as missing → unsandboxed spawn only when `HEMERA_ALLOW_UNSANDBOXED=1`, else refusal.

---

## 8. Fidelity model

| Level | Name | Implemented state | How |
|---|---|---|---|
| F0 | logical | Yes | `meta.state` string (inline in `meta.json`), committed atomically per event and at finish. Checkpoint state for process adapters arrives in `ack.state` and quiesce `checkpoint.state` |
| F1 | workspace | Partly — **plain persistent directory** | `<root>/actors/<name>/workspace` exists from create, is never cleared, and is the cwd passed to `hemesandbox --workspace`. There is **no** snapshot, capture, manifest, restore, hashing, or rollback; persistence is simply "the directory stays on disk". `workspace_bytes` is never computed. Built-in notes rewrites `notes.json` before each meta commit; any other files a process adapter writes are left untouched by the runtime |
| F2 | process | No backend | Requesting `fidelity_require = "process"` is accepted at create; at run it either degrades to the normal path (F0+F1 directory) with `degraded_count += 1`, or is refused depending on `fallback`/`on_degrade` (§7.2). Nothing captures or restores process memory |
| F3 | memory | No backend | Same as F2 for `fidelity_require = "memory"` |

Reported fidelity: `fidelity_actual = "logical"` iff `fidelity_require ==
"logical"`, otherwise `"workspace"`. It is not affected by `fallback`,
`fidelity_prefer`, `memory_mb`, or whether a workspace file exists.
`degraded_count` increments only for `process`/`memory` requirements whose
runs pass the gate. There is no operator-facing way to register a backend.

---

## 9. Built-in actors

Implemented in `actors.blood` as pure functions `handle(adapter, state_json,
event_kind, payload) -> ActorReply { state, reply, file_name, file_content }`.
They run **in-process inside the daemon** (`run_builtin`), never via
`hemesandbox`, regardless of `--allow-trusted` or `--inproc`.

Shared behavior:

- `state_json == ""` means fresh state. If the stored state is unreadable or
  the wrong shape, the handler silently falls back to fresh state (no error
  reply for the corrupt state itself).
- Malformed payloads and unknown kinds produce the reply string
  `{"error":"<fixed ASCII message>"}`; state is preserved (re-encoded
  canonically for that adapter) and the event still commits normally.
- `reply` is always a string (usually JSON text); `last_reply` stores it
  verbatim.

### 9.1 `builtin:notes`

State: `{"notes":["..."]}` (fresh `{"notes":[]}`). Every event returns
`file_name = "notes.json"`, `file_content = canonical state`, so
`workspace/notes.json` is rewritten on every event, including error replies.

| `kind` | Payload | Reply | State effect | Error cases |
|---|---|---|---|---|
| `add` | `{"text":"..."}` — `text` must be present and a string; extra fields ignored | `{"added":"<text>","count":N}` | Appends `<text>` (empty string allowed) | Missing/non-string `text`, non-object or invalid JSON payload → `{"error":"invalid payload"}`, state unchanged |
| `list` | ignored (may be `""`) | canonical state, e.g. `{"notes":["a","b"]}` | None | — |
| `clear` | ignored | `{"notes":[]}` | Resets to fresh state | — |
| `count` | ignored | `{"count":N}` | None | — |
| anything else | — | `{"error":"unknown event kind"}` | Unchanged (canonicalized) | — |

### 9.2 `builtin:counter`

State: `{"count":N}` (fresh `{"count":0}`, u64). Never reports a workspace file.

| `kind` | Payload | Reply | State effect | Error cases |
|---|---|---|---|---|
| `inc` | optional: `""`/whitespace, `{}`, or any object without `by` → `by = 1`; `{"by":K}` integer `0 ≤ K ≤ 1_000_000_000`; extra fields ignored | `{"count":N}` | `count += K` | `K > 1_000_000_000`, negative/non-integer/`null` `by`, non-object or invalid JSON payload → `{"error":"invalid payload"}`; `count > u64::MAX - K` → `{"error":"count overflow"}`; both leave state unchanged |
| `get` | ignored | `{"count":N}` | None | — |
| `reset` | ignored | `{"count":0}` | Resets to `{"count":0}` | — |
| anything else | — | `{"error":"unknown event kind"}` | Unchanged (canonicalized) | — |

### 9.3 `builtin:echo`

Stateless: `state` is always `""` after every event, no workspace file, the
payload is echoed verbatim in `reply` regardless of `kind` and previous state.
No error cases (any `kind` and any payload, including empty or non-JSON, is
echoed).

---

## 10. AAP v1 (Actor Adapter Protocol)

NDJSON variant implemented in `runtime.blood` (runtime side) and
`adapters/README.md` + `adapters/python_adapter.py` (reference process
adapter). The older length-prefixed sketch in `docs/06` §12.3 is not
implemented.

### 10.1 Transport

- stdin/stdout of the spawned adapter process; the runtime sets the child's
  stderr to `Stream.Null`, so adapter diagnostics on stderr are discarded.
- One compact UTF-8 JSON object per line, terminated by `\n`; stdout carries
  protocol lines only; the runtime reads line-by-line (accumulating up to a
  newline; there is no maximum line length on adapter output).
- The runtime writes one line per message (`write_line` writes JSON + `\n`).
- Events are delivered one at a time, in mailbox order, each awaiting one ack.

### 10.2 Runtime → adapter messages (exact shapes)

| `t` | JSON | Fields |
|---|---|---|
| `restore` | `{"t":"restore","state":"<previous state or empty>"}` | `state` = `meta.state` (F0 string; `""` for a fresh actor) |
| `deliver` | `{"t":"deliver","event":{"event_id":<id>,"seq":<seq>,"kind":"<kind>","payload":"<payload>"}}` | `event_id` = `ev.id`, `seq` = `ev.seq`, opaque strings `kind`, `payload` |
| `quiesce` | `{"t":"quiesce"}` | No fields |
| `shutdown` | `{"t":"shutdown"}` (written as a raw literal) | No fields; sent after quiesce is answered |

The runtime **never sends `hello`**.

### 10.3 Adapter → runtime messages

All four are decoded with the same `AdapterAck` struct:
`t=""`, `event_id=0`, `reply=""`, `state=""`, `state_version=1`, `error=""`
(all fields have defaults; missing fields take the default, unknown fields are
ignored).

| `t` | When | Fields the runtime reads | Notes |
|---|---|---|---|
| `ready` | First line after spawn, before any input | only `t` is checked (`== "ready"`); other fields ignored and not stored | Must arrive within 15 s |
| `restored` | Reply to `restore` | only `t` (`== "restored"`) | 15 s |
| `ack` | Reply to each `deliver` | `t == "ack"`; `event_id` must equal delivered `event_id`; `reply`, `state`, `state_version`, `error` | `state_version` applied only if `> 0`; `error != ""` means event error (§7.4) |
| `checkpoint` | Reply to `quiesce` | `t` must be `"checkpoint"` **or** `"ack"`; `state` (replaces meta state if non-empty); `state_version` (if `> 0`) | A bare ack is accepted as the checkpoint |

Anything else (malformed JSON, wrong `t`, mismatched `event_id`, EOF, read
error, 15 s timeout) aborts the run as described in §7.4. The runtime does
not validate `protocol`, `name`, or `state_version` in `ready`. There are no
`outbox`, `timers`, `effects`, `error` frames, `state_b64`, or `protocol`
fields in this variant.

### 10.4 Lifecycle

```text
runtime                              adapter
  spawn (via hemesandbox --workspace <ws> ...)
  read  <----------------------------  {"t":"ready","name":"...","state_version":1}
  write ---------------------------->  {"t":"restore","state":"<meta.state>"}
  read  <----------------------------  {"t":"restored"}
  repeat per pending event:
    write -------------------------->  {"t":"deliver","event":{event_id,seq,kind,payload}}
    read  <--------------------------  {"t":"ack","event_id":...,"reply":"...","state":"...","error":""}
  write ---------------------------->  {"t":"quiesce"}
  read  <----------------------------  {"t":"checkpoint","state":"...","state_version":1}
  write ---------------------------->  {"t":"shutdown"}
  close stdin; close child (wait)
```

Each read is bounded by the 15 s per-line timeout; each failed run aborts the
child. Adapters are spawned fresh for every run that has pending events
(including after a crash) and never reused.

### 10.5 Built-in adapter mode (`hemera __adapter [notes|counter|echo]`)

`hemera __adapter <kind>` runs `adapter_serve(kind)` in the CLI binary itself
(no daemon, no root). Missing kind defaults to `notes`; any other string is
accepted and yields an adapter named `builtin:<kind>` whose `deliver`
replies `{"error":"unknown adapter"}` (state unchanged).

- Decodes lines into `AdapterIn {t, state, event: Option<AdapterEvent>}`;
  emits `AdapterOut {t, event_id, reply, state, state_version, name, error}`
  with **all seven keys always present** (defaults filled).
- On start, emits `{"t":"ready","event_id":0,"reply":"","state":"","state_version":1,"name":"builtin:<kind>","error":""}`.
- Reads stdin in chunks of up to 4096 bytes; splits on `\n`; blank/whitespace-only lines are skipped; a read error/EOF exits the loop with code 0.
- `restore` → sets internal state to `msg.state`; emits `{"t":"restored",...,"state_version":1}`.
- `deliver` → uses `msg.event` or a default event; runs `handle("builtin:<kind>", state, ev.kind, ev.payload)`; updates state; if the reply has `file_name`, calls `write_atomic(file_name, file_content)` **relative to the adapter process's cwd** (errors ignored; `hemesandbox --workspace` sets cwd to the actor workspace, so a notes adapter writes `notes.json` there); emits `{"t":"ack","event_id":<ev.event_id>,"reply":"...","state":"...","state_version":1,...}`.
- `quiesce` → `{"t":"checkpoint",...,"state":"<state>","state_version":1,...}`.
- `shutdown` → breaks and exits 0. EOF → exits 0.
- Malformed JSON line → `{"t":"error",...,"error":"malformed message",...}` and continues.
- Unknown `t` → `{"t":"error",...,"error":"unknown message type",...}` and continues.
- Only valid line = JSON that decodes as `AdapterIn`; non-object or wrong types count as malformed. Extra fields ignored.
- Protocol-level `error` lines are not produced by `handle()`; handler errors are normal `ack` replies whose `reply` is `{"error":"..."}` and whose `error` field is `""`.

Example transcript (probe, notes with prior state `{"notes":["a"]}`):

```text
{"t":"ready","event_id":0,"reply":"","state":"","state_version":1,"name":"builtin:notes","error":""}
{"t":"restored","event_id":0,"reply":"","state":"","state_version":1,"name":"","error":""}
{"t":"ack","event_id":3,"reply":"{\"added\":\"b\",\"count\":2}","state":"{\"notes\":[\"a\",\"b\"]}","state_version":1,"name":"","error":""}
{"t":"ack","event_id":4,"reply":"{\"count\":2}","state":"{\"notes\":[\"a\",\"b\"]}","state_version":1,"name":"","error":""}
{"t":"error","event_id":0,"reply":"","state":"","state_version":1,"name":"","error":"unknown message type"}
{"t":"error","event_id":0,"reply":"","state":"","state_version":1,"name":"","error":"malformed message"}
{"t":"checkpoint","event_id":0,"reply":"","state":"{\"notes\":[\"a\",\"b\"]}","state_version":1,"name":"","error":""}
```

Using a built-in as a process adapter requires a manifest such as
`{"name":"n","adapter":"process","command":"/path/to/hemera __adapter notes"}`;
the normal built-in paths (`builtin:notes` etc.) never go through this mode.

### 10.6 Reference Python adapter (`adapters/python_adapter.py`, actor `python-kv`)

Python 3.8+ (tested 3.12), standard library only, no arguments. Emits `ready`
immediately on startup; then processes lines until `shutdown` or EOF, exit 0
(also exits 0 on `BrokenPipeError`/`KeyboardInterrupt`). Full reference:
`hemera/adapters/README.md`.

| Aspect | Behavior |
|---|---|
| State (F0, `state_version` 1) | `{"count":<non-negative int>,"kv":{<string>: <any JSON>}}`; fresh `{"count":0,"kv":{}}`; canonical text = compact JSON, keys sorted recursively, raw UTF-8 |
| Transport | NDJSON on stdin/stdout, UTF-8 pinned regardless of locale (`ensure_ascii=False`), flush per line, compact separators; diagnostics on stderr prefixed `python-kv:` |
| `ready` | `{"t":"ready","name":"python-kv","state_version":1}` sent before reading stdin |
| `hello` | Accepted and ignored, no reply. (The Hemera runtime never sends it; it exists for forward compatibility) |
| `restore` | `state` `""`/missing/`null` → fresh state. Validates JSON strictly (rejects NaN/Infinity, bool `count`, negative `count`, non-object `kv`). Invalid state → logs to stderr, falls back to fresh state, still replies `{"t":"restored"}` |
| `deliver` | Always emits exactly one `ack` (with `event_id` echoed; `null` if the event object is missing/non-object). Reply and canonical post-event state travel in `reply` and `state`; the ack has no `state_version` field (runtime default 1) |
| `quiesce` | `{"t":"checkpoint","state":"<canonical>","state_version":1}`; idempotent, does not mutate state |
| `shutdown` | Exits 0 immediately, no reply; EOF is also a clean exit 0 |
| Unknown `t` | Logged to stderr and ignored, no reply (forward compatible) |
| Malformed JSON / non-object line | Logged to stderr and ignored, no reply; never crashes |
| Blank lines | Skipped |

Event kinds (`payload` is normally JSON text; an already-decoded JSON value is
also accepted; `null`/missing/blank → absent):

| `kind` | Payload | Success reply | State effect | Errors (`reply` text) |
|---|---|---|---|---|
| `inc` | optional; absent/blank/`null`/`{}`/no `by` → `by = 1`; otherwise `by` must be a JSON integer `>= 0` (booleans, floats, strings, negatives rejected; no upper bound) | `{"count":N,"value":null}` | `count += by` | `{"error":"invalid payload"}` |
| `put` | `{"key":"<string>","value":<any JSON value>}`; `value` member must be present (`null` allowed); extra members ignored | `{"count":N,"value":<stored value>}` | `kv[key] = value` (insert/overwrite) | `{"error":"invalid payload"}` |
| `get` | `{"key":"<string>"}`; extra members ignored | `{"count":N,"value":<stored value or null>}` | None; never creates a key | `{"error":"invalid payload"}` |
| other non-empty string kind | — | — | None | `{"error":"unknown event kind"}` (checked **before** payload validation) |

Event-level errors: missing/non-object `event`, or missing/non-string/empty
`kind` → `reply = {"error":"invalid payload"}`. Error replies keep the
canonical unchanged state and are still ordinary acks (`error` field absent).
The adapter never emits `{"t":"error"}` frames. It does not read the
workspace; F1 is entirely the runtime's concern. Example manifest:
`examples/python_kv.manifest.json` (absolute command path for this checkout;
adjust if relocated; the command is split on spaces, so the paths must not
contain spaces).

---

## 11. `hemesandbox`

Standalone Linux C launcher (`hemera/c/`, built by `scripts/build.sh` with
`blood-cc`). Full guarantees and limits: `hemera/c/README.md` (summarized
below). Tested as non-root on WSL2, Linux 6.6, x86_64. Requires unprivileged
user namespaces; needs only libc.

### 11.1 CLI

```text
hemesandbox [--workspace DIR] [--no-sandbox] [--max-as-mb N | --memory-mb N]
            [--max-pids N | --pids-max N] [--cpu-secs N]
            [--seccomp none|basic] [--] PROGRAM [ARGS...]
```

| Option | Meaning | Default |
|---|---|---|
| `--workspace DIR` | `chdir(DIR)` before exec; parent checks DIR exists and is a directory (else exit 125). **Not** a filesystem jail | inherit cwd |
| `--no-sandbox` | Debug: skip namespaces, capability drop, seccomp; apply rlimits only; still chdirs | off |
| `--max-as-mb N`, `--memory-mb N` | `RLIMIT_AS` = N MiB (`0` = unset) | unlimited |
| `--max-pids N`, `--pids-max N` | `RLIMIT_NPROC` = N (`0` = default 64) | 64 |
| `--cpu-secs N` | `RLIMIT_CPU` = N seconds (`0` = unset); never passed by the runtime | unlimited |
| `--seccomp none\|basic` | Install the seccomp-bpf filter (`--no-sandbox` ignores it) | `basic` |
| `--` | End of options; next argument is PROGRAM | — |

Options may also be written `--option=value`; once the first non-option
argument (PROGRAM) is seen, all following arguments are passed through
unchanged.

Exit status: the adapter's exit code, or `128 + signal`; `125` option error /
bad or missing workspace / any sandbox setup failure; `126` PROGRAM found but
not executable; `127` PROGRAM not found. stdin/stdout/stderr are inherited
directly. With `HEMERA_SANDBOX_TRACE` non-empty and not `0`, one trace line is
written to stderr before exec, e.g.
`hemesandbox: trace: sandbox=on hostname=hemera-cell pid=1 ppid=0 pidns=yes`.

### 11.2 Default sandbox behavior (summary of the 8 steps)

1. At the very start of `main` (**before option parsing**) arm `PR_SET_PDEATHSIG(SIGKILL)` against the spawning process (the daemon) and re-check `getppid()` to close the fork/exec race; exit 125 if the parent already vanished. Validate options/workspace; fork an intermediate supervisor, which immediately arms its own `PDEATHSIG(SIGKILL)` against main (with the same `getppid()` guard).
2. Intermediate: `unshare(CLONE_NEWUSER)`; write `deny` to `/proc/self/setgroups`, `0 <getegid> 1` to `gid_map`, `0 <geteuid> 1` to `uid_map` (uid/gid 0 inside maps to the invoking host user); `unshare(CLONE_NEWNS | CLONE_NEWPID | CLONE_NEWNET | CLONE_NEWUTS | CLONE_NEWIPC)`; make `/` mount propagation private; `sethostname("hemera-cell")`.
3. Fork a grandchild = PID 1 in the new PID namespace; it arms `PDEATHSIG(SIGKILL)` against the intermediate via a pipe-guarded check (a PID-namespaced child cannot observe its parent with `getppid()`). The intermediate waits for it and mirrors its exit status. `PDEATHSIG` is cleared on fork, so each level arms its own; if the daemon is `SIGKILL`ed, SIGKILL cascades daemon → main → intermediate → PID 1/adapter.
4. Drop every capability from the bounding set, clear ambient/inheritable/permitted/effective sets, `PR_SET_NO_NEW_PRIVS` (`CapEff: 0`, `NoNewPrivs: 1`, `Seccomp: 2` with basic filter).
5. Rlimits: `RLIMIT_CORE=0`, `RLIMIT_NOFILE=min(1024, hard)`, `RLIMIT_NPROC` from `--max-pids`, `RLIMIT_AS` from `--max-as-mb` when non-zero, `RLIMIT_CPU` from `--cpu-secs` when non-zero; clamped to the current hard limits.
6. `chdir` to `--workspace` if given.
7. Install seccomp filter if `--seccomp basic`.
8. `execvp(PROGRAM, ARGS)`.

### 11.3 Seccomp policy (`--seccomp basic`)

x86_64 allowlist built with `linux/filter.h`, `linux/seccomp.h`,
`linux/audit.h`, installed with `PR_SET_SECCOMP`/`SECCOMP_MODE_FILTER`:

- Any other architecture → `SECCOMP_RET_KILL_PROCESS`.
- `clone3` → `ENOSYS` (glibc/CPython fall back to `clone`).
- `clone` allowed unless flags contain any `CLONE_NEW*` namespace flag → `EPERM`.
- An explicit list of ordinary process, file, memory, signal, time, polling, pipe/dup, terminal-`ioctl`, and loopback-capable socket syscalls → allow (authoritative list in `c/sandbox_policy.c`; sized for glibc, dash, Python 3.12 and the Blood 0.0.27 runtime).
- Everything else → kill with `SIGSYS` (exit status 159). Not allowlisted include `mount`, `umount2`, `pivot_root`, `chroot`, `unshare`, `setns`, `bpf`, `ptrace`, `process_vm_*`, `keyctl`, `perf_event_open`, module loading, `reboot`, `kexec_*`, `swapon`/`swapoff`, `sethostname`, `setdomainname`, `acct`, `quotactl`, `open_by_handle_at`, `name_to_handle_at`, `userfaultfd`, io_uring.

### 11.4 Guarantees

Separate user, mount, PID, UTS, IPC and network namespaces per invocation;
hostname `hemera-cell`; network namespace has only loopback (down unless the
adapter brings it up); private mount propagation; no capabilities and
`NoNewPrivs=1`; rlimits for address space, CPU, process count, fds and core
dumps; seccomp basic blocks namespace creation and privileged/kernel-attack
syscalls; **die with parent** — `PDEATHSIG(SIGKILL)` is armed at every level
(main against the daemon, intermediate against main, PID 1 against the
intermediate via a pipe-guarded check; `--no-sandbox` also arms main and its
exec'd adapter against its parent), so killing the daemon or `hemesandbox`
with `SIGKILL` tears down the whole tree; stdio and exit status preserved.

### 11.5 Limits (do not treat as hostile-code isolation)

- **No filesystem confinement:** no `pivot_root`, `chroot`, mount-namespace rootfs or Landlock. The adapter sees the host filesystem with the invoking user's uid/gid and can read/write whatever that user can (seccomp blocks `mount`/`chroot` but not `openat`, `unlink`, `rename`). `--workspace` is only a cwd.
- **Process-class containment, not hardened multi-tenancy:** rlimits, namespaces, no capabilities, seccomp allowlist; not a defense against kernel exploits, side channels, or a determined local attacker running as the same host user.
- **No cgroups:** no memory/CPU/IO controller, no swap accounting, no global budget; `RLIMIT_AS` limits virtual address space per process (inherited by children), not RSS; `RLIMIT_NPROC` is per-user accounting and can behave per-namespace in user namespaces.
- **PID 1 signal semantics:** the adapter is PID 1 of its PID namespace; unhandled signals from inside (including self-`SIGKILL`) are ignored; `SIGTERM` without a handler does nothing. Kill `hemesandbox` or send `SIGKILL` from an ancestor namespace (the `PDEATHSIG` chain tears down the rest).
- **Seccomp is x86_64-only:** other architectures kill every syscall; the allowlist is curated for Python 3.12/glibc/dash/Blood — unusual syscalls may need additions (`--seccomp none` is for diagnosis only).
- **Mount namespace otherwise shared:** `/proc` is the host's mount; some `/proc` files describe host-wide objects.
- **`--no-sandbox` is not a security boundary** (rlimits only).
- **Environment is inherited** (including `PATH` and any secrets in the daemon's environment); no scrubbing.
- **No seccomp user notification or pointer/argument filtering**; only scalar args (`clone` flags) are inspected.
- **Tested only on x86_64 Linux 6.6 WSL2**; needs unprivileged user namespaces enabled, else exit 125 (`--no-sandbox` is the only fallback).
- **Single-threaded helper**, no signal handlers or forwarding; relies on `PDEATHSIG`.

---

## 12. Observability: metrics, workers, doctor, logs

### 12.1 `metrics`

Text: Prometheus exposition, exactly these 8 metric families in this order
(each with `# HELP` and `# TYPE`). There are no labels, histograms, or
timestamps. `--json` returns the raw `MetricsCounts` object (§5.7), not the
text.

```text
# HELP hemera_actors Number of registered actors.
# TYPE hemera_actors gauge
hemera_actors <actors>
# HELP hemera_actors_suspended Actors currently suspended.
# TYPE hemera_actors_suspended gauge
hemera_actors_suspended <suspended>
# HELP hemera_actors_failed Actors in FAILED state.
# TYPE hemera_actors_failed gauge
hemera_actors_failed <failed>
# HELP hemera_events_processed_total Events committed across actors.
# TYPE hemera_events_processed_total counter
hemera_events_processed_total <events_processed>
# HELP hemera_checkpoints_total Checkpoint generations committed.
# TYPE hemera_checkpoints_total counter
hemera_checkpoints_total <checkpoints>
# HELP hemera_degraded_resumes_total Resumes below required fidelity.
# TYPE hemera_degraded_resumes_total counter
hemera_degraded_resumes_total <degraded_resumes>
# HELP hemera_state_bytes_total Serialized actor state bytes.
# TYPE hemera_state_bytes_total gauge
hemera_state_bytes_total <state_bytes>
# HELP hemera_idle_compute_millis Compute spent by suspended actors (always zero by design).
# TYPE hemera_idle_compute_millis gauge
hemera_idle_compute_millis <idle_compute_millis>
```

Caveats: `hemera_actors_suspended` counts `SUSPENDED` or `CREATED` (the latter
never occurs); `hemera_actors_failed` is always 0; `hemera_checkpoints_total`
is `sum(generation - 1)`, which counts per-event generation increments as well
as finish checkpoints; `hemera_idle_compute_millis` is always 0 (never
incremented); `metrics` fails with `E_IO could not compute metrics` if any
actor's meta fails to load.

### 12.2 `workers list`

Text when no actor's persisted status is `RUNNING` (the normal case when the
daemon is reachable, since runs are synchronous and the daemon is
single-threaded):

```text
workers: 0 active cells (actors registered: <N>; all idle)
cell class: process (namespaces + cgroup limits + seccomp basic)
```

Otherwise:

```text
workers: <M> active cells
  cell	process	<name>
  ...one line per RUNNING actor...
```

JSON (`--json`): `{"registered_actors":<N>,"active_cells":["<name>",...]}`.
`registered_actors` is the number of directories under `<root>/actors/`
(including any whose meta fails to load); active cells are actors whose
persisted `status == "RUNNING"`. Because the daemon is single-threaded and
every run resets the actor to `SUSPENDED` before the next request is read,
`active_cells` is empty whenever the daemon answers; a persisted `RUNNING`
can only exist in `meta.json` after a crash mid-run, and startup recovery
clears it before the socket is served. The "cgroup limits" wording is static
text: the runtime never creates or manages cgroups.

### 12.3 `doctor`

Text (exact):

```text
root: <root>
initialized: <true if <root>/meta exists>
socket_present: <true if <root>/hemerad.sock exists>
cgroup_v2: <true if /sys/fs/cgroup/cgroup.controllers exists>
user_namespaces: <true if /proc/self/ns/user exists>
hemesandbox_present: <true if sandbox_binary() exists>
security_profile: process (namespaces+cgroup+seccomp) — NOT hardened for hostile multi-tenancy
```

JSON (`--json`): `{"ok":true,"root":"<root>"}` (literal text interpolation; a
root containing `"` or `\` would produce invalid JSON). `doctor` only checks
file existence on the host; `cgroup_v2` reports the host's cgroup v2
availability, not anything the runtime uses. `initialized` checks the
directory `<root>/meta`, not `node.json`.

### 12.4 Logs

The daemon emits exactly one log line per process lifetime, to stderr:
`hemerad: listening root=<root> recovered=<N> socket=<sock>`, plus fatal
startup errors (`hemerad: cannot prepare data root ...`, `hemerad: another
daemon already holds ...`, `hemerad: cannot open data root lock`, `hemerad:
cannot listen on ...`). There is no structured JSONL log, no per-actor audit
log, no trace/OTel, no request logging, and no adapter stderr (the runtime
spawns adapters with stderr set to `Stream.Null`).

---

## 13. Security model and known gaps

Trust model as implemented: **the data root and its UDS socket are the trust
boundary.** Anyone who can connect to `<root>/hemerad.sock` can create actors,
and `actor.create` with `"adapter":"process"` and a `command` executes an
arbitrary program (inside `hemesandbox` when available) with the daemon user's
privileges and environment.

| Area | Implemented | Gap / risk |
|---|---|---|
| UDS access control | Filesystem permissions of the socket/parent dirs only (no explicit chmod; umask applies) | No auth tokens, no peer-UID check, no TLS; any local user with access to the socket path gets full RPC (including process-adapter creation) |
| Concurrency | Single-threaded, sequential; one request per connection | No read timeout on accepted connections: one idle client blocks the whole daemon indefinitely; a slow process adapter blocks all RPCs (15 s per protocol line; N events → N+3 line reads) |
| Lifecycle | Lock file `hemerad.lock`; stale socket removed at start; `RUNNING` recovery at start; PDEATHSIG for sandbox children | No SIGTERM/SIGINT handling, no graceful quiesce, no socket unlink on exit, no orphan-cell sweep (only the sandbox's own `PDEATHSIG`), no `tmp/` cleanup, no `--foreground` flag (always foreground) |
| Isolation of process adapters | `hemesandbox`: user/mount/PID/net/UTS/IPC namespaces, uid/gid 0 → invoking user, hostname `hemera-cell`, caps dropped, `no_new_privs`, rlimits, seccomp x86_64 allowlist | **No filesystem jail**, **no cgroups**, **environment inherited**, x86_64 only, needs user namespaces; `process` class explicitly "NOT hardened for hostile multi-tenancy" (the daemon's own `doctor` and `workers list` text say so) |
| Sandbox availability | Lookup `$HEMERA_SANDBOX_BIN` → daemon-cwd `bin/hemesandbox` → hard-coded `/mnt/c/Users/pator/Desktop/HEMERA/hemera/bin/hemesandbox` | If none exists, process adapters are refused unless `HEMERA_ALLOW_UNSANDBOXED=1`; with that variable they run directly with no isolation; the hard-coded fallback is machine-specific |
| Built-in actors | `builtin:notes`, `builtin:counter`, `builtin:echo` run inside the daemon address space | Treated as trusted first-party code; `--allow-trusted` / `--inproc` is only a gate on `flag == "inproc"` at `actor.create` and does not change execution |
| Fidelity | F0 state string and F1 persistent directory; runtime-enforced refusal for `process`/`memory` under `on_degrade=fail` or invalid fallback | No F2/F3 backend; `fallback=logical` does not select a different path; `fidelity_actual` is `workspace` for any non-`logical` requirement; `fidelity_prefer` unused; F1 is not a snapshot (no capture/restore/rollback); `notes.json` is written before the state commit (workspace can lead committed state until the next event) |
| Event delivery | At-most-one-attempt per run; per-event commits; `seq <= last_processed_seq` skipped | `ack.error` events are counted processed, not applied, not retried, and dropped at finish; only redelivered if the run aborts before `finish_run`. No DLQ, retries, backoff, leases, or idempotency keys on send |
| Store durability | Atomic replace (+ fsync per `write_atomic` contract) per file; `meta.json` single commit point | Two files (`meta.json`, `mailbox.json`) updated separately: crash between them leaves a seq gap on send or an uncompacted mailbox after run; `meta.json` and `workspace/` files are not atomic together; no checksums/fsync of parent dirs in this layer; no backup/export |
| State machine | `SUSPENDED`, transient `RUNNING` | `CREATED`, `FAILED` never written; `RESTORING`/`QUIESCING`/`COMMITTING`/`RETIRED` not implemented; no tombstones |
| Scheduling / policy | None | No Flow/scheduler, no queues/priority/fairness, no timers, no idle auto-suspend (`idle_timeout_s` stored only), no backpressure/mailbox limits/quotas, no actor-to-actor messaging/outbox, no effects journal, no secrets broker, no egress control, no capabilities/policy, no warm pool, no operator health endpoint |
| Fidelity flags / fields | Stored | `workspace` manifest bool has no effect (workspace always created); `workspace_bytes` always 0; `memory_mb`/`pids_max` only affect process adapters |
| Observability | 8 aggregate metrics; `workers list`; `doctor`; one daemon log line | No per-actor metrics/labels, no histograms, no JSONL logs, no audit log, no traces/OTel, no fault-injection hooks; `hemera_actors_failed` always 0; `workers list` wording mentions cgroups that do not exist |
| Input handling | 4 MiB request cap; UTF-8 check; name validation | No response size limit on daemon side; client truncates > 64 MiB; several JSON responses built by string interpolation (`doctor`, `actor.suspend`, `workers.list`) — safe for validated actor names, root unescaped |
| `init` | Creates `actors/`, `meta/`, writes `node.json` | `node.json` write failure swallowed; `--dev` ignored; no example actor despite the "next:" hint; no permission hardening |
| Listing | `actor.list` over directories | Order is filesystem directory order (unspecified, not sorted); unreadable actors are silently skipped; orphan directories counted by `workers.list` |

---

## 14. Deviations from `docs/06-architecture.md`

`docs/06` is a proposal; the list below covers every material difference
between it and the implementation.

| Topic (docs/06) | Proposed in docs/06 | Implemented in 0.1 |
|---|---|---|
| Metadata store (§5.1–5.2) | SQLite `meta/hemera.db` in WAL mode, `synchronous=FULL`, group commit, single transaction across actor/mailbox/outbox/timers | Plain files: `actors/<name>/meta.json` + `mailbox.json` replaced atomically; no SQLite, no transactions across files |
| Blob store & snapshots (§5.3) | Content-addressed immutable blobs in `objects/`, chunked workspace manifests, capture/restore, incremental snapshots, retention/GC | None. State is an inline string in `meta.json`; workspace is a plain persistent directory; no snapshots, hashing, GC, `tmp/`, `cells/`, `logs/`, `run/`, `node.key`, `hemerad.pid` |
| Commit protocol (§5.4) | QUIESCE → CAPTURE → WRITE BLOBS → single SQL commit with CAS fencing (`committed_gen = G-1`, lease epoch) → RELEASE; crash re-delivers uncommitted events | Sequential atomic file replaces per event; no two-phase capture, no CAS, no leases/epochs, no fencing, no blob pre-commit. F1 workspace is not captured with state. Crash recovery only flips `RUNNING → SUSPENDED`; dedupe via `last_processed_seq` |
| Generations (§5.5) | Retention of last `max_generations`, generation records, GC, optional encryption | Only a `generation` counter in `meta.json` (incremented per event and at finish); no history, retention, GC, or encryption |
| Manifest (§4.1) | TOML `actor.hemera` with `[actor]`, `[isolation]`, `[fidelity]`, `[resources]`, `[lifecycle]`, `[capabilities]`, `[checkpoint]`; `fallback` ≤ `require`; `on_degrade` fail/notify/silent; unknown keys rejected; revisions + `config_digest` | Flat JSON, 12 keys (§5.1); unknown keys ignored; no isolation/runtime/namespace/capabilities/checkpoint sections; `fallback` not validated at create; `on_degrade` only distinguishes `"fail"` from everything else; no revisions/`config_digest`; JSON text stored inline in `meta.json` |
| Actor kinds (§4.2) | Native Blood actor SDK, framework adapters, OCI, Wasm; `runtime = blood/process/oci/wasm` | Only three in-daemon built-ins (`builtin:notes`, `builtin:counter`, `builtin:echo`) and `adapter: "process"` (external executable via AAP). No Blood SDK, no `ctx`, no effects/timers/emit, no OCI/Wasm |
| Mailbox/events/timers (§6) | At-least-once with leases/DLQ/retry/backoff, idempotency keys on send, backpressure, timers, outbox, actor-to-actor messaging, rich envelope (`actor_id`, `src`, `correlation_id`, `reply_to`, `attempt`, `trace_context`) | Mailbox is a JSON array; send allocates `seq`, meta saved then mailbox saved; envelope is `{id, seq, kind, payload, created_ns}`; no DLQ/retry/backoff/idempotency/backpressure/timers/outbox/actor-to-actor messaging; `ack.error` events are not retried and are cleared at finish |
| Effects journal (§7) | `ctx.effect(key, request)` with PENDING/DISPATCHED/COMPLETED/FAILED/UNKNOWN replay | Not implemented |
| Lifecycle state machine (§8) | `CREATED`, `RESTORING`, `RUNNING`, `QUIESCING`, `COMMITTING`, `SUSPENDED`, `FAILED`, `RETIRED`; invariants I1–I6; recovery kills surviving cells via cgroup, clears `tmp/`, loads transient states | Only `SUSPENDED` and an in-flight `RUNNING` are ever written (`CREATED`/`FAILED` exist only in defaults/metrics checks). Create is immediately `SUSPENDED`. No `RESTORING`/`QUIESCING`/`COMMITTING`/`RETIRED`, no cgroup kill, no `tmp/` cleanup, no model-checked invariants |
| Scheduler / Flow (§9) | Admission, placement by capability, leases, weighted fair queuing, idle-suspend, preemption via `cgroup.freeze` | None. `actor.run`/`resume` executes pending events synchronously inside the daemon request handler; no queue, no priority, no idle suspension, no preemption. `idle_timeout_s` is stored only |
| Cells & Worker Manager (§10) | `hemecell` supervisor binary in cell, warm pool, one cell = one activation, cgroup v2 limits (`memory.max`, `cpu.max`, `pids.max`, `io.max`), rootfs ro + overlay workspace, `pivot_root`, `SOCK_SEQPACKET` control protocol (`HELLO/READY/RUN/CHECKPOINT/YIELD/EFFECT/FREEZE/IDLE/...`), accounting | No `hemecell`, no control socket protocol, no warm pool, no cgroups, no overlay/rootfs/`pivot_root`. Process adapters are a direct child of the daemon wrapped by the external `hemesandbox` launcher; built-ins run in the daemon. `workers.list` reports 0 active cells in normal operation and prints static "cgroup limits" wording |
| Process-cell recipe (§10.2) | `clone(CLONE_NEWUSER)` + `CLONE_NEWCGROUP`, minimal rootfs, fresh `/tmp` tmpfs, `/dev`, overlay, `pivot_root`, seccomp per runtime profile, cgroup limits, control fd, warm pool | `hemesandbox`: separate user/mount/PID/net/UTS/IPC namespaces, private mount propagation, hostname, caps dropped, `no_new_privs`, rlimits (`AS`, `NPROC`, `CPU`, `NOFILE`, `CORE`), one x86_64 "basic" seccomp allowlist; host filesystem visible; no cgroup namespace or limits; env inherited |
| Cell protocol (§10.3) | Length-prefixed JSON frames over `SOCK_SEQPACKET` with `HELLO`, `READY`, `RUN` batches, `CHECKPOINT_REQ/OK`, `YIELD` with outbox, `EFFECT`, `FREEZE`, `IDLE`, `FAILED`, `EXITED` | Not implemented; replaced by AAP v1 (NDJSON over stdio, §10) with `ready`, `restore`, `restored`, `deliver`, `ack`, `quiesce`, `checkpoint`, `shutdown` |
| Security architecture (§11) | cgroups + seccomp + capability drop + optional Landlock; `0700` on data root; UDS peer-UID check; egress broker; secret broker; audit rows; per-class trust table | No cgroups, no Landlock, no rootfs; no `0700`/chmod; no peer-UID check; no egress or secret broker; no audit log; no capability/policy validation. UDS + filesystem permissions are the only access control. `doctor` prints a static `security_profile` line noting it is not hardened |
| CLI (§12.1) | `init [--dev] [--root]` creating config + example actor and optionally starting daemon; `daemon [--foreground]`; `actor create [-f actor.hemera]` → `CREATED`; `actor run [-e EVENT]`; `send -k -p`; `resume --wait`; `inspect` with state/fidelity/mailbox/resources; `actor logs`, `actor dlq`, `actor snapshot/restore`, `status`, `state export/import`; all commands `--json`; errors `code/message/hint`; exit 2 only for already-exists | `init` creates dirs + `node.json` only (`--dev` ignored); `daemon [--allow-trusted]` (no `--foreground`); `actor create` from JSON file or flags → `SUSPENDED`; `run`/`resume` no `-e`, no `--wait` (unknown flags ignored, runs are synchronous); `send --kind/--payload`; `inspect` shows 15 fields, no raw state/resources; `logs`/`dlq`/`snapshot`/`restore`/`status`/`export`/`import` absent; `--json` only where listed (§4.7); errors have `code` + `message` only; exit 2 for CLI usage errors, 1 for all RPC errors including `E_EXISTS`; extra commands `workers list`, `metrics`, `doctor`, `ping`, `__adapter` |
| RPC (§12.2) | JSON-RPC 2.0 over NDJSON, versioned; `hemera.version`, `actor.get`, `actor.list`, `actor.send`, `actor.run`, `actor.suspend`, `actor.resume`, `actor.delete`, `actor.dlq.*`, `actor.snapshot/restore`, `workers.list`, `metrics.get`, `doctor.check`, `events.subscribe`; idempotency keys; `E_PROTOCOL_VERSION` | Flat single-shot request/response over UDS: `ping`, `actor.create`, `actor.list`, `actor.inspect`, `actor.send`, `actor.run`, `actor.resume`, `actor.suspend`, `actor.delete`, `workers.list`, `metrics`, `doctor`. No version field, no JSON-RPC envelope, no idempotency keys, no subscriptions, no `E_PROTOCOL_VERSION` |
| AAP v1 (§12.3) | Length-prefixed JSON, `hello`/`ready`, `deliver`, `ack` with `outbox`/`timers`, `quiesce`, `checkpoint` with `state_b64`, `restore` with `state_b64`, `error` frames, strict `protocol` check | NDJSON; adapter sends `ready` first; runtime never sends `hello`; state is a plain string field (no `state_b64`); `ack` carries `reply/state/state_version/error` only (no outbox/timers); no `error` frames from the runtime; `protocol` not checked; `python-kv` reference adapter added |
| Metrics/logs/traces/testing (§13) | Labeled Prometheus metrics (`actor_state`, histograms, mailbox, effects, cells, degrade, audit denials), JSONL daemon + per-actor audit logs, OTel spans, `HEMERA_FAULT` crash injection, `pkg/verify` model checking | Eight label-free aggregate metrics (`hemera_actors`, `hemera_actors_suspended`, `hemera_actors_failed`, `hemera_events_processed_total`, `hemera_checkpoints_total`, `hemera_degraded_resumes_total`, `hemera_state_bytes_total`, `hemera_idle_compute_millis`), `metrics --json` = counts; one stderr line at startup; no logs/traces/fault injection; unit test files `actors_tests.blood`, `util_tests.blood` and shell tests only |
| Deployment (§14) | Dev profile (`daemon --dev`), systemd unit with cgroup delegation, `/var/lib/hemera`, hardened gVisor node, cluster | Single foreground binary; no `--dev` on daemon, no systemd unit, no gVisor/microVM backend, no TLS/remote API, no cluster; default root is `$HEMERA_HOME` or `$HOME/.hemera` |
| Non-guarantees (§16) | F2 has no backend, `require = "process"` actors stay pending | `require = "process"`/`"memory"` do not stay pending: they run degraded (and increment `degraded_count`) unless `on_degrade = "fail"` or `fallback` is not `logical`/`workspace`, in which case the run fails with `E_ADAPTER` and the events stay queued |

---

## 15. Shipped docs vs. implementation

Notes for readers of the other documents in this tree (code is authoritative):

- **`hemera/examples/README.md`** (walkthrough text is ahead/behind the code):
  - Says `actor create` registers the actor in `CREATED` state → actual status is `SUSPENDED` (`status: SUSPENDED` in `inspect`, `status ... SUSPENDED` in create output).
  - Uses `hemera actor run notes --wait` and `resume --wait` → `--wait` is not a recognized flag (ignored by the token scan); `run`/`resume` are synchronous anyway.
  - Says `inspect` shows `fidelity: required=workspace actual=workspace` → actual output has separate lines `fidelity_required:` and `fidelity_actual:`.
  - Walkthrough comments show `# state: {"count":8}` after `actor inspect` → `actor inspect` never prints the raw state (only `state_bytes`, `last_reply`, etc.); raw state is in `actors/<name>/meta.json` and `workspace/notes.json`.
  - Manifest field table says `adapter` may be "another `builtin:*`" → only `builtin:notes`, `builtin:counter`, `builtin:echo` are accepted; any other value is `E_ADAPTER`.
  - Describes `idle_timeout_s` as auto-suspending in the scheduler → stored only, no scheduler/idle suspend.
  - Describes `on_degrade = "notify"` as running "at the fallback level" → no fallback level is selected; the actor runs its normal path and `degraded_count` is incremented (per run); `on_degrade = "fail"` is enforced (run refused with `E_ADAPTER` when require is `process`/`memory`).
  - Describes `workspace` as controlling F1 capture/restore → the directory is always created regardless of the flag; there is no capture/restore.
- **`hemera/adapters/README.md`**: matches `python_adapter.py` (it is the authoritative spec for the Python adapter). Points to note when reading it as a runtime spec: the `hello` message it documents is accepted/ignored by the Python adapter but is **never sent** by the Hemera runtime; the Python adapter's ack omits `state_version` (runtime default 1); the built-in `hemera __adapter` process *does* reply to unknown/malformed messages with `{"t":"error",...}` while the Python adapter silently ignores them.
- **`hemera/c/README.md`**: matches `hemesandbox.c`, `sandbox_ns.c`, `sandbox_policy.c`. The runtime only uses a subset of its CLI (`--workspace`, `--memory-mb`, `--pids-max`, `--seccomp basic`, `--`); `--no-sandbox` and `--cpu-secs` are never passed by the runtime.
- **Build/test scripts**: `scripts/build.sh` builds `hemera` (Blood) and `bin/hemesandbox` (`blood-cc`); `scripts/bench.sh` writes `tests/bench-results.json`; the tree also carries `scripts/integration_test.sh`, `scripts/crash_test.sh` and the generated `tests/bench-results.json`, `tests/RESULTS.md` (other files in `scripts/`, `tests/` and `hemera/.log` may be produced by test runs and are not part of the runtime contract).
- **Earlier probe facts** (if quoted elsewhere): see the revision note at the top — data-root lock, fidelity enforcement, `metrics --json` shape and metric name, unsandboxed refusal, `suspended_count` at create, and the hyphen in the connect error have all changed relative to those notes.

---

## 15. Cross-platform notes (Windows / macOS)

- **Transport**: Unix (Linux/macOS): UDS `<root>/hemerad.sock`, mode 0600, non-blocking read with ~200 ms idle cap then blocking writes, peer effective-UID check (`SO_PEERCRED` / `getpeereid`). Windows: TCP listener on `127.0.0.1:0` (ephemeral port), address file `<root>/hemerad.addr` containing `port:token`; every `RpcRequest` carries `token` (defaults to `""`), and the daemon rejects a missing/wrong token with `error: "E_AUTH"`. Client retries connect ~3 s in both modes.
- **RpcRequest fields**: `id, method, name, manifest, kind, payload, flag, token` (all strings except `id: u64`; all fields always emitted; `token` is optional on decode, default `""`).
- **RPC errors**: adds `E_AUTH` (Windows transport token mismatch) to the Linux error set.
- **`doctor` output** now includes `platform:` (`linux` | `windows` | `macos/other`), `tcp_addr_present:` and a platform-specific `security_profile:`; on non-Linux it states compatibility mode with NO kernel sandbox.
- **`workers list`** prints a platform-specific `cell class:` line (Linux: namespaces+seccomp+rlimits; Windows/macOS: compatibility mode, no kernel sandbox).
- **Process adapters**: Linux requires `bin/hemesandbox` (resolved via `HEMERA_SANDBOX_BIN`, then `<exe dir>/bin/hemesandbox`, then `bin/hemesandbox`); missing launcher fails closed unless `HEMERA_ALLOW_UNSANDBOXED=1`. On Windows/macOS `hemesandbox` is not used: the adapter command is spawned directly as a child with `cwd = actors/<name>/workspace` and `stderr = Null` (compatibility mode). `hemesandbox` is Linux-only (x86-64 seccomp).
- **CLI `hemesandbox` default `--max-pids`** is now 4096 (was 64) so `--no-sandbox` mode stays usable on hosts with a busy login session; the daemon still passes `--pids-max` from the actor manifest (default 64) for sandboxed process cells.
- **Default data root** on Windows falls back to `%USERPROFILE%\\.hemera` when `HOME` is unset (`--root` overrides everywhere).
- **Build**: Linux WSL `scripts/build.sh`; Windows `scripts/build_windows.ps1` (requires Blood 0.0.27 Windows release, LLVM 18 `clang.exe`/`lld-link.exe`, VS Build Tools 2022); macOS `scripts/build_macos.sh` (requires Blood installed via blood-lang.org + Xcode CLT). Tests: `scripts/test_windows.ps1` (27 checks) and `scripts/test_macos.sh` (POSIX). Benchmarks: `scripts/bench_portable.py` (stdlib Python 3, all platforms).

---

## 16. Storage optimization (final build): journal.log, mailbox.log, group commit

The storage layout evolved after the first reference draft:

- `actors/<name>/journal.log`: append-only NDJSON of full `ActorMeta` records, one per commit; each line carries `commit_seq`. `store_commit_deferred` appends without syncing (intermediate per-event commits inside a run); `store_commit` appends with fdatasync (`SyncMode.Ordered`) and flushes all preceding deferred lines (group commit, used for the final checkpoint and error records).
- `actors/<name>/meta.json`: snapshot rewritten with `store_snapshot_fast` (atomic rename, no fsync) at the end of a run, and with durable `store_save_meta` (fsync) on explicit suspend/error recovery. Loading reads meta.json then applies only journal lines with `commit_seq` > snapshot `commit_seq`.
- `actors/<name>/mailbox.log`: append-only NDJSON events, one fdatasync per `actor send`. `mailbox.json` is legacy (still read first for compatibility); the runtime no longer rewrites it on send or finish. Processed events stay in the log but are skipped by `seq <= last_processed_seq`; `next_seq` for a send is `max(meta.next_seq, highest mailbox seq + 1)`.
- `ActorMeta.commit_seq: u64` (new field, default 0 for old records) orders journal records against the snapshot.
- Crash semantics: crash mid-run loses unsynced journal appends; replay of durable mailbox events (`seq > last_processed_seq`) recreates the same state (verified 382/800 kill -> 418 replay -> 800 unique, second run 0). A torn trailing journal line is ignored by JSON decode; startup recovery converts a persisted RUNNING to SUSPENDED.
- Performance effect (Linux): batch run 476 ms -> 22 ms for 200 events (9,083 events/s); wake p50 1.83 ms -> 0.093 ms; checkpoint p50 3.50 ms -> 1.111 ms; Windows batch 1,049 ms -> 281 ms. See `tests/COMPARISON.md` and `tests/PLATFORM_BENCHMARKS.md`.

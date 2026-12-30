# Hemera 0.1 (prototype)

Hemera is a single-node persistent actor kernel written in Blood 0.0.27. One
ELF x86-64 binary, `hemera` (1,034,656 bytes / about 1.0 MB on the final durable build; 1,018,272 bytes at the time of
writing; stripped; dynamically linked only against libc and `ld-linux`),
contains the CLI, the daemon (`hemera daemon`) and a built-in adapter process
(`hemera __adapter ...`). There is no separate `hemerad` binary: `hemera daemon`
runs the daemon in the foreground.

Actors are durable records on disk. Each CLI command is one synchronous RPC over
a Unix domain socket. The daemon wakes an actor only for that command, processes
its pending events in order, commits after every event, and leaves the actor
suspended. No actor process exists between commands, so idle compute is zero by
construction.

> **Status: working prototype, not production.** Single node, Linux x86-64 only
> (developed and tested on WSL2 Ubuntu 24.04, kernel 6.6). No TLS, no
> authentication, no hardened multi-tenancy, no F2/F3 (process/memory) checkpoint
> backend. Use it to evaluate the model, not to run untrusted workloads.

Contents: [Quickstart](#quickstart-wsl-ubuntu-2404) -
[CLI](#cli) - [Manifest](#manifest) - [Architecture](#architecture) -
[Storage and durability](#storage-and-durability) -
[Fidelity ladder](#fidelity-ladder-status) -
[Security and limitations](#security-and-limitations) -
[Repository layout](#repository-layout) - [Tests](#tests-and-reproduction) -
[Companion documents](#companion-documents)

---

## Quickstart (WSL Ubuntu 24.04)

All commands run inside WSL from the `hemera/` directory
(`/mnt/c/Users/pator/Desktop/HEMERA/hemera`).

### Build

A prebuilt `./hemera` and `bin/hemesandbox` are already in the checkout. To
rebuild both, from Windows:

```powershell
wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/scripts/build.sh
```

`scripts/build.sh` is idempotent: it runs `blood build` from `package.blood`
(expects `blood` in `$HOME/blood` or `PATH` and `blood-cc` in `$HOME/bin`; override
with `BLOOD_HOME`, `BLOOD_BIN_DIR`, `BLOOD_CC`, `HEMERA_REPO`), compiles the C
sandbox launcher, and prints the size of both binaries. The direct equivalent
inside WSL:

```bash
export PATH="$HOME/blood:$HOME/bin:$PATH"
cd /mnt/c/Users/pator/Desktop/HEMERA/hemera
blood build
blood-cc -O2 -Wall -Wextra -Werror -o bin/hemesandbox \
  c/hemesandbox.c c/sandbox_ns.c c/sandbox_policy.c
```

The process-adapter example additionally needs Python 3 (`python3` on `PATH`;
standard library only, developed on 3.12). The sandbox needs a kernel with
unprivileged user namespaces; without `bin/hemesandbox`, process adapters are
refused (see [Security and limitations](#security-and-limitations)).

### Start a daemon on a temporary root

```bash
R=/tmp/h
cd /mnt/c/Users/pator/Desktop/HEMERA/hemera

./hemera --root "$R" init
./hemera --root "$R" daemon &     # foreground process; logs one line to stderr, then serves
./hemera --root "$R" ping         # -> pong
```

`init` prints the data root it created and suggested next commands; it writes
`<root>/meta/node.json` (`{"schema":1,"version":"0.1.0"}`) and does not create
any actor. The daemon's first stderr line is:

```text
hemerad: listening root=/tmp/h recovered=0 socket=/tmp/h/hemerad.sock
```

`recovered` is the number of actors reset by startup recovery (see
[Storage and durability](#storage-and-durability)). `--root DIR` is a global
flag accepted anywhere in argv (before or after the subcommand). Without
`--root`, the root is `$HEMERA_HOME`, then `$HOME/.hemera` (`/tmp/.hemera` if
`HOME` is unset). Always pass the same root to the daemon and to every client
command.

### Walkthrough: built-in notes actor

Real output from a probe run against the prebuilt binary (ids, timestamps and
microsecond timings vary per run and are illustrative):

```text
$ ./hemera --root "$R" actor create notes
created actor notes (id act-723211289783-1, status SUSPENDED)

$ ./hemera --root "$R" actor send notes --kind add --payload '{"text":"x"}'
queued event seq=1 kind=add
$ ./hemera --root "$R" actor send notes --kind add --payload '{"text":"y"}' --json
{"id":2,"seq":2,"kind":"add","payload":"{\"text\":\"y\"}","created_ns":723221142365}

$ ./hemera --root "$R" actor run notes
actor: notes
processed: 2
generation: 4
status: SUSPENDED
wake_us: 292
checkpoint_us: 225
state_bytes: 19
reply: {"added":"y","count":2}

$ ./hemera --root "$R" actor inspect notes
name: notes
id: act-723211289783-1
adapter: builtin:notes
status: SUSPENDED
generation: 4
pending_events: 0
events_processed: 2
fidelity_required: workspace
fidelity_actual: workspace
degraded_count: 0
state_bytes: 19
last_wake_us: 292
last_checkpoint_us: 225
last_error: 
last_reply: {"added":"y","count":2}
```

What to notice:

- `actor create` only records the actor (`SUSPENDED`, generation 1); it starts
  nothing.
- `actor send` only durably appends to the mailbox; nothing executes until
  `run`/`resume`. `send` answers immediately with `queued event seq=N kind=K`.
- `actor run` is synchronous: it starts the actor for the pending events in
  sequence order, commits after each event, empties the mailbox and suspends
  the actor again. `generation` went 1 (create) -> 2 and 3 (one commit per
  event) -> 4 (final suspend commit).
- `actor inspect` does **not** print the raw state string. The state is in
  `<root>/actors/notes/meta.json` (`"state":"{\"notes\":[\"x\",\"y\"]}"`) and is
  mirrored by `builtin:notes` to
  `<root>/actors/notes/workspace/notes.json` (`{"notes":["x","y"]}`).

Status changes, the no-op run and deletion:

```text
$ ./hemera --root "$R" actor run notes          # nothing pending
actor: notes
processed: 0
generation: 4
status: SUSPENDED
wake_us: 0
checkpoint_us: 0
state_bytes: 0
reply: 

$ ./hemera --root "$R" actor suspend notes
actor notes is SUSPENDED (pending_events=0, compute=0)
$ ./hemera --root "$R" --json actor suspend notes
{"name":"notes","status":"SUSPENDED","pending_events":0}
$ ./hemera --root "$R" actor resume notes       # same RPC path as run
actor: notes
processed: 0
generation: 4
status: SUSPENDED
wake_us: 0
checkpoint_us: 0
state_bytes: 0
reply: 

$ ./hemera --root "$R" actor delete notes       # removes actor dir incl. workspace/
deleted notes
```

With zero pending events, `run`/`resume` return `processed: 0`, `state_bytes: 0`
and leave `meta.json` untouched. `suspend` is an idempotent status mark: it
writes `SUSPENDED` only if the actor is not already suspended and does nothing
else (there is nothing running to stop).

Stop the daemon with `kill %1` (or Ctrl-C) and remove the root with
`rm -rf /tmp/h`. The daemon installs no signal handler; a killed daemon leaves
`hemerad.sock` and `.hemerad.lock.lock` behind, and the next `daemon` start
removes the stale socket once it holds the lock.

### Process adapter: python-kv

`adapter: "process"` launches an external program that speaks AAP v1
(newline-delimited JSON over stdio). The reference adapter
`adapters/python_adapter.py` implements a counter plus a string-keyed map.

```bash
P="$PWD/adapters/python_adapter.py"
./hemera --root "$R" actor create python-kv -f examples/python_kv.manifest.json
# or, without the manifest:
./hemera --root "$R" actor create python-kv --adapter process --command "python3 $P" --fidelity logical
```

`examples/python_kv.manifest.json` hard-codes the absolute command
`python3 /mnt/c/Users/pator/Desktop/HEMERA/hemera/adapters/python_adapter.py`
(the path of this checkout). If the repository lives elsewhere, use the
`--command` form above or edit a copy of the manifest. `command` is split on
single spaces with no quoting, so no argument may contain a space. The
manifest's `name` must equal the actor name argument (`E_MANIFEST` otherwise),
which is why the example actors are named `notes`, `counter` and `python-kv`.

```text
$ ./hemera --root "$R" actor send python-kv --kind inc --payload ''
queued event seq=1 kind=inc
$ ./hemera --root "$R" actor send python-kv --kind inc --payload '{"by":5}'
queued event seq=2 kind=inc
$ ./hemera --root "$R" actor send python-kv --kind put --payload '{"key":"greeting","value":"hola"}'
queued event seq=3 kind=put
$ ./hemera --root "$R" actor send python-kv --kind get --payload '{"key":"greeting"}'
queued event seq=4 kind=get
$ ./hemera --root "$R" actor run python-kv
actor: python-kv
processed: 4
generation: 6
status: SUSPENDED
wake_us: 34846
checkpoint_us: 149
state_bytes: 36
reply: {"count":6,"value":"hola"}

$ ./hemera --root "$R" actor inspect python-kv | head -5
name: python-kv
id: act-778749250193-1
adapter: process
status: SUSPENDED
generation: 6
```

The adapter is a fresh OS process on every `run`/`resume`, started through
`bin/hemesandbox` and shut down when the run ends (the ~35 ms `wake_us` is the
cold start of the sandbox plus the Python interpreter). Its durable state is
the state string in `meta.json`
(`{"count":6,"kv":{"greeting":"hola"}}` here), handed back to the next process
in the `restore` message. See `adapters/README.md` for the protocol, event kinds
and transcripts.

### Example manifests

| Manifest | Actor name | Adapter | Demonstrates |
|---|---|---|---|
| `examples/notes.manifest.json` | `notes` | `builtin:notes` | Stateful notes list (`add`, `list`, `count`, `clear`); writes `workspace/notes.json` on every event |
| `examples/counter.manifest.json` | `counter` | `builtin:counter` | Counter (`inc`, `get`, `reset`); no workspace files |
| `examples/python_kv.manifest.json` | `python-kv` | `process` -> `adapters/python_adapter.py` | Polyglot actor speaking AAP v1 (`inc`, `put`, `get`) |

All three use the same twelve manifest keys with `fidelity_require = "workspace"`.
`examples/README.md` has longer walkthroughs. Note that a few sentences there
describe intended rather than implemented behaviour (for example actors are
created `SUSPENDED`, not `CREATED`, and `inspect` does not print the state
string); where they differ, this README, `docs/REFERENCE.md` and the code are
authoritative.

---

## CLI

Global flags, stripped from argv wherever they appear:

- `--root DIR` - data root. Precedence: `--root` > `$HEMERA_HOME` >
  `$HOME/.hemera` (`/tmp/.hemera` if `HOME` is unset). The value must be a
  separate token (`--root=DIR` is not supported); if `--root` is repeated, the
  last one wins.
- `--json` - where supported, print the daemon's `result` string. For most
  commands that string is JSON; for `run`/`resume` it is a `RunResult` object.
  `ping`, `version`, `help` and `init` ignore `--json`.

| Command | What it does | Notes |
|---|---|---|
| `init [--dev]` | Creates `<root>/actors/` and `<root>/meta/`, writes `<root>/meta/node.json`. | Works without the daemon. `--dev` is accepted and ignored. Creates no actors. |
| `daemon [--allow-trusted]` | Runs the daemon in the foreground on `<root>/hemerad.sock`. | Logs `hemerad: listening root=<root> recovered=<N> socket=<sock>` to stderr. Takes an exclusive lock; a second daemon on the same root prints `hemerad: another daemon already holds <root>/hemerad.lock` and exits 1. `--allow-trusted` permits `actor create --inproc`. No signal handler, no graceful shutdown. |
| `actor create <name> [-f FILE \| flags]` | Validates the manifest, creates `actors/<name>/workspace/` and commits `meta.json` with status `SUSPENDED`, generation 1. | Text: `created actor <name> (id <id>, status SUSPENDED)`; `--json`: `ActorView`. `E_EXISTS` if the name is taken. Domain checks: see [Manifest](#manifest). |
| `actor list` | Lists registered actors. | Text table `NAME ADAPTER STATUS GEN PENDING EVENTS BYTES`, or `no actors registered`. `--json`: array of `ActorView`. Order is filesystem directory order (not guaranteed sorted). |
| `actor inspect <name>` | Shows the actor view: `name, id, adapter, status, generation, pending_events, events_processed, fidelity_required, fidelity_actual, degraded_count, state_bytes, last_wake_us, last_checkpoint_us, last_error, last_reply`. | `--json`: `ActorView` (adds `wake_count, workspace, idle_timeout_s, created_ns, updated_ns`). Does not include the raw `state`. |
| `actor send <name> [--kind K \| -k K] [--payload JSON]` | Durably appends one event to the mailbox. | Default kind `message`, default payload `""`; `--kind` wins over `-k`. Text: `queued event seq=N kind=K`. `--json`: the stored event `{"id","seq","kind","payload","created_ns"}` (`id == seq`, per-actor, starts at 1, never reused). Works in any status; nothing runs until `run`/`resume`. |
| `actor run <name>` | Synchronously processes pending events in sequence order, commits after each, empties the mailbox, leaves the actor `SUSPENDED`. | Text: `actor / processed / generation / status / wake_us / checkpoint_us / state_bytes / reply`. `--json`: `RunResult`. Zero pending events: `processed: 0`, `state_bytes: 0`, no metadata change. Adapter/fidelity failure: exit 1, `error [E_ADAPTER]: ...`. |
| `actor resume <name>` | Same code path as `run`; the daemon handles `actor.run` and `actor.resume` identically. | `--json`: `RunResult`. |
| `actor suspend <name>` | Sets status `SUSPENDED` if it is not already; idempotent. | Text: `actor <name> is SUSPENDED (pending_events=N, compute=0)`. `--json`: `{"name":"<name>","status":"SUSPENDED","pending_events":N}`. Does not checkpoint, kill or wait for anything. |
| `actor delete <name>` | Removes `actors/<name>/` recursively, workspace included. | `deleted <name>` (same text with `--json`). `E_NOT_FOUND` if absent. |
| `workers list` | Reports actors whose stored status is `RUNNING`. | Text: `workers: 0 active cells (actors registered: N; all idle)` plus a static `cell class: process (...)` line; `--json`: `{"registered_actors":N,"active_cells":[]}`. In practice 0 while the daemon answers, because execution is synchronous and single-threaded. |
| `metrics` | Prometheus text computed from the stored actor records. | See [Metrics](#metrics). `--json`: `MetricsCounts` object. |
| `doctor` | Environment checks: `root`, `initialized`, `socket_present`, `cgroup_v2`, `user_namespaces`, `hemesandbox_present`, `security_profile`. | `--json`: `{"ok":true,"root":"<root>"}`. Informational only; see [Metrics, workers, doctor](#metrics-workers-doctor). |
| `version` (`--version`, `-V`) | Prints `hemera 0.1.0 (prototype; Blood 0.0.27)`. | No daemon contact. |
| `help` (`--help`, `-h`) | Prints usage. | Exit 0. `hemera` with no arguments prints the same usage and exits 2. |
| `ping` | RPC `ping`. | Prints `pong`. Not listed in `help`. |
| `__adapter <kind>` | Runs the built-in adapter (`notes`, `counter`, `echo`; default `notes`) as an AAP v1 stdio process. | For protocol testing; the daemon never spawns it for built-in actors, which run in-process. |

Exit status:

- `0` - success.
- `1` - the daemon returned an error (`error [CODE]: message` on stderr), or the
  CLI could not reach or parse the daemon:
  ``error: cannot connect to hemerad at <sock> - is `hemera daemon --root <root>` running?``,
  `error: hemerad closed the connection without responding`,
  `error: cannot read manifest file ...`.
- `2` - CLI usage error: no arguments (usage on stdout), unknown command,
  unknown actor subcommand, missing actor name.

Daemon error codes: `E_MANIFEST`, `E_NAME`, `E_ADAPTER`, `E_TRUSTED`, `E_EXISTS`,
`E_NOT_FOUND`, `E_IO`, `E_BAD_REQUEST`, `E_UNKNOWN_METHOD` (and `E_ADAPTER` for a
failed run). There is no `E_LOCKED`: the one-daemon rule is enforced only at
daemon startup, not per RPC.

### `--json` output shapes

| Command | `result` string with `--json` |
|---|---|
| `actor create` | `ActorView` JSON (unless `--inproc` is also given, which forces the text form) |
| `actor list` | JSON array of `ActorView` |
| `actor inspect` | `ActorView` |
| `actor send` | `{"id":N,"seq":N,"kind":"...","payload":"...","created_ns":N}` |
| `actor run`, `actor resume` | `{"name":"...","processed":N,"generation":N,"status":"...","wake_us":N,"checkpoint_us":N,"processed_bytes":N,"error":"","reply":"..."}` |
| `actor suspend` | `{"name":"...","status":"SUSPENDED","pending_events":N}` |
| `actor delete` | no effect (always `deleted <name>`) |
| `workers list` | `{"registered_actors":N,"active_cells":[...]}` |
| `metrics` | `MetricsCounts` object |
| `doctor` | `{"ok":true,"root":"<root>"}` |
| `ping` | no effect (always `pong`) |

### CLI parsing caveats

- `actor create` and `actor send` scan argv for exact flag tokens. `--flag=value`
  is not supported: the token is silently ignored and the default is used (for
  example `--adapter=builtin:echo` creates a `builtin:notes` actor).
- Unknown flags are silently ignored everywhere. In particular `actor run notes
  --wait` and `actor resume notes --wait` work only because `--wait` is ignored
  and `run`/`resume` are already synchronous. There is no `--event` flag.
- For `actor create`, if `-f`/`--file` is present, every other flag except
  `--inproc` is ignored. For repeated value flags, the first occurrence wins.
- Numeric flags that do not parse (`--memory-mb abc`) silently fall back to
  their defaults. `--flag=value` style numbers are ignored the same way, and a
  value flag with no following token (`actor send x --kind`) also falls back to
  its default.
- `--json` is stripped from argv before dispatch, so it cannot be used as a
  flag value.

### Metrics

`hemera metrics` renders Prometheus text from every actor's `meta.json` (no
in-memory state):

| Metric | Type | Value |
|---|---|---|
| `hemera_actors` | gauge | number of actors |
| `hemera_actors_suspended` | gauge | actors with stored status `SUSPENDED` or `CREATED` |
| `hemera_actors_failed` | gauge | actors with stored status `FAILED` (never written by the runtime) |
| `hemera_events_processed_total` | counter | sum of `events_processed` |
| `hemera_checkpoints_total` | counter | sum of `generation - 1` (per-event commits included) |
| `hemera_degraded_resumes_total` | counter | sum of `degraded_count` |
| `hemera_state_bytes_total` | gauge | sum of `len(state)` |
| `hemera_idle_compute_millis` | gauge | always `0` (`idle_compute_millis` is never incremented) |

`hemera --json metrics` returns the underlying counts:

```json
{"actors":1,"suspended":1,"failed":0,"events_processed":2,"checkpoints":3,"degraded_resumes":0,"state_bytes":19,"idle_compute_millis":0}
```

### Metrics, workers, doctor

- `doctor` runs inside the daemon and checks: `root`; `initialized` (does
  `<root>/meta` exist); `socket_present` (`<root>/hemerad.sock` exists);
  `cgroup_v2` (does `/sys/fs/cgroup/cgroup.controllers` exist); `user_namespaces`
  (does `/proc/self/ns/user` exist); `hemesandbox_present` (is the sandbox
  binary found via the lookup order below). The last line is a fixed string:
  `security_profile: process (namespaces+cgroup+seccomp) — NOT hardened for
  hostile multi-tenancy`. There is no `--security` flag.
- The daemon never creates or joins cgroups: `cgroup_v2` is only a file
  existence check, and `workers list`'s `cell class: process (namespaces +
  seccomp basic + rlimits; no cgroups)` line is static text.
- `workers list` counts actors whose stored status is `RUNNING`. The only code
  that writes `RUNNING` is the start of a run, inside the daemon's single
  request loop, so no client can observe a `RUNNING` actor while the daemon is
  answering. Leftover `RUNNING` after a crash is converted to `SUSPENDED` by
  startup recovery.

---

## Manifest

`actor create` takes either `-f FILE` (a manifest file, or `--file FILE`) or
builds the manifest from flags. The JSON has 12 keys; every key has a default,
so a partial manifest decodes. **Unknown keys are silently ignored, not
rejected.**

```json
{
  "schema": 1,
  "name": "notes",
  "adapter": "builtin:notes",
  "command": "",
  "fidelity_require": "workspace",
  "fidelity_prefer": "workspace",
  "fallback": "workspace",
  "on_degrade": "notify",
  "idle_timeout_s": 0,
  "memory_mb": 256,
  "pids_max": 64,
  "workspace": true
}
```

| Key | Default | Meaning in 0.1 |
|---|---|---|
| `schema` | `1` | Manifest format version; not validated. Used only as the trailing number of the actor id (`act-<ns>-<manifest.schema>`); `meta.json`'s own `schema` field is always `1`. |
| `name` | `""` | Actor name. If empty, the `<name>` argument is used; if both are set and differ -> `E_MANIFEST`. Must be 1-64 characters of `A-Z a-z 0-9 _ - .`, first character alphanumeric or `_` (else `E_NAME`). |
| `adapter` | `builtin:notes` | `builtin:notes`, `builtin:counter`, `builtin:echo`, or `process`. Anything else, or `process` with an empty `command` -> `E_ADAPTER` at create. |
| `command` | `""` | For `process`: command line split on single spaces, no quoting, empty tokens dropped; no argument may contain a space. Ignored for built-ins. |
| `fidelity_require` | `workspace` | One of `logical`, `workspace`, `process`, `memory`; anything else -> `E_MANIFEST` at create. Enforced at run time as described under [Fidelity ladder](#fidelity-ladder-status). |
| `fidelity_prefer` | `workspace` | Stored only; never read. |
| `fallback` | `workspace` | Consulted only when `fidelity_require` is `process` or `memory`: `logical` or `workspace` allows a degraded run (unless `on_degrade` is `fail`); any other value makes the run fail. |
| `on_degrade` | `notify` | `fail` makes a run fail when the requirement cannot be met; any other value behaves as `notify` (run degraded, increment `degraded_count`). |
| `idle_timeout_s` | `0` | Stored only; no timer exists. |
| `memory_mb` | `256` | Passed to `hemesandbox --memory-mb` (RLIMIT_AS; `0` = no limit) for `process` adapters. Not applied to built-ins. |
| `pids_max` | `64` | Passed to `hemesandbox --pids-max` (RLIMIT_NPROC; `0` = sandbox default 64) for `process` adapters. Not applied to built-ins. |
| `workspace` | `true` | Stored only. The workspace directory is always created and always persistent. |

### `actor create` flags (used when `-f` is absent)

| Flag | Manifest key | Default |
|---|---|---|
| `--adapter A` | `adapter` | `builtin:notes` |
| `--command C` | `command` | `""` |
| `--fidelity F` | `fidelity_require` | `workspace` |
| `--prefer F` | `fidelity_prefer` | value of `--fidelity` |
| `--fallback F` | `fallback` | value of `--fidelity` |
| `--on-degrade V` | `on_degrade` | `notify` |
| `--idle-timeout-secs N` | `idle_timeout_s` | `0` |
| `--memory-mb N` | `memory_mb` | `256` |
| `--pids-max N` | `pids_max` | `64` |
| `--inproc` | (RPC flag `flag: "inproc"`) | off; requires the daemon to run with `--allow-trusted`, else `E_TRUSTED`; forces text output even with `--json` |

Flag-built manifests always set `workspace: true` and `schema: 1`. Because
`--fallback` defaults to the `--fidelity` value, `--fidelity memory` (or
`--fidelity process`) **without** `--fallback` yields `fallback: "memory"` (or
`"process"`), which always fails at run time. Pass `--fallback workspace` (or
`logical`) with `--on-degrade notify`, or use a manifest file.

`--inproc` is only a permission gate: built-in actors always execute in-process
inside the daemon, and a `process` adapter still goes through `hemesandbox`
regardless of the flag.

---

## Architecture

```text
  CLI client  (one command = one synchronous RPC; hemera binary, cli/client modules)
      |
      |  connect <root>/hemerad.sock (retries 150 x 20 ms), write 1 NDJSON line,
      |  read 1 NDJSON line
      v
  +---------------------------------------------------------------------------------+
  |  daemon  (hemera daemon, foreground, single-threaded, no RAM state)             |
  |  startup: exclusive lock -> recover_actors(): RUNNING -> SUSPENDED -> remove    |
  |           stale socket -> listen                                                |
  |  loop:    accept -> read request -> dispatch -> write response -> close         |
  +------------------+---------------------------------------------+----------------+
                     |                                             |
                     v                                             v
  +-------------------------------------+        +---------------------------------------+
  |  store.blood                        |        |  runtime.blood  run_actor()           |
  |  <root>/meta/node.json              |        |  1. fidelity gate (F2/F3 request:     |
  |  <root>/actors/<name>/meta.json     |<-------|     degrade with degraded_count++     |
  |     ^ single commit point           | commit |     or fail with E_ADAPTER)           |
  |  <root>/actors/<name>/mailbox.json  |        |  2a. builtin:* -> actors.blood        |
  |  <root>/actors/<name>/workspace/    |        |      handle() in-process              |
  +-------------------------------------+        |  2b. process -> hemesandbox -> child  |
                                                 +-------------------+-------------------+
                                                                     |
                                             AAP v1 NDJSON over stdin/stdout (15 s per read)
                                                                     |
                                                 +-------------------v-------------------+
                                                 |  adapter process                      |
                                                 |  bin/hemesandbox --workspace <ws>     |
                                                 |    --memory-mb N --pids-max N         |
                                                 |    --seccomp basic -- <command...>    |
                                                 |  e.g. adapters/python_adapter.py      |
                                                 +---------------------------------------+
```

### Execution model

- One CLI command opens one connection and sends one RPC. The daemon accepts
  and handles connections one at a time, in a single thread.
- The daemon keeps no authoritative in-memory state: each request reloads
  `meta.json` / `mailbox.json` from the root, and each commit rewrites
  `meta.json`.
- No cell exists between commands. Built-in actors are plain function calls
  inside the daemon. A process adapter is spawned at the start of a run and shut
  down at the end of that run.
- `status` values written by the code: `SUSPENDED` (creation, end of run, error
  recording, recovery, `suspend` RPC) and `RUNNING` (from the start of a run
  until the end-of-run commit or an error). `CREATED` and `FAILED` exist only
  as string comparisons in metrics; nothing persists them.

### RPC wire protocol

- Transport: Unix domain stream socket at `<root>/hemerad.sock`; one request per
  connection; request and response are each one newline-terminated JSON object.
- Request fields: `id`, `method`, `name`, `manifest` (manifest JSON as a string),
  `kind`, `payload`, `flag` (`"json"` or `"inproc"`). The CLI sends `id: 1`; the
  daemon echoes `id`.
- Response fields: `id`, `ok`, `error`, `message`, `result`. `result` is always a
  string: human text, or embedded JSON for `--json` commands.
- Methods: `ping`, `actor.create`, `actor.list`, `actor.inspect`, `actor.send`,
  `actor.run`, `actor.resume`, `actor.suspend`, `actor.delete`, `workers.list`,
  `metrics`, `doctor`.
- Limits: request line up to 4 MiB (4,194,304 bytes; otherwise `E_BAD_REQUEST`
  `request too large` or `request is not valid JSON for the Hemera RPC schema`);
  the CLI stops reading a response after 64 MiB (67,108,864 bytes).
- No authentication and no peer-credential check: any process that can connect
  to the socket can issue any method.

### Built-in actors

Implemented as one pure function in `src/actors.blood`:
`handle(adapter, state, kind, payload) -> ActorReply { state, reply, file_name,
file_content }`. They run inside the daemon and never touch `hemesandbox`.

| Adapter | State string | Event kinds and replies | Workspace side effect |
|---|---|---|---|
| `builtin:notes` | `{"notes":[...]}` (`""` is treated as fresh; unreadable state falls back to fresh) | `add` with `{"text":"..."}` -> `{"added":"...","count":N}`; `list` -> the canonical state; `count` -> `{"count":N}`; `clear` -> state `{"notes":[]}`, reply is the new state. Malformed `add` payload -> `{"error":"invalid payload"}`; other kind -> `{"error":"unknown event kind"}`. | Every event, including error replies, rewrites `workspace/notes.json` with the canonical state (atomically) before the `meta.json` commit. |
| `builtin:counter` | `{"count":N}` | `inc` -> `{"count":N}`: blank payload, `{}` or no `by` adds 1; `{"by":K}` adds `K` for an integer `0 <= K <= 1,000,000,000`; overflow -> `{"error":"count overflow"}`. `get` -> `{"count":N}`. `reset` -> `{"count":0}`. Malformed payload -> `{"error":"invalid payload"}`; other kind -> `{"error":"unknown event kind"}`. | None. |
| `builtin:echo` | always `""` | Stateless: reply is the payload verbatim, the kind is ignored. | None. |

For built-ins, an error reply is an ordinary committed event: `last_reply`
becomes `{"error":"..."}`, the state is preserved (fresh notes/counter state is
materialised if it was `""`), `last_error` is not set, and `last_processed_seq`,
`events_processed` and `generation` still advance. There is no per-kind
validation at `send` time.

`hemesandbox` is located, in order: `$HEMERA_SANDBOX_BIN` if set and the path
exists; `bin/hemesandbox` relative to the daemon's working directory; then the
hard-coded `/mnt/c/Users/pator/Desktop/HEMERA/hemera/bin/hemesandbox`.

### Process adapters and AAP v1

For `adapter: "process"`, `run_actor` spawns the adapter per run:

```text
hemesandbox --workspace <root>/actors/<name>/workspace \
            --memory-mb <memory_mb> --pids-max <pids_max> \
            --seccomp basic -- <command tokens...>
```

If no sandbox binary is found, the run is refused with `last_error`
`hemesandbox not found; refusing to run a process adapter unsandboxed (set
HEMERA_ALLOW_UNSANDBOXED=1 only for development)` unless the daemon's
environment has `HEMERA_ALLOW_UNSANDBOXED=1`, in which case the command is
spawned directly with its working directory set to the workspace and no
namespaces, seccomp or rlimits. The adapter's stderr is discarded; its
environment is inherited from the daemon.

Inside the sandbox (`c/README.md` has the full contract): unprivileged user
namespace with uid/gid 0 mapped to the invoking user; fresh mount, PID, network,
UTS and IPC namespaces; private mount propagation; hostname `hemera-cell`; all
capabilities dropped plus `no_new_privs`; rlimits (`CORE=0`,
`NOFILE=min(1024,hard)`, `NPROC=pids_max`, `AS=memory_mb` when nonzero);
seccomp-bpf x86-64 allowlist `basic`; the adapter runs as PID 1 of its own PID
namespace; `PDEATHSIG(SIGKILL)` tears the cell down if the launcher dies. There
is no filesystem confinement: the workspace is only a working directory and the
adapter sees the host filesystem as the invoking user.

AAP v1 is newline-delimited JSON over the child's stdin/stdout, one message per
line, strictly sequential; every read has a 15 s timeout
(`ADAPTER_TIMEOUT_NS = 15_000_000_000` ns):

| Step | Direction | Message |
|---|---|---|
| 1 | adapter -> runtime | `{"t":"ready","name":"...","state_version":N}` |
| 2 | runtime -> adapter | `{"t":"restore","state":"<persisted state or empty>"}` |
| 3 | adapter -> runtime | `{"t":"restored"}` |
| 4 | runtime -> adapter | `{"t":"deliver","event":{"event_id":<id>,"seq":<seq>,"kind":"...","payload":"..."}}` (one per pending event, in order) |
| 5 | adapter -> runtime | `{"t":"ack","event_id":<id>,"reply":"...","state":"...","state_version":N}` (must be `t:"ack"` and echo `event_id`; the runtime commits `meta.json` after each accepted ack before delivering the next event) |
| 6 | runtime -> adapter | `{"t":"quiesce"}` |
| 7 | adapter -> runtime | `{"t":"checkpoint","state":"...","state_version":N}` (`t:"ack"` is also accepted; a non-empty `state` replaces the actor state) |
| 8 | runtime -> adapter | `{"t":"shutdown"}`, then stdin is closed and the child is waited for |

- The runtime never sends `hello`.
- On success, ack fields are applied as: `reply` -> `last_reply`, `state` ->
  `state`, `state_version` (if > 0), then `last_processed_seq = seq`,
  `events_processed += 1`, `generation += 1`, `last_error = ""`, commit.
- If `ack.error` is non-empty: `last_error` is stored and committed, the event
  counts as processed, but `last_processed_seq`, `state` and `last_reply` are
  not advanced. The mailbox is emptied at the end of any run that processed at
  least one event, so such an event is not redelivered. The bundled Python
  adapter never sets `ack.error`; it reports errors as `{"error":"..."}` inside
  `reply`, which are committed like normal replies.
- Any timeout, EOF, malformed line, unexpected `t`, or `event_id` mismatch
  aborts (kills) the child, records `last_error`, leaves the actor `SUSPENDED`,
  and fails the RPC with `E_ADAPTER`. Events already committed keep their
  `last_processed_seq` and `generation`; uncommitted events stay in the
  mailbox.
- Reference adapter: `adapters/python_adapter.py` (Python 3 standard library).
  State `{"count":N,"kv":{...}}` with canonical sorted-key JSON text; kinds
  `inc`, `put`, `get`; invalid payloads and unknown kinds are answered inside
  `reply`; `hello`, unknown messages and malformed lines are ignored; a bad
  `restore.state` falls back to fresh state. `hemesandbox` exit codes: 125
  setup error, 126 cannot exec, 127 program not found.

---

## Storage and durability

Data root layout (`<root>` is `--root`, `$HEMERA_HOME` or `~/.hemera`):

```text
<root>/
  hemerad.sock                 UDS listener (created by the daemon; stale file removed on next start)
  .hemerad.lock.lock           advisory lock file held by the running daemon (referred to as <root>/hemerad.lock in messages)
  meta/node.json               {"schema":1,"version":"0.1.0"}
  actors/<name>/
    meta.json                  actor record - the single commit point
    mailbox.json               JSON array of pending ActorEvent objects
    workspace/                 plain persistent directory (F1)
```

The directory name is the actor name, restricted to `[A-Za-z0-9._-]{1,64}`
starting with a letter, digit or `_`, so a name cannot contain a path separator
or traversal. `meta.json` holds the manifest fields, `status`, `generation`,
`next_seq`, `last_processed_seq`, `state`, `state_version`, `degraded_count`,
`last_error`, `last_reply`, counters (`events_processed`, `wake_count`,
`suspended_count`), timings (`last_wake_us`, `last_checkpoint_us`),
`state_bytes`, `workspace_bytes`, `created_ns`, `updated_ns`.

### Guarantees

- **Single commit point.** `meta.json` is written with
  `std.sys.Fs.write_atomic`, documented in `store.blood` as an atomic, fsynced
  temp-file-and-rename replace. `state`, `last_processed_seq`, `generation` and
  counters move together in that one replace. (The fsync implementation lives
  in the Blood 0.0.27 stdlib, not in this repository.)
- **Per-event commit.** Each event is committed before the next one is applied:
  handler result (or adapter ack) -> optional workspace file write -> advance
  `last_processed_seq`, `events_processed`, `generation` -> atomic replace of
  `meta.json`. A crash mid-run loses at most the in-flight event; earlier events
  stay committed.
- **Send durability.** `actor send` first saves `meta.json` with `next_seq`
  incremented, then atomically rewrites `mailbox.json`, and returns only after
  both. If the daemon dies between the two writes, the sequence number is
  consumed but no event is queued (a gap in `seq`).
- **At-least-once delivery for uncommitted events; dedupe by sequence.** On the
  next run, only events with `seq > last_processed_seq` are delivered. Events
  already committed are skipped even if they are still in `mailbox.json` (for
  example after a crash before the mailbox was emptied). The mailbox is
  rewritten to `[]` at the end of any run that processed at least one event.
- **Exactly-once effect on committed actor state.** State, `last_processed_seq`
  and `generation` advance together in one atomic replace.
- **Startup recovery.** Before listening, the daemon rewrites every actor whose
  stored status is `RUNNING` to `SUSPENDED`, sets `last_error` to `recovered
  after unclean shutdown`, and increments `suspended_count`; the number of such
  actors is logged as `recovered=<N>`. Normal runs always end by writing
  `SUSPENDED`.
- **One daemon per root.** Startup takes an exclusive lock; a second daemon on
  the same root exits 1 without removing the socket. After a crash the OS
  releases the lock, and the next daemon removes the stale socket and binds.
- **Final commit at end of run.** After the last event the run commits once more
  with `status: SUSPENDED`, `generation + 1`, `suspended_count + 1`,
  `state_bytes`, `last_wake_us`; then empties the mailbox and commits again with
  `last_checkpoint_us`. That is why two committed events take generation 1 -> 4
  and `hemera_checkpoints_total` shows `generation - 1 = 3`.

### Not guaranteed

- **No event history.** The mailbox is emptied after each run; committed events
  are deleted. There is no event log, outbox, effect journal, DLQ, retry
  (`max_attempts`), timer or schedule.
- **No exactly-once for external side effects.** If the daemon dies after an
  adapter performed an external effect but before its ack was committed, the
  event is redelivered on the next run and the effect can happen again. Handler
  logic must tolerate redelivery.
- **Workspace is not checkpointed.** `workspace/` is a plain directory that
  persists because nothing removes it (except `actor delete`). There is no
  snapshot, capture, restore, hash or rollback, and no workspace manifest. Only
  `builtin:notes` maintains a file there (`notes.json`, rewritten atomically
  before each of its meta commits). A process adapter may write anything in its
  workspace; those writes are not part of the event commit and can be ahead of
  or behind the committed state after a crash. `notes.json` is derived data and
  can likewise be newer than the last committed state; `meta.json` is the
  commit point.
- **No workspace size accounting.** `workspace_bytes` is initialised to 0 and
  never updated. `state_bytes` is set at the final suspend commit (and 0 at
  create), not per event.
- **No garbage collection or size limits** beyond the RPC line limits (4 MiB
  request / 64 MiB response).
- **No graceful shutdown.** No SIGTERM/SIGINT handler; a signal kills the
  process with default disposition. Socket file and lock file stay on disk until
  the next start.

---

## Fidelity ladder (status)

The manifest accepts four fidelity names; 0.1 implements only the first two.

| Level | Name | Meaning | Status in 0.1 |
|---|---|---|---|
| F0 | `logical` | Actor state as an opaque string committed in `meta.json` | Implemented for every actor. Built-ins produce it in-process; process adapters return it in `ack.state` / `checkpoint.state`. |
| F1 | `workspace` | Persistent per-actor directory `actors/<name>/workspace/` | Implemented as a plain persistent directory only. Created at `actor create`; handed to process adapters as their working directory; `builtin:notes` rewrites `workspace/notes.json` before each meta commit. No capture, snapshot, restore or verification. |
| F2 | `process` | Process-level checkpoint | Declared only. No backend. |
| F3 | `memory` | Memory snapshot | Declared only. No backend. |

How the fields are actually used:

- `fidelity_require` is validated at create (`logical`, `workspace`, `process`,
  `memory`; otherwise `E_MANIFEST`).
- `inspect` reports `fidelity_actual` as `logical` when `fidelity_require` is
  `logical`, and as `workspace` for every other stored requirement, including
  `process` and `memory`.
- The run-time gate applies only when `fidelity_require` is `process` or
  `memory`:
  - `on_degrade` is not `fail` **and** `fallback` is `logical` or `workspace`:
    the run proceeds, `degraded_count` is incremented by 1, and
    `hemera_degraded_resumes_total` grows.
  - `on_degrade` is `fail` **or** `fallback` is anything else: the run fails with
    `E_ADAPTER` and `last_error`
    `fidelity <level> unavailable: no F2/F3 backend registered; set
    on_degrade=notify and fallback=logical|workspace to allow degradation`.
    The actor stays `SUSPENDED`, `generation` and `events_processed` are
    unchanged, and the pending events remain in the mailbox (a later run after
    fixing the manifest fields can process them).
- `fidelity_prefer` is stored and never read. `on_degrade` is only compared
  against the exact string `fail`.
- `--inproc`, `idle_timeout_s`, `workspace` and the `schema` value have no
  behavioural effect beyond what is described above.

---

## Security and limitations

Sandbox internals and their limits are documented in `c/README.md`; the adapter
protocol in `adapters/README.md`. In short:

- **Prototype, single node, Linux x86-64 only.** ELF binary, x86-64 seccomp
  allowlist, and a hard-coded fallback sandbox path
  (`/mnt/c/Users/pator/Desktop/HEMERA/hemera/bin/hemesandbox`). No Windows or
  macOS build. Not production-ready and not hardened for hostile multi-tenancy.
- **No authentication or authorization on the RPC.** The socket file is the
  trust boundary. Any local process that can connect to `<root>/hemerad.sock`
  can inspect, send to, run and delete actors, and can create `process` actors
  with an arbitrary command line (subject only to the sandbox). The daemon does
  not check peer credentials. Create the data root with restrictive permissions
  if other local users exist (`mktemp -d` produces 0700).
- **The sandbox is process-class containment, not a filesystem jail.** No
  filesystem confinement: the adapter sees the host filesystem as the invoking
  user, and `--workspace` is only a `chdir`. No cgroups (rlimits only; RLIMIT_AS
  limits address space, not RSS; RLIMIT_NPROC is per-user accounting). The
  environment is inherited, including `PATH` and any secrets in the daemon's
  environment. `/proc` is the host's mount, so some entries describe host-wide
  objects. Seccomp is x86-64 only and filters syscall numbers plus `clone` flags,
  not paths or pointers. The adapter is PID 1 in its namespace, so unhandled
  termination signals sent from inside are ignored (killing `hemesandbox` tears
  the cell down via `PDEATHSIG`). Unprivileged user namespaces are required;
  otherwise `hemesandbox` fails with exit 125. `--no-sandbox` is a debug mode
  only.
- **Missing sandbox falls back only when explicitly allowed.** If no
  `hemesandbox` binary is found, process adapters are refused unless the daemon
  runs with `HEMERA_ALLOW_UNSANDBOXED=1`; that path spawns the command directly
  with no namespaces, seccomp or rlimits and is for development only.
- **Built-in actors are trusted in-process code.** `--inproc` is only a
  permission gate (`E_TRUSTED` unless the daemon was started with
  `--allow-trusted`); it does not select another execution mode.
- **Fidelity F2/F3 do not exist.** `process`/`memory` requirements either
  degrade to F0/F1 (`on_degrade` != `fail`, `fallback` in `logical|workspace`)
  or fail the run. See [Fidelity ladder](#fidelity-ladder-status).
- **Delivery semantics.** At-least-once for uncommitted events, exactly-once for
  committed actor state, no exactly-once for external side effects, no
  redelivery of events consumed with `ack.error` (see
  [Process adapters and AAP v1](#process-adapters-and-aap-v1)).
- **No concurrency, no scheduling.** One request at a time; a slow adapter (up
  to 15 s per protocol line) blocks every other client. `idle_timeout_s` is
  never used. `run`/`resume` are the only things that execute actor code, and
  there is no way to send an event and run in one command.
- **No graceful shutdown.** No signal handler; after a crash or kill the socket
  and lock file remain until the next start. Recovery only fixes the stored
  `status` (`RUNNING` -> `SUSPENDED`) and records `last_error`; it does not
  replay or roll back anything.
- **Status values.** Only `SUSPENDED` and (during a run) `RUNNING` are ever
  persisted. `workers list` and `metrics` still test for `CREATED`/`FAILED`,
  which are never written.
- **Stored but unused:** `idle_timeout_s`, `fidelity_prefer`, `workspace`
  (manifest boolean), `workspace_bytes`, `state_version` (carried, not
  interpreted), `schema` (only the actor id suffix).
- **Informational commands.** `doctor` checks file existence
  (`/sys/fs/cgroup/cgroup.controllers`, `/proc/self/ns/user`) and prints a
  static security-profile line; the daemon never uses cgroups. `workers list`
  is always empty in practice.

---

## Repository layout

```text
hemera/
  hemera                      built binary: Blood 0.0.27, ELF x86-64, stripped (~1.0 MB)
  package.blood               Blood package: name hemera, version 0.1.0, entry hemera.main
  src/
    main.blood                entry point: strips --root/--json, calls the CLI
    cli.blood                 CLI parsing, usage text, output, __adapter process
    client.blood              UDS client: connect retry, one request line, one response line
    daemon.blood              lock, recovery, listen loop, RPC dispatch, views, workers, metrics, doctor
    protocol.blood            Manifest, ActorEvent, ActorMeta, RpcRequest, RpcResponse, ActorView, MetricsCounts, RunResult
    store.blood               root layout, atomic meta/mailbox persistence, actor create/delete
    runtime.blood             run_actor: fidelity gate, builtin runner, process runner (AAP v1), recovery
    actors.blood              builtin:notes, builtin:counter, builtin:echo handlers
    actors_tests.blood        Blood unit tests for actors.blood
    util_tests.blood          Blood unit tests for util.blood
  c/
    README.md                 hemesandbox build, CLI, guarantees and limits
    hemesandbox.c             launcher CLI and process orchestration
    sandbox_ns.c/.h           user/mount/PID/net/UTS/IPC namespaces, uid/gid maps, hostname
    sandbox_policy.c/.h       rlimits, capability drop + no_new_privs, seccomp-bpf allowlist
    test_sandbox.sh           end-to-end sandbox test harness
  bin/
    hemesandbox               built sandbox launcher (C, ~26 KB)
  adapters/
    README.md                 AAP v1 reference (messages, state envelope, transcripts)
    python_adapter.py         dependency-free reference process adapter (python-kv)
    test_python_adapter.py    black-box adapter tests
  examples/
    README.md                 example walkthroughs
    notes.manifest.json       builtin:notes actor "notes"
    counter.manifest.json     builtin:counter actor "counter"
    python_kv.manifest.json   process actor "python-kv" (absolute command path for this checkout)
  scripts/
    build.sh                  idempotent build: blood build + blood-cc for bin/hemesandbox
    integration_test.sh       QA: built-in actors, CLI/JSON, workspace, errors, restart, sandbox checks
    crash_test.sh             QA: kill -9 recovery, exactly-once queued events, process adapter, sandbox probe
    bench.sh                  QA: latency/throughput/RSS benchmark, writes tests/bench-results.json
  tests/
    RESULTS.md                QA report: commands, pass/fail counts, benchmark table, findings
    bench-results.json        machine-readable benchmark output (written by scripts/bench.sh)
  docs/
    REFERENCE.md              implementation reference (CLI, RPC, storage, execution, AAP v1, sandbox)
```

---

## Tests and reproduction

Run from `hemera/` in WSL Ubuntu 24.04. The QA scripts (integration, crash and
bench) each create their own temporary data root under `/tmp`, start their own
daemon on that root, and clean up.

| Suite | Command | Notes |
|---|---|---|
| Python reference adapter | `python3 adapters/test_python_adapter.py` | 17 black-box tests, standard library only. Verified 17/17 passing while writing this file. |
| Sandbox launcher | `bash c/test_sandbox.sh` | End-to-end checks on `bin/hemesandbox` (namespaces, capabilities, rlimits, seccomp, exit codes). See `tests/RESULTS.md` for the current report. |
| Blood unit tests | `blood test --engine vm` (or `blood test` with Clang 16+) | Runs the tests in `src/actors_tests.blood` and `src/util_tests.blood` (26 tests; verified 26/26 with `--engine vm` in a scratch copy of `package.blood` + `src/`). Needs the Blood 0.0.27 toolchain; not run by `scripts/build.sh`. |
| Integration (QA) | `bash scripts/integration_test.sh` | Built-in actors, CLI/JSON shapes, workspace persistence, error paths, daemon restart, sandbox isolation, cleanup. |
| Crash/recovery (QA) | `bash scripts/crash_test.sh` | `kill -9` of the daemon, exactly-once delivery of queued events, Python adapter persistence and error paths, sandboxed-cell probe. |
| Benchmarks (QA) | `bash scripts/bench.sh` | Writes `tests/bench-results.json` (create latency, notes batch, rounds, Python adapter cold start, daemon RSS, binary sizes). |
| Build | `bash scripts/build.sh` | Rebuilds `./hemera` and `bin/hemesandbox` and smoke-checks both. |

`tests/RESULTS.md` is the QA workstream's report and the source of truth for
current pass/fail counts and benchmark numbers (at the time of writing: 149/149
integration checks, 117/117 crash checks, 49/49 benchmark checks, 17/17 adapter
tests, 88/88 sandbox-harness checks). Benchmark figures are in that report and
in `tests/bench-results.json`; they are not repeated here because they depend on
the host and load.

Manual reproduction of the basics is the [Quickstart](#quickstart-wsl-ubuntu-2404)
walkthrough above. The adapter can also be exercised without Hemera:

```bash
printf '%s\n' '{"t":"restore","state":""}' \
  '{"t":"deliver","event":{"event_id":1,"seq":1,"kind":"inc","payload":"{\"by\":2}"}}' \
  '{"t":"quiesce"}' '{"t":"shutdown"}' | ./hemera __adapter counter
```

---

## Companion documents

- [`docs/REFERENCE.md`](docs/REFERENCE.md) - implementation reference: CLI, RPC,
  data model, storage and commit protocol, execution semantics, built-in actors,
  AAP v1, `hemesandbox`, and deviations from the design documents.
- [`../docs/13-implementation-report.md`](../docs/13-implementation-report.md) -
  implementation report for the 0.1 prototype.
- [`tests/RESULTS.md`](tests/RESULTS.md) - QA results, benchmarks and findings.
- [`c/README.md`](c/README.md) - `hemesandbox` build, options, guarantees and
  limits.
- [`adapters/README.md`](adapters/README.md) - AAP v1 reference and transcripts.
- [`examples/README.md`](examples/README.md) - example manifests and walkthroughs
  (see the note under [Example manifests](#example-manifests)).

---

## Cross-platform compatibility (Windows / macOS)

Added after the initial Linux-only prototype. See `tests/PLATFORM_BENCHMARKS.md` for measurements and raw JSON.

| Platform | Transport | Process adapters | Isolation | How to build / test |
| --- | --- | --- | --- | --- |
| Linux x86-64 | UDS `<root>/hemerad.sock` (0600, peer-UID check) | `bin/hemesandbox` (namespaces, rlimits, caps drop, `no_new_privs`, seccomp-bpf + `prctl` filter, die-with-parent) | process class (not hardened multi-tenancy; no cgroup, no fs jail) | `scripts/build.sh`, `scripts/integration_test.sh`, `scripts/crash_test.sh`, `c/test_sandbox.sh` |
| Windows x86-64 | Loopback TCP `127.0.0.1:<ephemeral>`; `port:token` in `<root>/hemerad.addr`; token required on every RPC (`E_AUTH`) | Plain child process, cwd = actor workspace | **Compatibility mode - no kernel sandbox** (documented in `doctor`) | `scripts/build_windows.ps1` (Blood Windows + LLVM clang/lld + VS Build Tools), `scripts/test_windows.ps1` (**27/27 checks pass**) |
| macOS arm64 | UDS (same POSIX path as Linux; peer UID via `getpeereid`) | Plain child process, cwd = actor workspace | **Compatibility mode - no kernel sandbox** | `scripts/build_macos.sh`, `scripts/test_macos.sh` (provided; not run on macOS hardware in this environment; `macos-arm64` LLVM IR emission verified with Blood 0.0.27) |

Platform-specific behaviour:

- **Storage, actor semantics, fidelity gate, crash recovery, metrics and CLI are identical** on all three; only transport and process-adapter launching differ.
- `hemera doctor` reports `platform:`, `socket_present`, `tcp_addr_present`, `hemesandbox_present` and an explicit security profile (on Windows/macOS it states that adapter processes run in compatibility mode with NO kernel sandbox).
- Windows: the daemon creates the token file with `Fs.write` in the data root; the socket-less transport is loopback-only (no external interface). Token validation is tested (`wrong token -> E_AUTH`). Process-adapter commands are split on spaces (no quoting) as on Linux; use `python`/`py` on PATH rather than a path containing spaces.
- macOS: same Unix-socket code path validated on Linux; NO sandbox launcher is built on macOS, so `hemesandbox`-specific behaviour does not apply. Not executed on macOS hardware here.
- Benchmarks: `python3 scripts/bench_portable.py --label linux --out tests/bench-results-linux.json` (and `--label windows`, `--label macos`) - stdlib-only, runs on all three; results and comparison in `tests/PLATFORM_BENCHMARKS.md`.

---

## Optimization round (final build): from 2.26 ms to ~0.11 ms per durable event

After the first baseline comparison, the store was changed from full-file rewrites to an **append-only journal + write-ahead mailbox log + group commit**:

- `actor send` appends one fdatasync'd line to `actors/<name>/mailbox.log` (no meta.json rewrite).
- Per-event commits append to `actors/<name>/journal.log` without syncing inside a run; a single synced final commit in `finish_run` flushes them all (events are already durable in the mailbox, so a crash mid-run replays safely).
- `meta.json` is refreshed at quiesce as a fast atomic snapshot; the journal is the durable truth (`commit_seq` orders snapshot vs journal).

Measured on the same machine (Linux WSL2, `scripts/bench_compare.py` / `bench_portable.py`):

| Metric | Before | Final |
| --- | ---: | ---: |
| Notes batch run, 200 events (wall) | 476 ms (420 ev/s) | **22.0 ms (9,083 ev/s)** |
| Durable commit per event (batch) | 2.26 ms | **0.109-0.132 ms** |
| Single-event wake p50 / checkpoint p50 | 1.83 / 3.50 ms | **0.093 / 1.111 ms** |
| Windows native batch run, 200 events | 1,049 ms (191 ev/s) | **281.4 ms (711 ev/s)** |
| vs Python resident SQLite WAL+FULL (0.93 ms/event) | ~2.5x slower | **7-8.5x faster** (batch) |
| vs Python fsync JSON (1.84 ms/event) | ~1.2x slower | **~15x faster** |
| vs Python spawn-per-event (19.6 ms/event) | 8.9x faster | **~150-180x faster** |

Crash-mid-run test: `kill -9` daemon at 382/800 events -> restart -> 418 pending replayed -> 800 unique notes, second run processes 0. All suites re-verified (Linux 149/149, 117/117, 49/49, 88/88, 17/17, 26/26; Windows 27/27). Full comparison: `tests/COMPARISON.md`; cross-platform table: `tests/PLATFORM_BENCHMARKS.md`.

---

## 100,000-event results (final build)

`scripts/bench_100k.py` (raw data `tests/bench-100k-linux.json`, report `tests/BENCHMARK_100K.md`):

| Scenario (100k events) | Bulk send | One `run` | Verification |
| --- | ---: | ---: | --- |
| counter `inc` x100k | 47.0 ms (2.13M/s) | **28.1 ms (3.56M/s)** | count=100000, rerun 0, +1 event -> 100005 |
| notes `add` x100k (1.4 MB state) | 69.3 ms (1.44M/s) | **46.0 ms (2.18M/s)** | 100k unique in order; list reply 1.4 MB |
| counter 100k, `kill -9` before run | 47.8 ms | 35.6 ms after restart | count=100000 exactly once |

Added `actor send-batch <name> --file events.tsv`, `actors.apply_batch` (single decode/encode per batch), one synced commit per run, sequence fast-paths, reply cap 64 KiB, journal compaction for large states and mailbox truncation after committed runs (counter data dir 8.8 MB -> 2.2 KB; notes 15.1 -> 4.6 MB). Post-100k portable numbers: Linux 33,641 ev/s batch / 10 us wake / 1.066 ms checkpoint; Windows 11,055 ev/s batch / 29.5 us wake / 1.605 ms checkpoint. See `tests/COMPARISON.md` section 4 for ratios vs Python baselines.

## Batch multi-actor API (final round)

- hemera actors create-batch <prefix> --count N [--adapter builtin:counter|builtin:notes|builtin:echo] (RPC ctors.create_batch): create many builtin actors in one call.
- hemera actors send-batch <file> (RPC ctors.send_batch): enqueue lines ctor<TAB>kind<TAB>payload for many actors in one call.
- hemera run-all (RPC ctors.run_batch): run every actor with pending events in one call.
- Large-state journal compaction after the atomic snapshot cuts the notes_10k data dir from 622 KB to 301 KB.
- 10k results: 100-actor create 24 ms Linux / 180 ms Windows; multi send 281 / 394 ms; multi run 117 / 334 ms; counter run 10.5 / 21.6 ms; notes 11.1 / 23.4 ms; adapter batch 156 / 150 ms. All correct=true. Report: 	ests/BENCHMARK_10K.md (Update 2).

## Warm adapter pool (Linux, final round)

- `adapters/adapter_pool.py` + `bin/hemepool` (C shim): daemon starts a per-root broker whose lifetime is tied to the daemon via `pidfd_open`; process adapters reuse warm sandboxed workers across runs (same sandbox flags), `shutdown` returns the worker to the pool, crash/abort discards it. Disable with `HEMERA_DISABLE_ADAPTER_POOL=1`.
- Daemon self-migrates into the user systemd cgroup slice once on Linux (`systemd-run --user --scope`), avoiding per-spawn cgroup re-exec; disable with `HEMERA_DISABLE_CGROUP_REEXEC=1`.
- 10k Linux: adapter cold 119.2 ms, warm second batch 63.0 ms (158.6k ev/s), 1-event warm wake 1.2-1.6 ms; counter 8.5 ms (1.18M ev/s); notes 9.8 ms; multi run-all 95.8 ms (104k ev/s). Windows: counter 17.4 ms, notes 20.9 ms, adapter 148.7 ms (pool is Linux-only). See `tests/BENCHMARK_10K.md` Update 3.

## Round 17 - Windows pool + outbox/DLQ/timers

- Windows warm pool via TCP loopback (`adapter-pool.addr` token, `bin/hemepool.exe` shim, broker supervised by daemon PID watcher); Linux unchanged UDS pool. Warm 10k second batch: Linux 62.0 ms (161k ev/s), Windows 89.6 ms (112k ev/s).
- Outbox: `emit` event kind in builtin/Python adapters -> durable `outbox.log` (`actor outbox <name> [--clear]`).
- DLQ: `actor deadletter <name>` moves pending failed events to `dlq.log`; `actor dlq <name> [--clear]`.
- Timers: `actor schedule <name> --delay-ms N [--kind K] [--payload P]`, `actor timers <name>`, `tick [--run]`; due timers also fire at the start of each daemon RPC.
- Final 10k Linux: counter 8.9 ms (1.12M ev/s), notes 10.2 ms (983k), adapter cold 130.4 ms / warm 62.0 ms, multi create 22.8 / send 277.8 / run 113.6 ms. Windows: counter 19.5 ms, notes 22.5 ms, adapter cold 205.7 / warm 89.6 ms, multi 333.5 ms. All suites green.

## Round 18 - F2, OIDC, streaming, read-jail, dedupe, background timers, replication

- **F2**: `--fidelity process` works for builtins and cooperative AAP adapters (state via quiesce/restore; kill -9 verified). **F3 memory** explicitly refused/degraded (needs CRIU/root/VM).
- **Auth/OIDC**: `<root>/auth.token` static bearer plus `<root>/auth.oidc.json` EdDSA Ed25519 JWT validation (alg/iss/aud/exp/signature); client auto-token from `HEMERA_AUTH_TOKEN` or auth.token.
- **Streaming replies**: >256 KiB replies sent as `__HEMERA_CHUNKED__ <n> <bytes>` + base64 48 KiB chunk lines; client reassembles (300 KB verified). Requests still 4 MiB line cap.
- **Read-jail (Linux)**: `hemesandbox --read-jail --read-allow PATH`; runtime enables by default (`HEMERA_READ_JAIL=0` opt-out); `c/test_read_jail.sh` 8/8.
- **Blob dedupe**: states >4096 B stored once in `<root>/blobs/<sha256>` (`state_blob` in meta/journal); notes_10k data dir 282,412 B.
- **Background timers**: broker thread scans timers.json and calls `actors.tick`, firing timers on an idle daemon.
- **Replication**: `<root>/replica.addr` -> durable `repl.log` forwarded by broker to standby daemon; `replica status` (pending/acked); manual failover verified. Async only, no auto election/quorum.
- Tests: `scripts/test_advanced.sh` 21/21; all previous suites green; 10k Linux/Windows all correct (see `tests/BENCHMARK_10K.md` Update 5).
- Remaining gaps: F3 memory snapshot, Windows AppContainer/FS jail, macOS untested, OCI/network/volumes, auto-HA, OIDC RS256/JWKS discovery, blob GC, request streaming.

## Audit round additions (30 Dec 2026)

- Idempotent outbox: deterministic effect ids and keys (actor:event_seq:index), replay dedupe, ctor outbox <name> --ack <id>, status pending/done stored in outbox.ack.
- Integrity verification: hemera verify [--json] (RPC admin.verify) checks meta, journal, mailbox, timers, outbox, dlq JSON and SHA-256 blob hashes.
- Python SDK: sdk/python/hemera_sdk.py (UDS/TCP transport, auth, chunked requests/replies, actors, batches, timers, outbox ack, DLQ, GC, verify, metrics, doctor); tests sdk/python/test_sdk.py 15/15.
- Audit response and module-level roadmap: docs/15-audit-response.md (maps all 15 audit items, implemented vs partial vs blocked, next phases for Raft, scheduler, tenants, secrets, SDKs, ops).

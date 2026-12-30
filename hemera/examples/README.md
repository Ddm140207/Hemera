# Hemera examples

Three actor manifests for the Hemera 0.1 prototype, runnable from `hemera/` (the directory that contains `examples/`) with the daemon running on the same data root:

```bash
export PATH="$PWD:$PATH"          # optional: so `hemera` resolves without ./
./scripts/build.sh                # in WSL; or: blood build  (hemera already checked in)
export R=/tmp/hemera-demo
./hemera --root $R init
./hemera --root $R daemon &       # foreground daemon in the background; kill it when done
```

Global flags `--root DIR` and `--json` can appear anywhere on the command line.

| Manifest | Actor | Adapter | Shows |
|---|---|---|---|
| `notes.manifest.json` | `notes` | `builtin:notes` | Stateful notes list; mirrors state to `workspace/notes.json` |
| `counter.manifest.json` | `counter` | `builtin:counter` | Minimal counter (`inc`, `get`, `reset`) |
| `python_kv.manifest.json` | `python-kv` | `process` → `adapters/python_adapter.py` | Polyglot actor speaking AAP v1 over stdio |

All three manifests use the same twelve keys:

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

| Field | Meaning in the prototype |
|---|---|
| `schema` | Manifest format version; `1` (not enforced beyond validation of known keys). |
| `name` | Actor name; must match the `<name>` given to `actor create` when present. |
| `adapter` | `builtin:notes`, `builtin:counter`, `builtin:echo`, or `process` (with a non-empty `command`). |
| `command` | For `process`: executable plus arguments, split on spaces (no quoting or shell). |
| `fidelity_require` | `logical`, `workspace`, `process` or `memory`. The prototype implements `logical` and `workspace`; `process`/`memory` have no backend. |
| `fidelity_prefer` | Stored; advisory only in the prototype. |
| `fallback` | Must be `logical` or `workspace` for a `process`/`memory` requirement to be allowed to degrade. |
| `on_degrade` | For an unavailable `process`/`memory` requirement: `fail` refuses to run (`E_ADAPTER`, pending event kept); `notify` runs at workspace fidelity and increments `degraded_count`. `silent` behaves like `notify`. |
| `idle_timeout_s` | Stored for the future scheduler; **not enforced** in 0.1. Actors are suspended between commands by construction (no cell exists when idle). |
| `memory_mb` | Passed to `hemesandbox --memory-mb` (RLIMIT_AS) for process adapters; ignored for built-ins. |
| `pids_max` | Passed to `hemesandbox --pids-max` (RLIMIT_NPROC) for process adapters; ignored for built-ins. |
| `workspace` | Whether the actor gets `actors/<name>/workspace/` (always created in 0.1). Built-in `notes` mirrors its state to `workspace/notes.json`; the runtime does not read workspace files back. |

See `hemera/docs/REFERENCE.md` for exact CLI output, JSON shapes and the RPC/AAP protocols.

## 1. Notes (`builtin:notes`)

State: `{"notes":[...]}` (fresh: `{"notes":[]}`), persisted in `meta.json` after every event. Every notes event also rewrites `actors/notes/workspace/notes.json` with the canonical state.

| `--kind` | `--payload` | Reply (`last_reply`) | Effect |
|---|---|---|---|
| `add` | `{"text":"..."}` | `{"added":"...","count":N}` | Appends text |
| `list` | ignored | `{"notes":[...]}` | None |
| `count` | ignored | `{"count":N}` | None |
| `clear` | ignored | `{"notes":[]}` | Empties notes |

Invalid `add` payloads and unknown kinds reply `{"error":"..."}` and leave state unchanged.

```bash
./hemera --root $R actor create notes -f examples/notes.manifest.json
./hemera --root $R actor send notes --kind add --payload '{"text":"remember the milk"}'
./hemera --root $R actor send notes --kind add --payload '{"text":"buy blood oranges"}'
./hemera --root $R actor run notes          # reply: {"added":"buy blood oranges","count":2}
./hemera --root $R actor inspect notes      # last_reply, state_bytes, generation, status SUSPENDED
./hemera --root $R actor send notes --kind list
./hemera --root $R actor run notes          # reply: {"notes":["remember the milk","buy blood oranges"]}
cat $R/actors/notes/workspace/notes.json    # mirrors the same state
./hemera --root $R actor suspend notes      # idempotent
./hemera --root $R actor resume notes       # processes any pending events, restores state from meta.json

# Crash check: queued events survive a hard daemon kill
./hemera --root $R actor send notes --kind count
pkill -9 -f "hemera --root $R daemon"; sleep 0.2
./hemera --root $R daemon &
./hemera --root $R actor run notes          # reply: {"count":2}
```

## 2. Counter (`builtin:counter`)

State: `{"count":N}` (fresh: `0`).

| `--kind` | `--payload` | Reply | Effect |
|---|---|---|---|
| `inc` | omitted/blank/`{}` → +1; `{"by":K}` with integer `0 <= K <= 1,000,000,000` → +K | `{"count":N}` | Adds `by` (overflow replies `{"error":"count overflow"}`) |
| `get` | ignored | `{"count":N}` | None |
| `reset` | ignored | `{"count":0}` | Resets |

```bash
./hemera --root $R actor create counter -f examples/counter.manifest.json
./hemera --root $R actor send counter --kind inc --payload '{"by":7}'
./hemera --root $R actor send counter --kind inc
./hemera --root $R actor run counter        # reply {"count":8}
./hemera --root $R actor resume counter     # pending get? send one first to see restored state
./hemera --root $R actor send counter --kind get
./hemera --root $R actor run counter        # reply {"count":8} after a fresh resume
```

## 3. Python KV (`process` adapter)

`python_kv.manifest.json` launches the dependency-free reference adapter `adapters/python_adapter.py` through `bin/hemesandbox`. **The shipped `command` contains the absolute path of this checkout**; change it if the repository moves:

```json
"command": "python3 /mnt/c/Users/pator/Desktop/HEMERA/hemera/adapters/python_adapter.py"
```

The command is split on spaces; `python3` must be on `PATH`. State is `{"count":N,"kv":{...}}`; the runtime persists the state string returned in each `ack.state`, restores it in a fresh adapter process on the next run, and checkpoints on quiesce. See `adapters/README.md` for the AAP v1 protocol and `adapters/test_python_adapter.py` for the unit suite (17 tests).

| `--kind` | `--payload` | Reply |
|---|---|---|
| `inc` | omitted/blank/`{}` → +1; `{"by":K}` (integer K ≥ 0) | `{"count":N,"value":null}` (value is the last touched value) |
| `put` | `{"key":"k","value":<any JSON>}` | `{"count":N,"value":<stored>}` |
| `get` | `{"key":"k"}` | `{"count":N,"value":<value or null>}` |
| other/invalid | — | `{"error":"..."}`, state unchanged |

```bash
./hemera --root $R actor create python-kv -f examples/python_kv.manifest.json
./hemera --root $R actor send python-kv --kind inc
./hemera --root $R actor send python-kv --kind inc --payload '{"by":5}'
./hemera --root $R actor send python-kv --kind put --payload '{"key":"greeting","value":"hola"}'
./hemera --root $R actor run python-kv      # ~35-40 ms cold Python cell; reply mentions count 6 / "hola"
./hemera --root $R actor inspect python-kv  # last_reply, wake_us, state_bytes
./hemera --root $R actor send python-kv --kind get --payload '{"key":"greeting"}'
./hemera --root $R actor run python-kv      # fresh process restored from checkpoint -> {"count":6,"value":"hola"}

# Exercise the adapter without Hemera:
printf '%s\n' \
  '{"t":"restore","state":""}' \
  '{"t":"deliver","event":{"event_id":1,"seq":1,"kind":"inc","payload":""}}' \
  '{"t":"quiesce"}' \
  '{"t":"shutdown"}' \
  | python3 adapters/python_adapter.py
```

Without `bin/hemesandbox` the runtime refuses to run process adapters unless `HEMERA_ALLOW_UNSANDBOXED=1` is set (development only). `hemesandbox` provides namespaces, rlimits, capability drop and a seccomp allowlist; it is **not** a filesystem jail and not hardened multi-tenancy (see `c/README.md`).

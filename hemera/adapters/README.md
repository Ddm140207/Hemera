# Hemera Actor Adapters — AAP v1 (newline-delimited JSON)

This directory contains the reference **process adapter** for Hemera 0.1: a
dependency-free Python 3 actor named `python-kv` that speaks the **Actor
Adapter Protocol (AAP) v1** over stdin/stdout, plus its test suite.

- `python_adapter.py` — the adapter (standard library only, Python 3.8+;
  developed and tested on Python 3.12).
- `test_python_adapter.py` — black-box tests that spawn real adapter
  subprocesses (standard library only).

The Python adapter is an **F0 (adapter checkpoint) + F1 (workspace)** actor:
its `state` string is the F0 checkpoint owned by the adapter, while workspace
capture/restore (F1) is provided by the runtime around it. The adapter itself
keeps no files on disk, so all of its durable state lives in the state string
that the runtime persists verbatim.

> **Protocol variant note.** This document specifies the newline-delimited JSON
> variant of AAP v1 that Hemera 0.1 actually implements (adapter announces
> `ready` on startup, state travels as a JSON *string* field, unknown message
> types are ignored). Section 12.3 of `docs/06-architecture.md` sketches an
> older length-prefixed variant (`state_b64`, explicit `hello`/`error` frames);
> where the two differ, this README and `python_adapter.py` are authoritative
> for 0.1.

## 1. Transport

- **Framing:** newline-delimited JSON (NDJSON). Exactly one compact JSON object
  per line, terminated by `\n`. No embedded newlines inside a line; JSON string
  fields escape any newlines they contain.
- **Encoding:** UTF-8 on both stdin and stdout. The adapter reconfigures its
  streams to UTF-8 explicitly (`encoding="utf-8"`, `newline="\n"`) so a `C`
  locale (e.g. `LC_ALL=C` inside a cell) never breaks non-ASCII text. Output is
  emitted as raw UTF-8 (`ensure_ascii=False`), never as `\uXXXX` escapes.
- **Serialization:** compact JSON — separators `,` and `:` with no spaces.
- **stdout is reserved for protocol lines.** Diagnostics go to stderr only.
  The adapter flushes stdout after every line, so the runtime can read each
  reply as soon as it is produced.
- **Line parsing:** blank/whitespace-only lines are skipped. A line that is not
  valid JSON, or whose JSON value is not an object, is logged to stderr and
  ignored; the adapter never crashes or exits because of bad input.
- **Ordering:** events are delivered and acknowledged one at a time, strictly
  in order.

## 2. Lifecycle and startup

1. The runtime spawns the adapter (for `adapter: "process"`, via the manifest's
   `command`).
2. **Immediately on startup, without waiting for any input**, the adapter
   writes and flushes its `ready` line:
   `{"t":"ready","name":"python-kv","state_version":1}`
3. The runtime sends `restore` with the previously persisted state, or `""`
   for a fresh actor; the adapter answers `restored`.
4. The runtime sends zero or more `deliver` messages; each gets exactly one
   `ack`.
5. The runtime sends `quiesce`; the adapter answers `checkpoint`.
6. The runtime sends `shutdown`; the adapter exits with status 0.

Closing stdin (EOF) is also treated as a clean stop: the adapter exits 0. A
crash or forced kill of the adapter is transparent to state integrity because
the runtime only commits state it has received in an `ack` or `checkpoint`.

## 3. State envelope and version

- **State version:** `1`. It is advertised in `ready` and `checkpoint` and is
  unchanged by events.
- **State shape:** a JSON object with exactly two members:
  `{"count": <non-negative integer>, "kv": {<string>: <any JSON value>}}`.
  Fresh state is `{"count":0,"kv":{}}`.
- **Canonical state text:** `json.dumps(state, sort_keys=True, separators=(",", ":"), ensure_ascii=False)`.
  That is: compact, no spaces, keys sorted recursively at every nesting level
  (including inside values stored in `kv`), raw UTF-8. Canonical text is a
  fixed point: restoring a canonical state and re-serializing it yields the
  identical string, so unchanged state compares byte-for-byte equal across
  checkpoints.
- **Envelope:** protocol messages carry state as a **string field**:
  - `ack.state` — the full canonical state text after the event (or the
    unchanged canonical state on an error).
  - `checkpoint.state` — the canonical state text at quiesce time.
  - `restore.state` — the exact string the runtime received earlier (or `""`).

## 4. Messages

All protocol lines are JSON objects with a string field `t` identifying the
message type.

### 4.1 Adapter → Runtime: `ready`

Sent once, immediately at startup, before reading stdin.

```json
{"t":"ready","name":"python-kv","state_version":1}
```

| Field | Type | Meaning |
|---|---|---|
| `t` | string | `"ready"` |
| `name` | string | Adapter name: `"python-kv"` |
| `state_version` | integer | State envelope version: `1` |

There is no reply to `ready`.

### 4.2 Runtime → Adapter: `hello`

```json
{"t":"hello","protocol":1,"actor_id":"...","state_version":1}
```

Accepted and **ignored**, with no reply on stdout. `ready` was already sent at
startup, so `hello` is only a forward-compatibility handshake; any extra fields
are ignored.

### 4.3 Runtime → Adapter: `restore` → Adapter → Runtime: `restored`

```json
{"t":"restore","state":"{\"count\":6,\"kv\":{\"greeting\":\"hola 🥛\"}}"}
```

```json
{"t":"restored"}
```

- `state` is a JSON **string** containing the previously persisted state text.
- `""`, a missing `state` field, or `null` all mean **fresh state**
  (`{"count":0,"kv":{}}`).
- The string is validated as JSON: it must parse to an object with a
  non-negative integer `count` (booleans like `true` are rejected even though
  `bool` subclasses `int` in Python) and a `kv` object whose keys are strings.
  `NaN`/`Infinity` and trailing garbage are rejected.
- If validation fails for any reason, the adapter logs a note to stderr, falls
  back to **fresh state**, and still replies `{"t":"restored"}`. It never
  crashes or sends an error frame for a bad restore.
- The reply is exactly `{"t":"restored"}` (no state echoed).

### 4.4 Runtime → Adapter: `deliver` → Adapter → Runtime: `ack`

```json
{"t":"deliver","event":{"event_id":7,"seq":7,"kind":"put","payload":"{\"key\":\"k\",\"value\":\"v\"}"}}
```

```json
{"t":"ack","event_id":7,"reply":"{\"count\":6,\"value\":\"v\"}","state":"{\"count\":6,\"kv\":{\"k\":\"v\"}}"}
```

| Field in `event` | Type | Meaning |
|---|---|---|
| `event_id` | integer | Durable event id; echoed in the ack. |
| `seq` | integer | Per-actor sequence number (informational; not echoed). |
| `kind` | string | Event kind: `inc`, `put`, or `get`. |
| `payload` | string (normally) | JSON text. An already-decoded JSON value is also accepted. Missing or `null` is treated like an empty payload. |

Every `deliver` produces **exactly one** `ack` line:

| Field | Type | Meaning |
|---|---|---|
| `t` | string | `"ack"` |
| `event_id` | integer or null | `event.event_id` as given; `null` if the event object itself is missing/not an object. |
| `reply` | string | Compact JSON text: the handler reply (e.g. `{"count":6,"value":"v"}`) or an error object (e.g. `{"error":"invalid payload"}`). |
| `state` | string | Canonical state text **after** the event; on any error, the unchanged canonical current state. |

- Successful events update the state; the runtime should persist `ack.state`
  verbatim.
- Error replies are still acks: `state` is the canonical current state with the
  failed event not applied, and `event_id` is still echoed so the runtime can
  correlate and commit (or dead-letter) the event.
- **Unknown kind check happens before payload validation**: an unrecognized
  `kind` yields `{"error":"unknown event kind"}` even if the payload is also
  malformed. A missing or non-string `kind` is a malformed event and yields
  `{"error":"invalid payload"}`.

### 4.5 Runtime → Adapter: `quiesce` → Adapter → Runtime: `checkpoint`

```json
{"t":"quiesce"}
```

```json
{"t":"checkpoint","state":"{\"count\":6,\"kv\":{\"greeting\":\"hola 🥛\"}}","state_version":1}
```

- `quiesce` means no more events will be delivered in this cell run.
- `state` is the full canonical state text as a string; `state_version` is `1`.
- `quiesce` does not mutate state and is idempotent: repeated `quiesce`
  requests return the identical checkpoint line.

### 4.6 Runtime → Adapter: `shutdown`

```json
{"t":"shutdown"}
```

- No reply line. The adapter flushes stdout and exits immediately with status
  code `0`. Nothing is saved at shutdown; the last committed state is whatever
  was returned in the most recent `ack.state` / `checkpoint.state`.

### 4.7 Unknown, malformed, and error handling

- **Unknown message type** (any `t` not listed above): logged to stderr and
  ignored; no reply. This keeps the adapter forward-compatible with future
  runtime messages.
- **Malformed line** (invalid JSON) or non-object JSON line: logged to stderr
  and ignored; the adapter continues with the next line.
- **Bad `deliver` event or payload**: never a crash, never a dropped ack. The
  reply is one of:
  - `{"error":"invalid payload"}`
  - `{"error":"unknown event kind"}`
- **No `{"t":"error"}` frame is emitted by this adapter.** Errors are reported
  inside the ack's `reply` string (and `restore` failures are absorbed as a
  fresh state plus `restored`). The only unsolicited output the adapter ever
  produces is the startup `ready` line.
- Diagnostics on stderr are prefixed `python-kv:` and are off the protocol
  channel; the runtime may capture or ignore them.

## 5. Event kinds

`payload` is normally a JSON **string** that itself parses to a JSON object.
If the incoming `payload` field is already a JSON object, the adapter accepts
it directly. Payloads that are neither (or fail to parse) are invalid, except
where `inc` treats absent/empty/`null` payloads as defaults.

| `kind` | Payload | Success reply | State effect |
|---|---|---|---|
| `inc` | optional; absent, `""`, whitespace, `null`, or `{}` / object without `by` → `by = 1`. Otherwise an object whose `by` is a JSON integer `>= 0` (booleans, floats, strings, negative numbers rejected). | `{"count":<count>,"value":null}` | `count += by`; `kv` unchanged. |
| `put` | `{"key":"<string>","value":<any JSON value>}` — `key` must be a string, the `value` member must be present (`null` is a valid value). Extra members are ignored. | `{"count":<count>,"value":<stored value>}` | `kv[key] = value` (insert or overwrite). |
| `get` | `{"key":"<string>"}`. Extra members are ignored. | `{"count":<count>,"value":<kv[key] or null if absent>}` | None. `get` never creates a key. |

Notes:

- `value` in `put` may be any JSON value: string, integer, float, boolean,
  `null`, array, or object — including nested and mixed structures. It is
  stored and returned by identity of JSON value, and canonical state sorts
  object keys inside stored values too.
- `by = 0` is valid and leaves `count` unchanged.
- `count` is always a non-negative integer; `inc` is the only kind that
  modifies it.
- Error replies (inside `ack.reply`):

  | Situation | `reply` string |
  |---|---|
  | Malformed JSON payload, non-object payload, missing/wrong-typed fields, invalid `by`, missing `value` in `put`, missing/invalid `key`, malformed event (missing/non-object `event`, missing/non-string/empty `kind`) | `{"error":"invalid payload"}` |
  | `kind` is a non-empty string other than `inc`, `put`, `get` (checked before payload parsing) | `{"error":"unknown event kind"}` |

## 6. Persistence semantics

- After each event, the runtime should persist `ack.state` **verbatim** as the
  actor's committed state. On the next cell run (or after a daemon crash) the
  runtime starts a fresh adapter process and sends that exact string in
  `restore.state`.
- At `quiesce`, `checkpoint.state` is the same canonical text (equal to the
  last successful `ack.state`, or to the restored state if no event changed
  it) and is what the runtime commits as the checkpoint.
- The runtime never sends individual events again after a committed ack; the
  adapter's dedupe story is simply that it applies each delivered event once.
  At-least-once redelivery of uncommitted events (after a crash before commit)
  is safe for `get` and for `put` of the same value; `inc` is not idempotent,
  so the runtime must only redeliver events whose ack was not committed.
- If the persisted state is ever unreadable/corrupt, `restore` falls back to
  fresh state and reports `restored`; the adapter does not keep a second copy.

## 7. Running the adapter and the tests

The adapter is a normal stdin/stdout program; it needs no arguments, no
third-party packages, and no installation.

```bash
# From the repository root (hemera/):
python3 adapters/python_adapter.py            # interactive: type JSON lines, Ctrl-D to end

# Run the test suite (from adapters/ or anywhere; paths resolve from the test file):
cd adapters
python3 test_python_adapter.py
# or: python3 /path/to/hemera/adapters/test_python_adapter.py
```

The tests spawn the adapter with `sys.executable`, use a reader thread with a
timeout so a hung adapter fails instead of blocking, print one `PASS <name>` /
`FAIL <name>` line per test, and end with `RESULT: N/N tests passed`. The
process exits 0 only if every test passes.

The suite covers: startup `ready`, ignored `hello`, empty `restore`, `inc`
defaults and `by`, `put`/`get` (including missing keys), Unicode round-trips
(also under `LC_ALL=C` with ASCII stdio requested), every JSON value type
round-tripping through `put`/`get`, invalid payloads leaving the state byte-for-
byte unchanged, unknown kinds, malformed events, `quiesce` checkpoints,
restart/restore round-trips across two processes, invalid `restore` fallback to
fresh state, ignored malformed/unknown messages, and clean `shutdown`/EOF exit
with code 0.

## 8. Worked example transcript

The following is real output captured by piping the input files into
`python3 adapters/python_adapter.py` under `LC_ALL=C`. Each line shown is one
newline-terminated frame.

### Session 1 — fresh actor, five events, checkpoint

Input lines written to the adapter's stdin:

```text
{"t":"hello","protocol":1,"actor_id":"py-kv-example","state_version":1}
{"t":"restore","state":""}
{"t":"deliver","event":{"event_id":1,"seq":1,"kind":"inc","payload":""}}
{"t":"deliver","event":{"event_id":2,"seq":2,"kind":"inc","payload":"{\"by\":5}"}}
{"t":"deliver","event":{"event_id":3,"seq":3,"kind":"put","payload":"{\"key\":\"greeting\",\"value\":\"hola 🥛\"}"}}
{"t":"deliver","event":{"event_id":4,"seq":4,"kind":"get","payload":"{\"key\":\"greeting\"}"}}
{"t":"deliver","event":{"event_id":5,"seq":5,"kind":"get","payload":"{\"key\":\"missing\"}"}}
{"t":"quiesce"}
{"t":"shutdown"}
```

Adapter stdout (exit code 0; nothing on stderr):

```text
{"t":"ready","name":"python-kv","state_version":1}
{"t":"restored"}
{"t":"ack","event_id":1,"reply":"{\"count\":1,\"value\":null}","state":"{\"count\":1,\"kv\":{}}"}
{"t":"ack","event_id":2,"reply":"{\"count\":6,\"value\":null}","state":"{\"count\":6,\"kv\":{}}"}
{"t":"ack","event_id":3,"reply":"{\"count\":6,\"value\":\"hola 🥛\"}","state":"{\"count\":6,\"kv\":{\"greeting\":\"hola 🥛\"}}"}
{"t":"ack","event_id":4,"reply":"{\"count\":6,\"value\":\"hola 🥛\"}","state":"{\"count\":6,\"kv\":{\"greeting\":\"hola 🥛\"}}"}
{"t":"ack","event_id":5,"reply":"{\"count\":6,\"value\":null}","state":"{\"count\":6,\"kv\":{\"greeting\":\"hola 🥛\"}}"}
{"t":"checkpoint","state":"{\"count\":6,\"kv\":{\"greeting\":\"hola 🥛\"}}","state_version":1}
```

What happened:

- `hello` produced no output.
- The adapter announced `ready` first, then `restored` for the empty restore.
- Event 1 (`inc`, empty payload) added the default `by = 1`.
- Event 2 (`inc`, `{"by":5}`) moved `count` to 6.
- Event 3 (`put`) stored the Unicode value `hola 🥛`; `get` returned it for
  `"greeting"` and `null` for the absent `"missing"` without creating it.
- The final `checkpoint.state` string is what the runtime persists.

### Session 2 — restart from the checkpoint

A brand-new adapter process is spawned and `restore` receives the exact
`checkpoint.state` string from Session 1. Input lines:

```text
{"t":"restore","state":"{\"count\":6,\"kv\":{\"greeting\":\"hola 🥛\"}}"}
{"t":"deliver","event":{"event_id":6,"seq":6,"kind":"inc","payload":"{\"by\":2}"}}
{"t":"deliver","event":{"event_id":7,"seq":7,"kind":"get","payload":"{\"key\":\"greeting\"}"}}
{"t":"quiesce"}
{"t":"shutdown"}
```

Adapter stdout (exit code 0; nothing on stderr):

```text
{"t":"ready","name":"python-kv","state_version":1}
{"t":"restored"}
{"t":"ack","event_id":6,"reply":"{\"count\":8,\"value\":null}","state":"{\"count\":8,\"kv\":{\"greeting\":\"hola 🥛\"}}"}
{"t":"ack","event_id":7,"reply":"{\"count\":8,\"value\":\"hola 🥛\"}","state":"{\"count\":8,\"kv\":{\"greeting\":\"hola 🥛\"}}"}
{"t":"checkpoint","state":"{\"count\":8,\"kv\":{\"greeting\":\"hola 🥛\"}}","state_version":1}
```

`count` continued from the saved 6 (to 8 after `by = 2`) and `"greeting"` was
still present, so the state survived the process boundary exactly.

### Error replies (state unchanged)

Input lines:

```text
{"t":"restore","state":""}
{"t":"deliver","event":{"event_id":1,"seq":1,"kind":"inc","payload":"{\"by\":true}"}}
{"t":"deliver","event":{"event_id":2,"seq":2,"kind":"get","payload":"{}"}}
{"t":"deliver","event":{"event_id":3,"seq":3,"kind":"delete","payload":"{}"}}
{"t":"quiesce"}
{"t":"shutdown"}
```

Adapter stdout (exit code 0; nothing on stderr):

```text
{"t":"ready","name":"python-kv","state_version":1}
{"t":"restored"}
{"t":"ack","event_id":1,"reply":"{\"error\":\"invalid payload\"}","state":"{\"count\":0,\"kv\":{}}"}
{"t":"ack","event_id":2,"reply":"{\"error\":\"invalid payload\"}","state":"{\"count\":0,\"kv\":{}}"}
{"t":"ack","event_id":3,"reply":"{\"error\":\"unknown event kind\"}","state":"{\"count\":0,\"kv\":{}}"}
{"t":"checkpoint","state":"{\"count\":0,\"kv\":{}}","state_version":1}
```

Each failed event still gets an ack with its `event_id` and the unchanged
canonical state; the error text is the JSON document inside `reply`.

## 9. Limits and non-goals (v1)

- One state object per actor, version 1; no migration between state versions.
- Events are processed strictly sequentially; there is no concurrency, timers,
  or outbox in this adapter.
- `state_version` is always `1`; extra unknown keys in a restored state object
  are ignored (only `count` and `kv` are kept in canonical state).
- The adapter does not read the workspace; F1 capture and restore are entirely
  the runtime's responsibility.
- Transport is plain stdio; authentication, encryption, and framing beyond
  newline-delimited UTF-8 JSON are out of scope for 0.1.

## Extensions implemented by the runtime/adapter

- **Batch delivery**: hello with atch:true -> hello_ack {batch:true}; runtime sends one deliver_batch frame and receives one ck_batch (state canonicalized once).
- **Effects/outbox**: event kind mit with a JSON payload returns ffects: [<compact json>] in ck/ck_batch; the runtime persists them at-least-once to the actor outbox (hemera actor outbox <name>).
- **Warm pool**: dapter_pool.py keeps sandboxed adapter workers warm across runs on Linux (UDS + in/hemepool) and Windows (TCP loopback + in/hemepool.exe); direct spawn remains the fallback. See 	ests/BENCHMARK_10K.md Update 4.

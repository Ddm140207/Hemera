# Hemera - 100,000-event stress test, failure analysis and optimization

Date: 2026-12-30. Host: Intel Core Ultra 7 155U, 14 logical CPUs, WSL2 Ubuntu 24.04 (kernel 6.6.87.2), Python 3.12.3.
Harness: `scripts/bench_100k.py`. Raw JSON: `tests/bench-100k-linux.json`. Build: `hemera` 1,059,232 bytes (Linux), `hemera.exe` 1,058,304 bytes (Windows).

## What was tested

Three scenarios on fresh data roots, 100,000 events each:

1. **`counter_100k`** - 100,000 `inc {"by":1}` events bulk-enqueued to a `builtin:counter` actor, one `run`, `inspect`, second `run`, then one extra single `send` + `run` after the big mailbox.
2. **`notes_100k`** - 100,000 `add {"text":"note-XXXXXX"}` events to a `builtin:notes` actor whose state grows to **1,400,011 bytes**; then `list` (reply itself is 1.4 MB) and uniqueness verification.
3. **`counter_100k_crash`** - 100,000 events bulk-enqueued, daemon killed with `kill -9` **before** run, restarted, then `run` must process all 100,000 exactly once.

Additional mid-run crash test: 100,000 notes events, `kill -9` daemon 12 ms after starting `run`; after restart + `list` + `run` the actor returned exactly 100,000 unique notes (`note-000000`..`note-099999`) and a second run processed 0.

## Final results (Linux/WSL2)

| Metric | counter_100k | notes_100k | counter_100k_crash |
| --- | ---: | ---: | ---: |
| Events file size | 1.3 MB | 2.8 MB | 1.3 MB |
| **Bulk send** (`actor send-batch`, durable fdatasync) | **47.0 ms -> 2,126,824 ev/s** | **69.3 ms -> 1,443,202 ev/s** | 47.8 ms |
| **Run wall** (load + apply + commit + snapshot) | **28.1 ms -> 3,555,413 ev/s** | **46.0 ms -> 2,175,421 ev/s** | 35.6 ms (after restart) |
| Daemon-reported `wake_us` / `checkpoint_us` | 3,156 / 4,025 us | 6,433 / 11,999 us | 2,943 / 5,583 us |
| State size | 16 B | 1,400,011 B | 16 B |
| Verification | `{"count":100000}` | 100,000 unique notes; first `note-000000`, last `note-099999`; order preserved | `{"count":100000}` |
| Second `run` (no pending) | 2.78 ms, processed 0 | 9.22 ms, processed 0 | processed 0 |
| `inspect --json` | 3.38 ms | 11.08 ms | — |
| Single `send` after 100k | 7.43 ms | — | — |
| `run` after that single send | 4.83 ms -> `{"count":100005}` | — | — |
| `list` verification (1.4 MB reply) | — | 33.4 ms | — |
| Daemon RSS after run | 31.4 MiB peak (during 100k batch) | 33.4 MiB peak | — |
| Data directory after compaction | **2,156 B** (mailbox cleared, state 678 B) | **4.60 MB** (mailbox cleared; state/journal/workspace ~1.6/1.6/1.4 MB) | — |

All correctness flags are `true`. Wall times include the CLI client process + JSON RPC, not just the daemon.

## What failed or would have failed at 100k, and what was changed

| # | Problem found at 100k scale | Impact | Optimization implemented |
| --- | --- | --- | --- |
| 1 | **No bulk ingest**: one CLI/RPC per event at ~3 ms would need ~300 s for 100k | Unusable ingress at scale | New RPC `actor.send_batch` + CLI `actor send-batch <name> --file events.tsv` (lines `kind<TAB>payload`, chunked at 1.5 MB per RPC, one fsynced append per batch): **1.2-2.1M events/s** |
| 2 | **Built-in handlers were O(N²)**: `handle()` decoded and re-encoded the entire state string for every event (`builtin:notes` with 100k notes would process ~5 GB of JSON / ~10^10 character ops) | 100k notes would hang for minutes/GBs | `actors.apply_batch()` decodes state once, applies all events in order, encodes once (same observable result; last reply returned). `run_builtin` now uses it: **100k notes in 46 ms** |
| 3 | **Per-event journal lines carried the full state**: with growing state this is O(N²) bytes (~70 GB for 100k notes) | Disk/CPU blow-up | Journal commits only once per run at quiesce (single synced append with final state) + fast atomic `meta.json` snapshot; events are durable in `mailbox.log` before the run, so mid-run crash replays safely (verified) |
| 4 | **O(N²) mailbox de-duplication** in `store_load_mailbox` (nested scan per event) | 100k load would take billions of comparisons | Monotonic sequence de-dup: O(N) scan |
| 5 | **Every send/inspect/run parsed the whole 100k mailbox or multi-MB meta**: `actor.send` loaded the entire mailbox just to pick the next sequence; `inspect` and empty `run` parsed it to count pending | ~20-35 ms latency after 100k for trivial operations | Sequence counters in meta are authoritative: `next_seq` is persisted **before** appending (gap on crash, never reuse); `run_actor`/`pending_events` take a fast path when `last_processed_seq + 1 >= next_seq` without touching the mailbox: second run **20 ms -> 2.8 ms**, inspect **20 ms -> 3.4 ms**, send **22.7 ms -> 7.4 ms** |
| 6 | **Huge replies stored twice**: a 1.4 MB `list` reply was persisted in both journal and meta, and old journal lines were re-parsed on every load | `inspect`/second run ~20-34 ms, journal 4.8 MB | Persisted `last_reply` capped at 64 KiB (full reply still returned to the caller); journal compacted when state > 256 KiB; large-mailbox compaction after quiesce (mailbox.log cleared durably once all events are committed, guarded by seq so crashes before/after are safe): notes second run **20.3 -> 9.2 ms**, inspect **33.7 -> 11.1 ms**, journal **4.8 -> 1.6 MB**, data dir **15.1 -> 4.6 MB** |
| 7 | **Unbounded mailbox growth** after processing (all processed events kept forever) | mailbox.log 8.8-10.5 MB per 100k events forever | After a committed run, if `mailbox.log` > 256 KiB it is durably truncated (state already committed in journal + snapshot; crash before truncate leaves events skipped by sequence, crash after is safe). counter data dir **8.8 MB -> 2.2 KB**; next single event+run drops **20.9 ms -> 4.8 ms** |

## Cross-platform check after the 100k optimizations (portable harness, same host)

| Metric | Linux WSL2 | Windows native |
| --- | ---: | ---: |
| Binary | 1,059,232 B | 1,058,304 B |
| Create 300 actors (avg) | 5.74 ms/actor | 16.15 ms/actor |
| Notes batch: one run of 200 events (wall) | **5.9 ms -> 33,641 ev/s** | **18.1 ms -> 11,055 ev/s** |
| 20 rounds x 5 events: wake p50 | **0.010 ms (10 us)** | **0.0295 ms (29.5 us)** |
| 20 rounds x 5 events: checkpoint p50 | **1.066 ms** | **1.605 ms** |
| Cold Python adapter wake p50 | 35.8 ms | 82.2 ms |
| Daemon RSS after bench | 2,688 KiB | 6,316 KiB |
| Windows suite | — | 27/27 pass |

100k tests were run on Linux/WSL2 only (the harness is Linux-oriented: `/proc` RSS, ts.tsv path); the Windows binary was rebuilt with the same code and its 27-check suite passes.

## Honest limits after this round

- **Mid-run crash rolls back the whole run**: since only the final run commit is durable, a crash mid-run re-processes all pending events on restart (exactly-once final state for deterministic built-ins; process adapters re-deliver events, side effects are at-least-once - the prototype has no effect journal). Verified: 100k notes killed mid-run replayed to exactly 100k unique notes.
- **Daemon memory scales with batch size during a run**: ~31-33 MiB for a 100k-event batch (events Vec + decoded state + output buffer). Fine for 100k; a streaming/chunked executor would be needed for millions per run.
- **Single-event durable latency** (~1.0-1.5 ms checkpoint p50) remains close to one raw SQLite commit (~1.0 ms); Hemera's advantage is batch throughput (~14x over SQLite WAL+FULL) and wake latency (6-10 us vs ~1 ms commit).
- **Mailbox compaction threshold 256 KiB**: small mailboxes are not truncated every run, so `mailbox.log` grows by small processed lines until it crosses 256 KiB and is then cleared.
- **macOS** still not run on macOS hardware here (IR cross-target emission verified; scripts provided).
- Windows/macOS compatibility mode still has no kernel sandbox; Linux keeps the process-class sandbox only.

---

**Final isolation-build rerun (Landlock + cgroups active):** counter_100k send 61.5 ms, run **31.2 ms (3,200,909 ev/s)**, second run 3.65 ms; notes_100k send 96.4 ms, run **47.7 ms (2,097,766 ev/s)**, second run 9.98 ms; crash scenario 45.9 ms; all correct=true. Built-ins run in-daemon, so the Landlock/cgroup process-cell isolation does not add cost to these 100k numbers (it affects process adapters only).

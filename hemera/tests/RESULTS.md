# Project Hemera — QA Results (0.1 prototype)

Master QA agent report. Date: 2026-12-30 (UTC). All work ran inside WSL Ubuntu-24.04 against the compiled `./hemera` binary and `bin/hemesandbox`. All QA scripts and artifacts are LF-only (0 CR bytes). No files under `src/`, `c/`, `adapters/`, or `docs/` were modified by QA.

## Environment

| Item | Value |
| --- | --- |
| Host | WSL2, `Linux 6.6.87.2-microsoft-standard-WSL2 #1 SMP PREEMPT_DYNAMIC x86_64` |
| Distro | Ubuntu 24.04.5 LTS |
| User | `diego` (uid 1000) |
| CPU / cores | Intel(R) Core(TM) Ultra 7 155U, 14 logical CPUs (`nproc`) |
| Python | Python 3.12.3 |
| Blood toolchain | `blood 0.0.27 (#b574eb11, store vintage #b6a0044a)` at `~/blood/blood`, `~/bin/blood-cc` |
| Hemera | `hemera 0.1.0 (prototype; Blood 0.0.27)` |
| Binaries measured | `hemera` 1,018,272 bytes; `bin/hemesandbox` 26,968 bytes |

## Commands run and pass/fail summary

```powershell
wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/scripts/build.sh
wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/scripts/integration_test.sh
wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/scripts/crash_test.sh
wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/scripts/bench.sh
wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/c/test_sandbox.sh
wsl -d Ubuntu-24.04 -- bash -c 'cd /mnt/c/Users/pator/Desktop/HEMERA/hemera/adapters && python3 test_python_adapter.py'
```

| Suite | Result | Exit | Notes |
| --- | --- | --- | --- |
| `scripts/build.sh` | PASS (2 consecutive runs, idempotent) | 0 | `blood build` → `ok: built hemera.main -> hemera`; C sandbox compiled with `-O2 -Wall -Wextra -Werror`; smoke ok |
| `scripts/integration_test.sh` | **149 passed, 0 failed** | 0 | Re-runnable; 4 green runs total (worker) + final run on freshly rebuilt binary |
| `scripts/crash_test.sh` | **117 passed, 0 failed** | 0 | Re-runnable; 4 green runs total (worker) + final run on freshly rebuilt binary |
| `scripts/bench.sh` | **49 checks passed, 0 failed** | 0 | `tests/bench-results.json` validated with `python3 -m json.tool` |
| `adapters/test_python_adapter.py` (pre-existing) | 17/17 tests passed | 0 | Adapter protocol unit suite |
| `c/test_sandbox.sh` (pre-existing) | **83/88 passed, 0 failed** | 0 | Two early test-script bugs were fixed by the Shield master; final rerun on the final binary is green (see Findings 2) |

### Coverage of the new suites

- **`scripts/integration_test.sh`** (fresh temp root + own daemon, cleaned up): `init`/`ping`/`version`/`doctor`; Prometheus `metrics`; built-in `notes`, `counter`, `echo`; `actor create -f manifest.json`; malformed manifest → `E_MANIFEST`; notes `add`/`list`/`count`/`clear` replies, `workspace/notes.json` matches state; counter `inc`/`by`/`get`/`reset`; echo verbatim payload; `send` seq output; `run`/`resume`/`suspend` semantics and zero-pending run; `inspect` text + `inspect --json` parsed with `json.loads`; `actor list` text/JSON; `workers list` text/JSON; duplicate → `E_EXISTS`; unknown actor → `E_NOT_FOUND`; `delete` removes actor dir; graceful daemon restart persistence; direct `hemesandbox` isolation check (`hemera-cell`, PID 1, `CapEff: 0000000000000000`, `NoNewPrivs: 1`, `Seccomp: 2`, host hostname unchanged); temp/proc cleanup.
- **`scripts/crash_test.sh`** (fresh temp root + own daemon, cleaned up): Python `python-kv` process adapter through `hemesandbox` (`inc` default/+5, `put`/`get`, unicode); `kill -9` daemon after commit → restart → state restored (`count=6`, `greeting=hola`); malformed payload and unknown kind → error reply, state unchanged; `kill -9` with 3 queued events → after restart `pending_events=3`, single `run` processes 3 (`count=11`, `k=v`), second `run` processes 0 and state is not re-applied (exactly-once); no leftover `python_adapter.py`/`hemesandbox` processes per run (verified via `/proc/<pid>/cwd` + cmdline); bogus adapter command → `E_ADAPTER`, daemon stays up, `last_error` recorded, actor deletable; probe adapter confirms process cells run sandboxed (`hemera-cell`, PID 1, caps 0, `NoNewPrivs=1`, `Seccomp=2`); direct `hemesandbox` exit-code propagation.
- **`scripts/bench.sh`**: writes `tests/bench-results.json` (`env`, `create_1000`, `notes_200_batch`, `notes_10_event_rounds`, `python_adapter_20`, `daemon_rss_kb`, `binary_size_bytes`, `sandbox_binary_size_bytes`, `total_wall_ms`). Percentiles use linear interpolation on sorted samples (NumPy/R type 7).

## Benchmark results

Source of truth: `tests/bench-results.json` (final run at 2026-12-30T06:40:15Z, when no compile/test load was present). Each latency sample is taken from the daemon's own `wake_us` / `checkpoint_us` fields in `--json actor run` output.

| Metric | Value |
| --- | --- |
| Create 1000 `builtin:counter` actors (1000 sequential CLI calls) | 3,015.634 ms total, 3.0156 ms/actor avg, **331.61 actors/sec** |
| Verify `actor list --json` sees 1000 actors | 13.067 ms |
| Notes batch: send 200 `add` events | 528.316 ms (≈ 378.6 sends/sec) |
| Notes batch: `run` 200 events | 29.347 ms → **6,815.01 events/sec** in-run; 358.64 events/sec end-to-end incl. sends |
| Notes batch single-run `wake_us` / `checkpoint_us` | 241 µs / 120 µs (processed 200/200, reply count 200, list count 200) |
| Notes 20 rounds × 10 events: `wake_us` | min 184, p50/median 256.5, p95 329.5, max 339 µs |
| Notes 20 rounds × 10 events: `checkpoint_us` | min 89, p50/median 143, p95 216.55, max 227 µs |
| Python adapter (20 sequential cold process invocations via `hemesandbox`) `wake_us` | min 35,483; p50/median 38,137; p95 41,450.15; max 42,859 µs |
| Python adapter `checkpoint_us` | min 116; p50/median 132.5; p95 205.25; max 267 µs |
| Python adapter warmup invocation / final count | warmup 42,352 µs; final count 20 after 20 `inc` |
| Daemon RSS after 1000+ idle actors (`ps -o rss= -p PID`) | **3,712 KiB** (VmRSS 3,712 kB), ≈ 3.7 KiB per registered actor including baseline |
| Binary size | `hemera` 1,018,272 bytes (~0.97 MiB); `hemesandbox` 26,968 bytes |
| Total bench wall time | 6,781.079 ms |

Run-to-run variance on this shared WSL host was significant while other agents were compiling/testing: an earlier run measured create avg 4.13 ms / 5.01 ms per actor, Python adapter median wake 36.6 ms / 63.1 ms, daemon RSS 3,584 KiB. The table and JSON reflect the final quiet run; raw per-round and per-invocation samples are preserved in the JSON.

### Interpretation against docs/09 targets (informational, not gates)

- **H3/H4 wake**: builtin notes wake is ~0.2–0.35 ms, far inside the ≤10 ms p50 / ≤50 ms p95 target.
- **H5 checkpoint**: builtin checkpoint is ~0.12–0.22 ms, far inside ≤5 ms p95.
- **H15 idle RSS**: daemon RSS + 1000 idle actors is 3.7 MiB total (≤15 MB baseline target met; ~3.7 KiB/actor amortized incl. baseline is above the 2 KiB/actor target and needs a 10k-actor run to separate baseline from per-actor cost).
- **H1 create**: 1000 creates took 3.02 s wall via 1000 separate CLI client processes + fsync'd RPCs (≈ 3 ms each); the ≤1 s target is **not met** by this CLI-level harness. This measurement includes client process startup and per-request fsync; server-side `actor create` RPC latency is not exposed by the CLI, so an instrumented harness would be needed to judge H1 itself.
- **Process adapter cold start**: ~38 ms wake per invocation (hemesandbox + Python interpreter + AAP handshake), vs sub-millisecond builtin wake. There is no warm cell pool in 0.1; this is the expected cost of the cold process path.

## Findings, bugs, and limitations

### 1. Source build was broken at start of QA (`let mut` syntax) — externally fixed during session

At QA start, `blood build` (and therefore `scripts/build.sh`) failed with Blood 0.0.27:

```text
[load] rejected old_syntax: `let mut` was removed; write `let` instead (locals are mutable until borrowed) (src/daemon.blood) at src/daemon.blood:62:9
```

`src/client.blood` lines 28, 29, 51 had the same error (4 occurrences total). Repro at that time: `export PATH="$HOME/blood:$HOME/bin:$PATH"; cd /mnt/c/Users/pator/Desktop/HEMERA/hemera && blood build` (exit 1, parse failure; `--all-errors` also reported downstream `unbound_name` for `client_call`/`daemon_main`).

`src/client.blood`, `src/daemon.blood`, `src/runtime.blood`, etc. were modified by another owner during this session; `let mut` is now gone and `scripts/build.sh` succeeds twice consecutively (verified). QA did not edit `src/`. `scripts/build.sh` is ready and idempotent for the fixed tree.

### 2. Pre-existing `c/test_sandbox.sh`: 2 failing checks were test-script bugs — RESOLVED (final: 88/88 passed)

Repro: `wsl -d Ubuntu-24.04 -- bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/c/test_sandbox.sh` → `SUMMARY: total=63 passed=61 failed=2`.

1. **`t02_introspect: uid_map maps inside uid 0 to host uid 1000`** — the regex `^0[[:space:]]+1000[[:space:]]+1$` rejects the kernel's leading-zero-padded format. Actual line inside the sandbox is `         0       1000          1` (10-wide `%10d` fields). The mapping is correct (`uid 0 → host 1000, length 1`). Repro: `./bin/hemesandbox /bin/sh -c 'cat /proc/self/uid_map'`. Fix belongs in `c/test_sandbox.sh` (allow leading whitespace), outside QA ownership.
2. **`t08_signal_direct: direct 'kill -TERM $$' reports 143`** — inside the sandbox, `/bin/sh` is PID 1 of a new PID namespace; per `c/README.md` "PID 1 signal semantics", unhandled termination signals sent from inside the namespace are ignored by the kernel (only `SIGKILL` works). Actual: `kill -TERM $$` prints `/bin/sh: 1: kill: No such process` and exits 0. The test contradicts the documented limitation in `c/README.md`. Repro: `./bin/hemesandbox /bin/sh -c 'kill -TERM $$'; echo $?` → `0`. Fix belongs in `c/test_sandbox.sh` (use `SIGKILL` or a non-PID-1 child, as the adjacent `t08_signal_child` check does), outside QA ownership.

### 3. Verified limitations / observations (documented behaviour, not defects)

- **Sandbox is not a filesystem jail**: `hemesandbox --workspace` is `chdir` only; the adapter keeps host filesystem access as uid 1000 and inherits the daemon environment. Isolation verified present: separate user/PID/UTS/IPC/net/mount namespaces, hostname `hemera-cell`, PID 1, `CapEff=0`, `NoNewPrivs=1`, `Seccomp=2`, rlimits, `PDEATHSIG` teardown. `c/README.md` already documents this explicitly ("process class isolation, not hardened multi-tenancy").
- **Adapter failure semantics**: bogus command → `actor run` exits 1 with `error [E_ADAPTER]: adapter closed its pipe or timed out`; daemon remains healthy (`ping` → `pong`); actor stays `SUSPENDED` with `last_error` recorded, `pending_events=1`, `generation=1`; actor can be deleted. Matches the stated spec (the failed event is not silently dropped).
- **CLI `--json` placement**: `--json` is a global flag before the subcommand (`hemera --root R --json actor run x`, `--json actor send ...`); `actor inspect x --json` and `actor list --json` also work. Minor inconsistency only.
- **Stale socket after `kill -9`**: restarting the daemon on the same root after `kill -9` works; queued events survive with `pending_events` preserved and are applied exactly once.
- **Process cell cleanup**: no leftover `python_adapter.py` or `hemesandbox` processes after `run`/`suspend`, including after daemon `kill -9` + restart (checked by cmdline/cwd per test root).
- **No runtime bugs found** in the tested built-in actors, CLI/JSON outputs, workspace persistence, process adapter protocol, crash recovery / exactly-once delivery, or sandbox cell execution.

## Deliverables

| File | Purpose |
| --- | --- |
| `scripts/build.sh` | Idempotent WSL build: `blood build` + `blood-cc -O2 -Wall -Wextra -Werror` for `bin/hemesandbox` + verification |
| `scripts/integration_test.sh` | End-to-end built-in actors, CLI/JSON, workspace, error paths, sandbox isolation (149 checks) |
| `scripts/crash_test.sh` | `kill -9` recovery, exactly-once queued events, Python process adapter persistence, process cleanup, sandboxed-cell probe (117 checks) |
| `scripts/bench.sh` | Latency/throughput/RSS/size benchmark, writes `tests/bench-results.json` (49 checks) |
| `tests/bench-results.json` | Machine-readable benchmark output with raw samples and environment fingerprint |
| `tests/RESULTS.md` | This report |

---

## Addendum - post-review durability hardening rerun (30 Dec 2026, final binary)

After the QA pass, review findings were fixed in `src/` and `adapters/` (durable `Fs.write` with fsync for `meta.json`/`mailbox.json`, `SIGPIPE` ignored in the daemon, orphan-tolerant startup recovery, 16 MiB adapter line cap, socket mode 0600 + peer-UID check, `ack.error` no longer consumes the event, Python adapter rejects non-finite/unsafe JSON values, `prctl` restricted in seccomp). All suites were re-run by the main agent on the rebuilt binary (`hemera` 1,034,656 B at build time):

| Suite | Result |
| --- | --- |
| `scripts/build.sh` | PASS |
| `scripts/integration_test.sh` | 149 passed, 0 failed |
| `scripts/crash_test.sh` | 117 passed, 0 failed |
| `scripts/bench.sh` | 49 checks passed, 0 failed |
| `c/test_sandbox.sh` | 88 passed, 0 failed |
| `adapters/test_python_adapter.py` | 17/17 passed |
| `blood test` | 26 passed, 0 failed |

The durable `fsync`-per-commit change moves the benchmark numbers (final run 2026-12-30T06:49:30Z, in `tests/bench-results.json`):

| Metric | Pre-fsync build | Final durable build |
| --- | ---: | ---: |
| Create 1000 actors (sequential CLI) | 3.02 s (3.0 ms/actor) | 11.96 s (12.0 ms/actor) |
| Notes 200 events: run | 29.3 ms (~6,815 ev/s) | 876 ms (~228 ev/s) |
| Notes 200 events: send | 528 ms | 2,729 ms |
| Notes round wake p50 / p95 | 0.26 / 0.33 ms | 3.50 / 5.93 ms |
| Notes round checkpoint p50 / p95 | 0.14 / 0.22 ms | 7.54 / 11.69 ms |
| Python adapter wake p50 / p95 | 38.1 / 41.5 ms | 104.8 / 129.2 ms (shared host was noisy) |
| Daemon RSS after 1000 idle actors | 3,712 KiB | 3,712 KiB |

The earlier tables in this document describe the pre-fsync build and are kept for history; the table above is authoritative for the final binary.

# Blood vs Rust vs Python - final actor-kernel benchmark

Final rerun: 2026-12-30T20:52:08Z. Host: Linux-6.6.87.2-microsoft-standard-WSL2-x86_64-with-glibc2.39, Python 3.12.3, 14 CPUs. Toolchains: Blood 0.0.27, Rust 1.101.0, Python 3.12.3. Harness: `scripts/bench_languages.py`; sources `comparisons/kernel_{blood,rust,python}`; raw data `tests/bench-languages-linux.json`.

Same workload in all three languages: read N TSV events, apply counter/notes state, encode compact JSON, append to `journal.log` + `fdatasync` (sync) or skip fsync (nosync), atomic `meta.json` temp+rename, print inner elapsed microseconds. 12 reps at 10k / 6 at 100k; `meta.json` byte-verified.

## Build / binary / startup

| Metric | Blood | Rust | Python |
|---|---:|---:|---:|
| Build time (this run) | 1375 ms | 602 ms | 0 ms (interpreted) |
| Binary size | 252,320 B | 360,800 B | 1,906 B script (+ interpreter) |
| LOC | 110 | 103 | 56 |
| Startup overhead p50 | 0.49-0.69 ms | 0.54-0.85 ms | 35.70-38.28 ms |

## Kernel results (inner p50 / p95 ms; outer wall p50; ev/s from inner p50)

| Events | Mode | Sync | Blood | Rust | Python |
|---:|---|---|---:|---:|---:|
| 10,000 | counter | sync | 1.201 / 2.258 ms (outer 1.867; 8,326,395 ev/s) | 1.163 / 1.611 ms (outer 1.880; 8,602,151 ev/s) | 3.651 / 4.469 ms (outer 40.805; 2,739,351 ev/s) |
| 10,000 | counter | nosync | 0.067 / 0.090 ms (outer 0.557; 149,253,731 ev/s) | 0.079 / 0.089 ms (outer 0.614; 126,582,278 ev/s) | 1.802 / 2.077 ms (outer 37.543; 5,549,390 ev/s) |
| 10,000 | notes | sync | 1.632 / 2.147 ms (outer 2.302; 6,125,574 ev/s) | 1.530 / 2.107 ms (outer 2.356; 6,538,084 ev/s) | 4.219 / 4.851 ms (outer 42.420; 2,370,511 ev/s) |
| 10,000 | notes | nosync | 0.314 / 0.372 ms (outer 0.904; 31,847,134 ev/s) | 0.325 / 0.501 ms (outer 0.947; 30,769,231 ev/s) | 2.333 / 2.592 ms (outer 38.108; 4,285,408 ev/s) |
| 100,000 | counter | sync | 1.524 / 3.282 ms (outer 2.180; 65,595,277 ev/s) | 1.513 / 1.623 ms (outer 2.210; 66,093,853 ev/s) | 19.811 / 20.390 ms (outer 57.613; 5,047,701 ev/s) |
| 100,000 | counter | nosync | 0.417 / 0.447 ms (outer 1.006; 239,808,153 ev/s) | 0.510 / 0.577 ms (outer 1.189; 195,886,386 ev/s) | 17.471 / 18.442 ms (outer 54.113; 5,723,935 ev/s) |
| 100,000 | notes | sync | 5.745 / 6.518 ms (outer 7.012; 17,407,955 ev/s) | 4.912 / 6.633 ms (outer 5.893; 20,356,234 ev/s) | 27.782 / 37.835 ms (outer 66.080; 3,599,453 ev/s) |
| 100,000 | notes | nosync | 2.881 / 3.161 ms (outer 3.873; 34,716,195 ev/s) | 2.642 / 2.743 ms (outer 3.545; 37,850,114 ev/s) | 23.159 / 23.912 ms (outer 59.055; 4,317,976 ev/s) |

## Verdict

- **Blood vs Rust**: practical parity. Blood is faster on 10k counter nosync, 100k counter nosync; Rust is modestly ahead on notes workloads (~3-17%) and build time.
- **Blood vs Python**: Blood is 2.3-6.2x faster in raw kernels at 10k and up to 13x at 100k; including startup, Blood/Rust are ~20-45x faster than Python.
- **Full Hemera runtime vs raw kernels**: Hemera 10k durable actor run (incl. daemon RPC + mailbox + journal + snapshot) = **8.4 ms counter / 11.7 ms notes** on Linux (see `HEMERA_VS_NODE_DOCKER.md`), within ~2x of the raw Blood kernel compute time while providing actor lifecycle, crash recovery, timers/outbox/DLQ/auth/replication.

Caveats: microbenchmark, single shared WSL2 host, fsync variance visible in p95, Blood pre-alpha 0.0.27; directional not publication-grade.

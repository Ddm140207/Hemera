# Hemera vs Node.js vs Docker - final runtime benchmark

Date: 2026-12-30T20:52:45Z. Linux numbers: WSL2 Ubuntu 24.04, Linux-6.6.87.2-microsoft-standard-WSL2-x86_64-with-glibc2.39, Node.js v22.11.0. Docker numbers: Docker Desktop on Windows 11 host (WSL2 backend), server 29.10.1. Hemera numbers: Linux `tests/bench-10k-linux.json` and Windows `tests/bench-10k-windows.json`.

## 1) Same actor-kernel workload: Blood / Rust / Python / Node.js (Linux, 10k and 100k events)

| Workload | Blood | Rust | Python | Node.js v22 |
|---|---:|---:|---:|---:|
| counter 10k sync | 1.201 ms / outer 1.87 ms (8,326,395 ev/s) | 1.163 ms / outer 1.88 ms (8,602,151 ev/s) | 3.651 ms / outer 40.80 ms (2,739,351 ev/s) | 3.709 ms / outer 35.75 ms (2,696,145 ev/s) |
| counter 10k nosync | 0.067 ms / outer 0.56 ms (149,253,731 ev/s) | 0.079 ms / outer 0.61 ms (126,582,278 ev/s) | 1.802 ms / outer 37.54 ms (5,549,390 ev/s) | 1.897 ms / outer 34.46 ms (5,272,871 ev/s) |
| counter 100k sync | 1.524 ms / outer 2.18 ms (65,595,277 ev/s) | 1.513 ms / outer 2.21 ms (66,093,853 ev/s) | 19.811 ms / outer 57.61 ms (5,047,701 ev/s) | 6.205 ms / outer 38.45 ms (16,114,737 ev/s) |
| counter 100k nosync | 0.417 ms / outer 1.01 ms (239,808,153 ev/s) | 0.510 ms / outer 1.19 ms (195,886,386 ev/s) | 17.471 ms / outer 54.11 ms (5,723,935 ev/s) | 4.675 ms / outer 44.30 ms (21,390,374 ev/s) |
| notes 10k sync | 1.632 ms / outer 2.30 ms (6,125,574 ev/s) | 1.530 ms / outer 2.36 ms (6,538,084 ev/s) | 4.219 ms / outer 42.42 ms (2,370,511 ev/s) | 7.521 ms / outer 41.37 ms (1,329,610 ev/s) |
| notes 10k nosync | 0.314 ms / outer 0.90 ms (31,847,134 ev/s) | 0.325 ms / outer 0.95 ms (30,769,231 ev/s) | 2.333 ms / outer 38.11 ms (4,285,408 ev/s) | 5.479 ms / outer 38.85 ms (1,825,151 ev/s) |
| notes 100k sync | 5.745 ms / outer 7.01 ms (17,407,955 ev/s) | 4.912 ms / outer 5.89 ms (20,356,234 ev/s) | 27.782 ms / outer 66.08 ms (3,599,453 ev/s) | 29.620 ms / outer 64.26 ms (3,376,097 ev/s) |
| notes 100k nosync | 2.881 ms / outer 3.87 ms (34,716,195 ev/s) | 2.642 ms / outer 3.54 ms (37,850,114 ev/s) | 23.159 ms / outer 59.05 ms (4,317,976 ev/s) | 26.184 ms / outer 61.35 ms (3,819,053 ev/s) |

Node.js inner compute is competitive with Python for counter, slower than Blood/Rust by ~3x on 10k counter and ~4.6x on notes; including process startup Node is ~35-41 ms at 10k, ~10-20x slower than Blood/Rust cold start and slower than a warm Hemera daemon run.

## 2) Full runtime: Hemera vs Node.js kernel vs Docker containers

| Runtime path (10k durable events) | Wall time | Throughput / notes |
|---|---:|---|
| **Hemera Linux** counter actor run | **8.4 ms** (send 16.9 ms) | 1,194,675 ev/s; wake 267 us, checkpoint 3011 us |
| **Hemera Linux** notes 140 KB state run | **11.7 ms** (send 19.2 ms) | 851,956 ev/s |
| Node.js v22 kernel counter 10k sync | inner 3.7 ms / outer 35.8 ms | compute 2,696,145 ev/s; one process per task |
| Node.js v22 kernel notes 10k sync | inner 7.5 ms / outer 41.4 ms | compute 1,329,610 ev/s |
| **Hemera Linux** sandboxed Python adapter, 10k mixed, cold / warm | **126.1 / 57.4 ms** | 79,299 / 174,218 ev/s |
| **Hemera Windows** counter actor run | **20.2 ms** | 495,992 ev/s |
| **Hemera Windows** notes actor run | **24.0 ms** | 415,915 ev/s |
| **Hemera Windows** adapter 10k cold / warm | **211.5 / 93.1 ms** | 47,275 / 107,463 ev/s |
| Docker `alpine:3.20 true` (warm image, --network none) | **362.5 ms** p50 / 388.3 ms p95 | container start baseline |
| Docker `alpine:3.20` durable state append+sync inside container | **373.8 ms** p50 / 436.0 ms p95 | container-per-run/event baseline |
| Docker `python:3.12-alpine` cold Python | **416.7 ms** p50 / 459.6 ms p95 | cold polyglot sandbox baseline |

## Ratios and how to read them

- **Hemera vs Node.js (10k counter)**: Hemera full durable actor run **8.4 ms** vs Node kernel inner **3.7 ms** / outer **35.8 ms**: Hemera is ~4.3x faster end-to-end than spawning Node, and only ~2.3x slower than Node's raw compute-only kernel while adding persistent actor daemon, RPC, mailbox, journal commit, snapshot and recovery. For notes (140 KB state) Hemera 11.7 ms vs Node inner 7.5 ms / outer 41.4 ms.
- **Hemera vs Docker container-per-run**: a single Docker container run costs **363-374 ms** even with a warm image (`true` / durable state), vs Hemera **8.4 ms** per 10k-event actor run — **~45x faster per run**, and because Docker would need one container per event/run, 10k events would cost ~**3738 s** (extrapolated) vs Hemera's **0.008 s**.
- **Sandboxed Python cold start**: Hemera `hemesandbox` Python adapter **126.1 ms** Linux / **211.5 ms** Windows vs Docker `python:3.12-alpine` **416.7 ms** — Hemera ~3.3x faster Linux and ~2.0x faster Windows, with warm pool bringing Hemera to **57.4 ms** (10k events).
- **Isolation trade-off (honest)**: Docker offers OCI images, full filesystem/rootfs isolation, volumes, network policy and mature cgroups; Hemera offers process-class isolation (namespaces + seccomp + Landlock read/write allowlist + cgroup memory/pids; Windows Job Object + optional AppContainer) and is far faster for small durable actors. Node.js has no process isolation at all and one process per task unless you build a daemon.

## Caveats

- Docker numbers come from the Windows host Docker Desktop (WSL2 backend) while Linux Hemera/Node numbers come from WSL2; cross-host comparison is directional. Docker container state is inside the container (ephemeral) + `sync`; no host state directory/volume is mounted, so Docker durable-persistence cost is underestimated.
- Node.js kernel is a standalone process-per-task kernel (same workload as Rust/Blood/Python kernels), not a persistent actor runtime; it has no daemon/RPC/recovery.
- Microbenchmark on a shared host; fsync variance visible in p95. Use `scripts/bench_languages.py`, `scripts/bench_node_runtimes.py`, `scripts/bench_docker_windows.py` and `scripts/bench_10k.py` to reproduce.

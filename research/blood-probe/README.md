# blood-probe

A minimal Blood package used during the Phase-0 feasibility study. It validates, in one program:

- `std.json` encode/decode of 10,000 actor-shaped structs,
- file write/read through `std.sys.Fs`,
- `std.sys.Process` spawn latency (`/bin/true`),
- structured concurrency and parallelism (`scope`, `fork`, `Task.join_ok`, `std.tasks.PoolTasks`),
- FFI to a C shim (`extern service SandboxProbe` -> `proto_ns_probe`) that forks and invokes Linux namespace and seccomp syscalls.

Files: `package.blood`, `main.blood`, `sandbox_probe.c`. Results and environment: `RESULTS.md`.

Build and run (Blood 0.0.27, Linux, Clang 16+ on `PATH`):

```sh
blood build
./proto
```

Caveat: this is research instrumentation, not production code. The C shim is single-purpose and does not validate inputs.

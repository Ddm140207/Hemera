# Blood probe — raw results

Environment: WSL2 Ubuntu 24.04, kernel `6.6.87.2-microsoft-standard-WSL2`, 14 vCPU, 15 GiB RAM, x86-64.
Blood: official release `v0.0.27`, archive `blood-0.0.27-linux-x86_64.tar.gz`,
SHA-256 `cf8ed8424b7a6bf28425c3464ba9f4d4c005bd0a3c424a14df612ece0e28878a` (matches published `SHA256SUMS.txt`).
Compiler: `blood 0.0.27 (#b574eb11, store vintage #b6a0044a)`.
Probe Clang: Ubuntu `clang-18` 1:18.1.3-1ubuntu1 extracted into a user-writable sysroot with glibc 2.39 headers/crt and `libgcc-13-dev`
(the WSL image had no system compiler); `BLOOD_CC` pointed at a wrapper passing `--sysroot` and the gcc include dir.
This workaround is a probe-environment artifact; a standard Linux machine with `clang` + `lld` installed is what Blood documents.

## 1. Hello package

```
$ blood new hello
created Blood package 'hello' in hello

$ blood check
ok: check

$ blood test --engine vm
ok listed=0 picked=1 executed=1 passed=1 failed=0 skipped=0 refused=0

$ blood build            # cold, new project
ok: built hello.main -> hello
real=1.27  maxrss_kb=130256

$ blood build            # warm
ok: built hello.main -> hello
real=0.87  maxrss_kb=70400

$ ls -la hello
153944 bytes, ELF 64-bit LSB pie executable, x86-64, stripped
ldd: linux-vdso.so.1, libc.so.6, /lib64/ld-linux-x86-64.so.2
size: text=142729 data=1009 bss=1697 dec=145435

$ 500 runs of ./hello (> /dev/null)
500 runs ns=249070570  => 498 us per run

$ /usr/bin/time -v ./hello
Maximum resident set size (kbytes): 1408
Minor page faults: 69
Elapsed: 0.00

$ blood build --emit ir -o /tmp/hello.ll
emit-ir: 32 shards -> /tmp/hello.ll   (LLVM IR shards, MANIFEST.txt, bootstrap.sh)
```

Without Clang the compiler reports:

```
error: native link failed for hello.main -> hello
link ...: could not start clang
hint: `clang` was not found. Blood requires Clang 16+ ...
```

`blood test --engine vm` runs tests in the bundled VM without Clang; `blood test` (native) needs Clang.

## 2. Probe package (`main.blood`, `sandbox_probe.c`, `package.blood`)

Build: `blood build` -> `ok: built proto.main -> proto` (625,096 bytes).
Run 1:

```
RESULT checkpoint actors=10000 bytes=840003 encode_us=1029 write_us=5271 read_us=132 decode_us=973
RESULT spawn_true runs=200 total_us=62893 per_us=314466
RESULT work single_ms=4 parallel8x_ms=13 sum=4000009339307/32000074714456
RESULT ns_probe_mask=127 (user=1 mnt=2 pid=4 net=8 uts=16 ipc=32 nnp=64 seccomp_strict=128)
exit=0
```

Run 2 (under `/usr/bin/time -v`):

```
RESULT checkpoint actors=10000 bytes=840003 encode_us=1117 write_us=7165 read_us=332 decode_us=2009
RESULT spawn_true runs=200 total_us=118159 per_us=590798
RESULT work single_ms=7 parallel8x_ms=13 sum=4000009339307/32000074714456
RESULT ns_probe_mask=127 (user=1 mnt=2 pid=4 net=8 uts=16 ipc=32 nnp=64 seccomp_strict=128)
Elapsed (wall clock) time: 0:00.15
Maximum resident set size (kbytes): 5760
/tmp/proto-state.json: 840,003 bytes
```

Note: the field printed as `per_us` is in fact nanoseconds per spawn (total_us/200 = 314,466 ns = 314 us; second run 590,798 ns = 591 us).
`work` single task processes 8,000,000 iterations; parallel run processes 8 x 8,000,000 with 8 `fork` tasks under `std.tasks.PoolTasks`.
The sums match: 4,000,009,339,307 x 8 = 32,000,074,714,456.
`ns_probe_mask=127`: bits 0-6 set = USER, MNT, PID, NET, UTS, IPC unshares and `PR_SET_NO_NEW_PRIVS` all succeeded
inside a forked child of a non-root process (`CapEff=0000000000000000`). Bit 7 (`SECCOMP_MODE_STRICT`) was not set;
the reason was not investigated (WSL2 kernel; likely interaction with the child's namespace state).

`write_us`/`read_us` use `std.sys.write_text` / `std.sys.Fs.read_text` and are not fsync durability measurements.

## 3. Reproduction

1. Install Blood 0.0.27 (release archive) and a C toolchain (Clang 16+, `lld`).
2. `cp -r research/blood-probe ~/proto && cd ~/proto`
3. `blood build && ./proto`

If `blood build` cannot find Clang, install `clang` and `lld` through the OS package manager or set `BLOOD_CC`.

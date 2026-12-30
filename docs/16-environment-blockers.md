# Environment blockers for audit items #3, #4 and #13

Verified on 30 Dec 2026 in WSL2 Ubuntu 24.04 (uid 1000, capabilities all zero).
These three items need infrastructure or hardware that this environment does not
provide; the commands and outputs below are the evidence.

## #3 MicroVM isolation backend (Firecracker / Kata / gVisor)

Requirements: a microVM runtime binary, KVM access (or gVisor `runsc`), and a root or
delegated user with permission to launch VMs/containers.

Evidence:
```text
for t in firecracker qemu-system-x86_64 cloud-hypervisor runsc kata-runtime; do command -v $t; done
  firecracker: missing
  qemu-system-x86_64: missing
  cloud-hypervisor: missing
  runsc: missing
  kata-runtime: missing
ls -l /dev/kvm
  crw-rw---- 1 root kvm 10, 232 Dec 30 16:48 /dev/kvm
id -u
  1000    (not root; no kvm group delegation verified)
grep CapEff /proc/self/status
  CapEff: 0000000000000000
```
Hemera already provides the backend seam: `runtime.blood` selects the adapter
execution path; a future `adapter:microvm` backend would call the microVM runtime
instead of `hemesandbox`. Required to unblock: install one runtime and grant KVM or
run it as root / inside a privileged container.

## #4 F3 full memory snapshots (CRIU / VM checkpoint)

Requirements: CRIU installed plus `CAP_SYS_ADMIN` / ptrace permission, or a
microVM/gVisor backend with checkpoint-restore support.

Evidence:
```text
command -v criu
  missing
sudo -n true
  sudo: a password is required
cat /proc/sys/kernel/yama/ptrace_scope
  1
```
Hemera F0, F1 and cooperative F2 are implemented and tested (see
`tests/BENCHMARK_10K.md`, `scripts/test_advanced.sh`). F3 `memory` fidelity is
explicitly refused/degraded by the runtime with `E_ADAPTER` until a privileged
CRIU or VM backend exists. Required to unblock: root/CAP_SYS_ADMIN, a CRIU build,
and a socket/fd handoff design for restored adapters.

## #13 macOS sandbox and hardware verification

Requirements: Apple hardware running macOS (for sandbox-exec / EndpointSecurity
/ App Sandbox testing and platform benchmarks).

Evidence:
```text
uname -srm
  Linux 6.6.87.2-microsoft-standard-WSL2 x86_64
ls /System/Library/CoreServices
  No such file or directory
```
Hemera's macOS compatibility path (UDS + direct spawn) and cross-target IR build
scripts (`scripts/build_macos.sh`, `scripts/test_macos.sh`) exist, but no Apple
machine is available here to run sandbox or recovery tests. Required to unblock:
macOS host or CI runner with Xcode command line tools and Apple silicon or Intel
hardware.

## What is NOT blocked (completed in the main runtime)

All other audit items have implementations and reproducible tests in this
repository: Raft/quorum request log gating (`experiments/test_raft.py`,
`test_raft_daemon_log.py`, `test_daemon_quorum_gate.py`), concurrent fair
`run_batch` (`scripts/test_daemon_parallel.sh`), multi tenancy/RBAC/quotas
(`scripts/test_rbac.sh`), retries/backoff/circuit breaker + secrets + plugin
capabilities (`scripts/test_retry_secrets.sh`), backpressure, idempotent outbox,
integrity verification, GC, compaction, backup/restore and Python/JS SDKs.

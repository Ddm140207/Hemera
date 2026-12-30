# hemesandbox

`hemesandbox` is the small, standalone Linux C launcher the Hemera daemon uses
to start an actor adapter process inside a process sandbox. It preserves
stdin/stdout/stderr, waits for the adapter, and returns the adapter's exit
status (or `125`/`126`/`127` for setup/exec errors).

It is intentionally independent of the Hemera runtime: it only needs a Linux
kernel with unprivileged user namespaces (tested as a non-root user on WSL2,
Linux 6.6, x86_64) and libc. Landlock (ABI 3) and delegated cgroup v2 are used
when the kernel and user session provide them; both degrade gracefully when
unavailable.

## Build

```sh
export PATH="$HOME/bin:$PATH"
$HOME/bin/blood-cc -O2 -Wall -Wextra -Werror \
  -o /mnt/c/Users/pator/Desktop/HEMERA/hemera/bin/hemesandbox \
  /mnt/c/Users/pator/Desktop/HEMERA/hemera/c/hemesandbox.c \
  /mnt/c/Users/pator/Desktop/HEMERA/hemera/c/sandbox_ns.c \
  /mnt/c/Users/pator/Desktop/HEMERA/hemera/c/sandbox_policy.c \
  /mnt/c/Users/pator/Desktop/HEMERA/hemera/c/sandbox_fs.c \
  /mnt/c/Users/pator/Desktop/HEMERA/hemera/c/sandbox_cgroup.c
```

Run the test suite from WSL:

```sh
bash /mnt/c/Users/pator/Desktop/HEMERA/hemera/c/test_sandbox.sh
```

When a delegated user cgroup is present but the harness is running outside it
(for example from WSL's `/init.scope`), `test_sandbox.sh` re-executes itself
once inside a transient `systemd-run --user --scope` so the cgroup assertions
exercise real migration. Set `HEMERA_TEST_NO_SCOPE=1` to disable that re-exec.

## CLI

```text
hemesandbox [--workspace DIR] [--no-sandbox] [--max-as-mb N]
            [--max-pids N] [--cpu-secs N] [--seccomp none|basic]
            [--fs-jail auto|strict|off] [--no-cgroup]
            [--] PROGRAM [ARGS...]
```

| Option | Meaning | Default |
| --- | --- | --- |
| `--workspace DIR` | Change to `DIR` before exec. The parent checks that `DIR` exists and is a directory before forking; a missing/non-directory workspace is a setup error (exit 125). With Landlock enforced, `DIR` (and its `realpath`) is the **only writable directory tree**. It is still not a chroot: reads remain host-wide. | inherit cwd |
| `--no-sandbox` | Debug mode: skip namespaces, capability drop, Landlock, and seccomp. Apply rlimits and (unless `--no-cgroup`) cgroup limits, then exec. Still changes workspace if requested. Not a security boundary. | off |
| `--max-as-mb N` | Set `RLIMIT_AS` to `N` MiB (`N=0` means unset). When cgroups are active, also sets `memory.max` to `N` MiB. Alias: `--memory-mb`. | unlimited |
| `--max-pids N` | Set `RLIMIT_NPROC` to `N` (`N=0` uses the default 4096). When cgroups are active, also sets `pids.max`. Alias: `--pids-max`. | `4096` |
| `--cpu-secs N` | Set `RLIMIT_CPU` to `N` seconds (`N=0` means unset). No cgroup `cpu.max` is written yet. | unlimited |
| `--seccomp none\|basic` | Install the seccomp-bpf filter. `--no-sandbox` ignores this flag. | `basic` |
| `--fs-jail auto\|strict\|off` | Landlock filesystem write-jail mode. `auto` enforces only when `--workspace` is given (otherwise skipped); `strict` always enforces (without `--workspace` the filesystem is read-only except `/dev/null`); `off` disables it. `--no-sandbox` ignores this flag. | `auto` |
| `--no-cgroup` | Disable delegated cgroup v2 enforcement for this run. | cgroup on when usable |
| `--` | End of options; the next argument is `PROGRAM`. | — |

Options may also be written as `--option=value`. Once the first non-option
argument (`PROGRAM`) is seen, every following argument is passed to the
program unchanged.

### Exit status

- The adapter's exit code, or `128 + signal` if it was killed by a signal.
- `125`: option error, missing/not-a-directory workspace, or any sandbox setup
  failure (user namespace, mappings, mounts, hostname, fork, capability drop,
  rlimit, seccomp, waitpid). Diagnostics go to stderr.
- `126`: `PROGRAM` was found but could not be executed (for example `EACCES`).
- `127`: `PROGRAM` was not found (`ENOENT`/`ENOTDIR`).

`stdin`, `stdout`, and `stderr` are inherited directly by the sandboxed
program; no data is buffered or rewritten by `hemesandbox`.

### Diagnostics

If `HEMERA_SANDBOX_TRACE` is set to a non-empty value other than `0`, exactly
one trace line is written to stderr just before `exec`:

```text
hemesandbox: trace: sandbox=on hostname=hemera-cell pid=1 ppid=0 pidns=yes landlock=3 cgroup=/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/hemera-1234-1
```

- `landlock=3` is the enforced Landlock ABI. Other values: `landlock=skipped`
  (`auto` without `--workspace`), `landlock=off` (`--fs-jail off` or
  `--no-sandbox`), `landlock=unsupported` (kernel lacks Landlock: `ENOSYS` /
  `EOPNOTSUPP`).
- `cgroup=<path>` is the delegated cgroup directory used. Other values:
  `cgroup=off` (`--no-cgroup`), `cgroup=skipped` (no usable delegated base, or
  cgroup migration was denied in the caller's context).

With `--no-sandbox` the line says `sandbox=off` and shows the host hostname and
a non-init pid. All errors use the `hemesandbox: ...` prefix with `strerror`.

## Default sandbox behaviour

1. At the very start of `main` (before option parsing), arm
   `PR_SET_PDEATHSIG(SIGKILL)` against the spawning process (the Hemera
   daemon) and re-check `getppid()` to close the fork/exec startup race; exit
   125 if the parent already vanished. Validate options and `--workspace`.
   Unless `--no-cgroup` is given, create the delegated cgroup directory and
   write its limits before forking (see below); if no usable delegated base is
   available this is skipped gracefully. Then fork an intermediate supervisor,
   which immediately arms its own `PR_SET_PDEATHSIG(SIGKILL)` against the main
   process (with the same `getppid()` guard). The PID 1 grandchild later arms
   `PDEATHSIG` against the intermediate via a pipe-guarded check. Because
   `PDEATHSIG` is cleared on fork, each level arms its own: if the daemon is
   `SIGKILL`ed, SIGKILL cascades daemon -> main -> intermediate -> PID 1/adapter.
2. In the intermediate child, before changing namespaces: if a cgroup was
   created, write its own PID into `<cgroup>/cgroup.procs`. The grandchild and
   every adapter descendant inherit the cgroup from birth. If migration is
   denied (for example when launched from `/init.scope` outside the delegated
   subtree), skip cgroup enforcement gracefully and continue.
3. Enter namespaces:
   - `unshare(CLONE_NEWUSER)`;
   - write `deny` to `/proc/self/setgroups`, `0 <getegid> 1` to
     `/proc/self/gid_map`, and `0 <geteuid> 1` to `/proc/self/uid_map`
     (the process is then uid/gid 0 inside the new user namespace, with full
     capabilities inside it);
   - `unshare(CLONE_NEWNS | CLONE_NEWPID | CLONE_NEWNET | CLONE_NEWUTS | CLONE_NEWIPC)`;
   - `mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL)` to make mount
     propagation private;
   - `sethostname("hemera-cell")`.
4. `fork()` a grandchild, which is PID 1 in the new PID namespace. It sets
   `PR_SET_PDEATHSIG(SIGKILL)` and guards against the parent dying before the
   `prctl` call. The intermediate waits for it and mirrors its exit status.
5. Drop capabilities: every capability in the bounding set is dropped with
   `prctl(PR_CAPBSET_DROP)`, ambient capabilities are cleared, and the
   effective/permitted/inheritable sets are cleared with `capset`. Then
   `PR_SET_NO_NEW_PRIVS` is set. Inside the sandbox `/proc/self/status` shows
   `CapEff: 0000000000000000`, `NoNewPrivs: 1`, and (with seccomp basic)
   `Seccomp: 2`.
6. Apply rlimits: `RLIMIT_CORE=0`, `RLIMIT_NOFILE=min(1024, current hard)`,
   `RLIMIT_NPROC` from `--max-pids` (default 4096), `RLIMIT_AS` from
   `--max-as-mb` when non-zero, and `RLIMIT_CPU` from `--cpu-secs` when
   non-zero. Requests above the current hard limit are clamped to it.
7. Apply the Landlock filesystem write-jail (after `no_new_privs`, before
   seccomp and before `chdir` so relative workspace paths resolve correctly).
8. Change to `--workspace` if given.
9. Emit the trace line if enabled, install the seccomp filter if
   `--seccomp basic`, then `execvp(PROGRAM, ARGS)`.

When the grandchild (PID 1) exits, the kernel kills the PID namespace; the
intermediate exits with the mirrored status and the top-level `hemesandbox`
process mirrors that to its caller. After the intermediate is reaped, the main
process removes the cgroup directory (retrying `rmdir` briefly on `EBUSY`).

## Seccomp policy (`--seccomp basic`)

The filter is an **x86_64 allowlist** built with `<linux/filter.h>`,
`<linux/seccomp.h>`, and `<linux/audit.h>` and installed with
`prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program)`.

- Any architecture other than `AUDIT_ARCH_X86_64` is killed
  (`SECCOMP_RET_KILL_PROCESS`).
- `clone3` returns `ENOSYS`, so glibc/CPython fall back to `clone` on kernels
  or wrappers that probe `clone3`.
- `clone` is allowed only when its flags argument does **not** contain
  `CLONE_NEWNS`, `CLONE_NEWUTS`, `CLONE_NEWIPC`, `CLONE_NEWUSER`,
  `CLONE_NEWPID`, `CLONE_NEWNET`, or `CLONE_NEWCGROUP`; attempts to create new
  namespaces via `clone` return `EPERM`.
- `prctl` is **not** allowed wholesale: a dedicated BPF branch inspects
  `args[0]` (the option) and allows only safe operations:
  `PR_GET_DUMPABLE`, `PR_SET_DUMPABLE`, `PR_SET_NAME`, `PR_GET_NAME`,
  `PR_GET_SECCOMP`, `PR_CAPBSET_READ`, `PR_SET_NO_NEW_PRIVS`,
  `PR_GET_NO_NEW_PRIVS`, and `PR_SET_VMA`. `PR_CAP_AMBIENT` is allowed only
  with the read-only `PR_CAP_AMBIENT_IS_SET` subcommand. Every other option
  returns `EPERM` — in particular `PR_SET_PDEATHSIG` (an adapter cannot clear
  its parent-death signal, H-05), `PR_SET_SECCOMP`, `PR_SET_MM`, `PR_SET_TSC`,
  `PR_SET_CHILD_SUBREAPER`, and `PR_CAP_AMBIENT` raise/lower/clear.
- An explicit list of ordinary process, file, memory, signal, time, polling,
  pipe/dup, terminal-`ioctl`, and loopback-capable socket syscalls returns
  `SECCOMP_RET_ALLOW` (see `sandbox_policy.c` for the authoritative list and
  comments). It includes what glibc, dash, Python 3.12, and the Blood 0.0.27
  runtime need for normal adapter work.
- Every other syscall (outside the dedicated `clone`/`clone3`/`prctl` branches
  and the allowlist) returns `SECCOMP_RET_KILL_PROCESS` (the process is
  terminated with `SIGSYS`, surfaced as exit status 159). In particular
  `mount`, `umount2`, `pivot_root`, `chroot`, `unshare`, `setns`, `bpf`,
  `ptrace`, `process_vm_*`, `keyctl`, `perf_event_open`, module loading,
  `reboot`, `kexec_*`, `swapon`/`swapoff`, `sethostname`, `setdomainname`,
  `acct`, `quotactl`, `open_by_handle_at`, `name_to_handle_at`,
  `userfaultfd`, and io_uring syscalls are not allowlisted.

## Landlock filesystem write-jail (`--fs-jail`)

Landlock is applied in the sandboxed child after `sandbox_drop_caps()` (which
sets `PR_SET_NO_NEW_PRIVS`, required by Landlock) and before seccomp/exec.

- ABI query: `landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION)`
  returns 3 on the tested kernel. Handled rights are masked by ABI:
  v1 bits 0..12, v2 adds `REFER` (13), v3 adds `TRUNCATE` (14).
- Rules (`landlock_add_rule` with `LANDLOCK_RULE_PATH_BENEATH`):
  1. `/` allows only `EXECUTE | READ_FILE | READ_DIR` — reads and execution
     stay host-wide, writes do not.
  2. `--workspace` allows all handled rights, and its `realpath()` is added as
     a second rule so symlinked/resolved paths both work.
  3. `/dev/null` allows `WRITE_FILE | READ_FILE | TRUNCATE` (best effort; a
     failed file rule is ignored).
- `landlock_restrict_self(ruleset_fd, 0)` enforces the ruleset for the process
  and all descendants.
- Modes: `auto` (default) enforces only when `--workspace` is given, otherwise
  reports `landlock=skipped`; `strict` enforces even without `--workspace`
  (read-only filesystem, only `/dev/null` writable); `off` disables it.
  `--no-sandbox` skips Landlock.
- If Landlock is unsupported (`ENOSYS`/`EOPNOTSUPP`), the jail is skipped
  gracefully and the trace reports `landlock=unsupported` (nothing is printed
  unless `HEMERA_SANDBOX_TRACE` is enabled). Other Landlock setup failures exit
  125 with a diagnostic.

## cgroup v2 enforcement (`--no-cgroup` to opt out)

Enabled by default when a writable delegated cgroup base is usable:

- Candidate bases, tried in order:
  1. `$HEMERA_CGROUP_BASE` (if non-empty)
  2. `/sys/fs/cgroup/user.slice/user-<uid>.slice/user@<uid>.service`
  3. `/sys/fs/cgroup/user.slice/user-<uid>.slice/user@<uid>.service/app.slice`
  4. `/sys/fs/cgroup/user.slice/user-<uid>.slice`
- The first candidate where `<base>/hemera-<pid>-<seq>` can be created and the
  required limit files can be written is used.
- Limit files:
  - `memory.max = max_as_mb * 1024 * 1024` when `--max-as-mb`/`--memory-mb`
    is greater than 0;
  - `pids.max = max_pids` (default 4096, or explicit `--max-pids`/`--pids-max`);
  - `memory.swap.max = 0` and `memory.oom.group = 1` (best effort, failures
    ignored).
- Attachment: the intermediate supervisor writes its own PID to
  `<cgroup>/cgroup.procs` **before** `unshare(CLONE_NEWUSER)` and before
  forking PID 1, so PID 1 and every adapter descendant inherit the cgroup.
  Writing from inside the user namespace or from a process outside the
  delegated subtree is denied by cgroupfs (see limits).
- Launching from outside the delegated subtree (for example WSL's
  `/init.scope`): cgroup v2 denies unprivileged migration into
  `user@<uid>.service` from outside its hierarchy. When cgroups are enabled
  and the helper is not already inside `/user.slice/user-<uid>.slice/`, the
  main process probes `systemd-run --user --scope` and re-execs itself once
  through it. `systemd-run --scope` moves itself (same PID, same parent) into
  a transient `app.slice/run-*.scope` and execs the helper, so `PDEATHSIG`,
  stdin/stdout/stderr and exit status keep working, and the helper can then
  migrate into its `hemera-*` cgroup. `HEMERA_SANDBOX_CGROUP_REEXEC=1` is set
  for the child (and unset before exec'ing the adapter) to prevent recursion.
  If `systemd-run`/user D-Bus is unavailable, the helper falls through and
  cgroup enforcement is skipped gracefully.
- Cleanup: after the intermediate exits, the main process removes the cgroup
  directory with `rmdir`, retrying briefly on `EBUSY`/`ENOTEMPTY`.
- If no candidate works or cgroup migration is denied, enforcement is skipped
  gracefully (trace `cgroup=skipped`). `--no-cgroup` disables it explicitly
  (trace `cgroup=off`).

## Guarantees

- Separate PID, UTS, IPC, network, mount, and user namespaces per invocation.
- Hostname inside is `hemera-cell`; host hostname is unchanged.
- The new network namespace contains only a loopback interface (normally down
  unless the adapter brings it up); host and other sandboxes' interfaces are
  not visible.
- Mount propagation is private, so mounts made inside cannot propagate to the
  host mount namespace. (`mount` itself is blocked by seccomp basic.)
- No capabilities after startup; `NoNewPrivs=1` prevents privilege gain via
  setuid/setgid/file capabilities for the program and its descendants.
- **Filesystem write-jail (when Landlock is enforced).** With `--workspace`
  and the default `--fs-jail auto` (or `strict`), writes, creates, removes,
  renames and truncates outside the workspace fail with `EACCES`/`EPERM`.
  Reads and execution remain allowed host-wide, and `/dev/null` remains
  writable. With `--fs-jail strict` and no workspace, the filesystem is
  read-only except `/dev/null`.
- **cgroup v2 limits (when a delegated cgroup is usable).** The supervisor,
  PID 1 and all adapter descendants live in `<base>/hemera-<pid>-<seq>` with
  `memory.max`, `pids.max`, `memory.swap.max=0` (best effort) and
  `memory.oom.group=1` (best effort). The empty cgroup directory is removed
  after normal exit.
- Bounded memory address space, CPU time, process count, file descriptors, and
  core dumps via rlimits, plus cgroup `memory.max`/`pids.max` when active.
- `--seccomp basic` blocks namespace creation and privileged/kernel-attack
  syscalls not on the allowlist.
- **Die with parent.** `PR_SET_PDEATHSIG(SIGKILL)` is armed at every level:
  main against the daemon, the intermediate supervisor against main, and the
  PID 1 grandchild against the intermediate (using a pipe-guarded race check
  because a PID-namespaced child cannot observe its parent via `getppid()`).
  `--no-sandbox` also arms main and its exec'd adapter against its parent. If
  the daemon is killed with `SIGKILL`, the whole tree (`hemesandbox` parent,
  intermediate, PID 1, and the adapter) dies promptly (milliseconds, well
  under 1 s) instead of lingering as orphans. With `--seccomp basic` the
  adapter cannot weaken this: `prctl(PR_SET_PDEATHSIG, ...)` returns `EPERM`.
  This assumes the spawning parent thread lives as long as the parent process
  (true for the single-threaded Hemera daemon); `PDEATHSIG` fires when the
  creating thread exits.
- On `hemesandbox` death (including `SIGKILL`), `PDEATHSIG` tears down the
  intermediate and the sandboxed PID 1, and the kernel kills the PID namespace.
- Stdin/stdout/stderr and exit status are preserved end-to-end.

## Limits (read before relying on this for untrusted code)

- **Read access is host-wide; Landlock is a write-jail only.** There is no
  `pivot_root`, `chroot`, or mount-namespace rootfs, so the adapter can read
  (and execute) anything the invoking user can read. Writes are confined to
  `--workspace` only when Landlock is enforced: `auto` without `--workspace`
  skips the jail, `--fs-jail off` disables it, and kernels without Landlock
  skip it gracefully (`landlock=unsupported`). `/tmp` is **not** writable
  unless it is (inside) the workspace; `/dev/null` is the explicit writable
  exception. Landlock applies to filesystem operations only (no network or
  ioctl mediation), does not inspect already-open inherited descriptors
  (stdin/stdout/stderr pipes keep working), and cannot restrict reads.
- **Process class isolation, not hardened multi-tenancy.** This is a
  lightweight containment layer for buggy or semi-trusted adapters (namespaces,
  no capabilities, seccomp allowlist, Landlock write-jail, rlimits and
  delegated cgroup limits), not a defense against kernel exploits, side
  channels, or a determined local attacker sharing the same host user.
- **Shared host user / DAC.** Inside the user namespace uid 0 maps to the
  invoking host uid, so host file ownership and DAC apply as that user. A
  sandboxed process can still signal only processes it has permission to
  signal; PID namespace isolation prevents seeing/signalling host processes
  except through host kernel rules.
- **Resource limits: rlimits plus optional delegated cgroups.** `RLIMIT_AS`
  limits virtual address space per process, not total RSS, and is inherited by
  children. cgroup `memory.max` (RSS/page cache), `pids.max`, and best-effort
  `memory.swap.max=0` / `memory.oom.group=1` apply only when a delegated cgroup
  base is usable and migration is allowed. There is no cgroup CPU/IO controller
  flag yet (`--cpu-secs` is only `RLIMIT_CPU`), no global budget across
  sandboxes, and `RLIMIT_NPROC` is per-user accounting whose behavior can vary
  across user namespaces. The cgroup also contains the intermediate supervisor,
  so `pids.max` counts it too.
- **cgroup v2 migration and the `systemd-run` re-exec.** Creating the cgroup
  directory and writing limits succeeds in the delegated
  `user@1000.service`, but cgroup v2 requires write access at the common
  ancestor of the source and destination cgroups when moving a process.
  A process launched from `/init.scope` (including a daemon started directly
  from WSL) therefore gets `EACCES` writing `cgroup.procs` directly.
  `hemesandbox` handles this by re-execing itself through
  `systemd-run --user --scope` when cgroups are enabled and it is outside the
  user slice; this adds one transient `run-*.scope` unit per invocation and
  requires `systemd-run` plus a working user D-Bus session. If that re-exec is
  unavailable, the helper does not fail: it falls back to running without
  cgroups (`cgroup=skipped`). The test harness likewise re-executes itself
  under a transient user scope when possible to avoid per-invocation
  re-execs; `HEMERA_TEST_NO_SCOPE=1` disables that and exercises the helper's
  own re-exec path instead.
- **cgroup directory cleanup after SIGKILL.** The parent removes the cgroup
  directory after a normal wait/exit. If `hemesandbox` itself is `SIGKILL`ed
  (including the die-with-parent tests and a daemon `kill -9`), no process
  remains to `rmdir` it, so an empty `hemera-<pid>-<seq>` cgroup directory can
  be left behind; it can be removed manually once empty. No cgroup namespace
  is used, so the adapter can read its own `/proc/self/cgroup` and cgroup
  limit files (read-only visibility is intentional and tested).
- **PID 1 signal semantics.** The adapter runs as PID 1 of its PID namespace.
  Linux ignores unhandled signals sent from inside the namespace to PID 1
  (including a self-sent `SIGKILL`); only `SIGKILL`/`SIGSTOP` sent from an
  ancestor PID namespace (or a signal with an installed handler) is delivered.
  Synchronous faults such as `SIGSEGV` still terminate it. Adapters that need
  graceful `SIGTERM` should install a handler. To stop a stuck adapter,
  terminate `hemesandbox` itself (`SIGKILL` works and the PDEATHSIG chain kills
  the whole sandbox) or send `SIGKILL` from the host/ancestor namespace;
  `SIGTERM` alone to the sandboxed PID 1 without a handler is ignored.
- **Seccomp is x86_64-only.** On other architectures the filter kills every
  syscall. The allowlist is curated for Python 3.12/glibc/dash and the Blood
  0.0.27 runtime; a static binary or adapter using an unusual syscall may need
  an allowlist addition. `--seccomp none` exists for diagnosis only.
- **`clone3` and `clone` namespace checks.** `clone3` always returns `ENOSYS`.
  The `clone` check inspects only the low 32 bits of the flags argument; all
  namespace flags fit there. `unshare` and `setns` are not allowlisted.
- **Mount namespace is otherwise shared.** The mount tree is the host's
  (recursively private propagation only). `/proc` is inherited from the host
  mount, so some `/proc` files describe host-wide objects even though PID and
  network lookups (`/proc/self/...`, `/proc/net/...`) are namespace-aware.
- **`--no-sandbox`, `--seccomp none`, `--fs-jail off`, and `--no-cgroup` are
  not security boundaries.** `--no-sandbox` skips namespaces, capability
  dropping, Landlock and seccomp (rlimits and cgroups still apply unless
  `--no-cgroup`); `--seccomp none` keeps namespaces/Landlock but installs no
  filter; `--fs-jail off` leaves filesystem writes unrestricted. With
  `--seccomp none` or `--no-sandbox` an adapter can call
  `prctl(PR_SET_PDEATHSIG, 0)` and defeat the die-with-parent cascade. Use
  these modes only for debugging. Normal adapters still die with their parent.
- **Environment is inherited**, including `PATH` and any secrets the daemon
  passes to the adapter. No environment scrubbing is performed.
- **No seccomp user-notification, no syscall argument pointer filtering.**
  Seccomp can inspect only scalar syscall arguments (used for `clone` flags);
  paths and pointers passed to allowed syscalls are not filtered.
- **x86_64, Linux 6.6 WSL2 tested.** Requires unprivileged user namespaces to
  be enabled; if `unshare(CLONE_NEWUSER)` fails, startup fails with exit 125
  and a diagnostic. Rootless container runtimes or restricted seccomp profiles
  may block `unshare`, in which case `--no-sandbox` is the only fallback.
- **Single-threaded helper.** `hemesandbox` itself uses fork/wait only and
  does not install signal handlers or forward signals. It relies on
  `PDEATHSIG` for teardown when the daemon kills it.

## Files

- `hemesandbox.c` — CLI parsing, parent/intermediate/grandchild orchestration,
  status propagation, diagnostics.
- `sandbox_ns.h`, `sandbox_ns.c` — user namespace setup and uid/gid maps,
  mount/PID/net/UTS/IPC namespaces, private mount propagation, hostname,
  PID 1 fork with `PDEATHSIG`.
- `sandbox_policy.h`, `sandbox_policy.c` — rlimits, capability drop +
  `no_new_privs`, seccomp-bpf basic allowlist.
- `sandbox_fs.h`, `sandbox_fs.c` — Landlock ABI query, ruleset/rules for `/`,
  `--workspace` (+ `realpath`), `/dev/null`, and `landlock_restrict_self`.
- `sandbox_cgroup.h`, `sandbox_cgroup.c` — delegated cgroup base detection,
  cgroup directory/limit creation, PID attachment, cleanup.
- `test_sandbox.sh` — end-to-end shell test suite (auto-reexecs under a
  transient user systemd scope when needed for cgroup tests).

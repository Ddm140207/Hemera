# hemesandbox.exe — Windows Job Object launcher

`bin\hemesandbox.exe` is the native Windows counterpart of the Linux
`bin\hemesandbox` helper. The Hemera daemon spawns it with pipes on
stdin/stdout/stderr; it creates the actor adapter suspended, places it in a
Windows **Job Object** with enforced limits, resumes it, passes
stdin/stdout/stderr through unchanged, waits for it, and exits with the
adapter's exit code (or `125`/`126`/`127` for setup/exec failures).

It is a single self-contained executable (`hemesandbox_win.c`) that depends
only on `KERNEL32.dll`. No Visual Studio IDE, runtime, or installer is needed.

## Files

- `c\hemesandbox_win.c` — the complete helper (CLI, Job Object, handle-list
  stdio inheritance, parent watchdog).
- `c\test_sandbox_win.ps1` — end-to-end PowerShell 7 test suite (28 checks).
- `c\README_WINDOWS.md` — this document.
- `bin\hemesandbox.exe` — compiled output.

The Linux helper (`hemesandbox.c`, `sandbox_ns.*`, `sandbox_policy.*`,
`bin\hemesandbox`) is unchanged and independent.

## Build

From any PowerShell 7 prompt (no Developer Command Prompt needed):

```powershell
$build  = Join-Path $env:TEMP 'hemera-winsandbox-build'
New-Item -ItemType Directory -Force $build | Out-Null
$bat    = Join-Path $build 'build.cmd'
@'
@echo off
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul
"C:\Users\pator\AppData\Local\Temp\opencode\llvm\clang+llvm-18.1.8-x86_64-pc-windows-msvc\bin\clang-cl.exe" /nologo /O2 /W4 /WX /std:c17 /Fe:"C:\Users\pator\Desktop\HEMERA\hemera\bin\hemesandbox.exe" "C:\Users\pator\Desktop\HEMERA\hemera\c\hemesandbox_win.c" /link /SUBSYSTEM:CONSOLE kernel32.lib
'@ | Set-Content -LiteralPath $bat -Encoding ascii
Push-Location $build; & cmd.exe /d /c $bat; $rc = $LASTEXITCODE; Pop-Location
"compile exit: $rc"
```

The object file lands in `%TEMP%\hemera-winsandbox-build`, not in the repo.
`cl.exe` with `/O2 /W4 /WX` works as well: replace the `clang-cl.exe` path with
`cl` (both are inside the `vcvars64.bat` environment).

Verified toolchain: clang-cl 18.1.8, MSVC 14.44, Windows SDK 10.0.26100,
Windows 11 (NT 10.0.26300). Compiled with zero warnings under `/W4 /WX`.
`dumpbin /dependents` shows only `KERNEL32.dll`.

## CLI

```text
hemesandbox [--workspace DIR] [--memory-mb N] [--pids-max N] [--cpu-secs N]
            [--no-job] [--seccomp none|basic] [--] PROGRAM [ARGS...]
```

| Option | Meaning | Default |
| --- | --- | --- |
| `--workspace DIR` | Child working directory (`CreateProcessW lpCurrentDirectory`). The helper checks that `DIR` exists and is a directory first; missing or non-directory is a setup error (exit 125). Alias: `--workspace=DIR`. | inherit helper cwd |
| `--memory-mb N` | Job memory limit in MiB: sets both `JOB_OBJECT_LIMIT_PROCESS_MEMORY` (`ProcessMemoryLimit = N MiB`) and `JOB_OBJECT_LIMIT_JOB_MEMORY` (`JobMemoryLimit = N MiB`). `N=0` means unset. Aliases: `--max-as-mb`, `--memory-mb=N`, `--max-as-mb=N`. | unlimited |
| `--pids-max N` | `JOB_OBJECT_LIMIT_ACTIVE_PROCESS` with `ActiveProcessLimit = N`: maximum number of processes simultaneously active in the job (the adapter itself counts as one). `N=0` uses the default `4096`. Aliases: `--max-pids`, `--opt=N`. | `4096` |
| `--cpu-secs N` | `JOB_OBJECT_LIMIT_JOB_TIME` with `PerJobUserTimeLimit = N * 10,000,000` (100 ns units): total user-mode CPU seconds for all processes in the job. `N=0` means unset. | unlimited |
| `--no-job` | Debug only: do not create/assign a Job Object. `--memory-mb`, `--pids-max`, `--cpu-secs` are ignored; `--workspace` and stdio pass-through still work. The parent watchdog can then only terminate the direct child. | off |
| `--seccomp none\|basic` | Accepted and validated for command-line compatibility with the Linux helper (the daemon passes `--seccomp basic` unconditionally). Ignored on Windows; there is no seccomp equivalent here. | ignored |
| `--help`, `-h` | Print usage to stdout and exit 0. | — |
| `--` | End of options; the next argument is `PROGRAM`. | — |

Options may also be written as `--option=value`. Option parsing stops at the
first non-option argument or at `--`; everything after `PROGRAM` is passed to
the program unchanged (including strings that look like options). Unknown
options, missing option values, non-numeric/negative/out-of-range numbers, an
invalid `--seccomp` value, or a missing `PROGRAM` print a diagnostic to stderr
and exit `125`.

### Exit status

- The adapter's 32-bit exit code (`GetExitCodeProcess`), returned unchanged.
  An adapter killed by an unhandled exception returns its NTSTATUS value
  (e.g. `0xC0000005`); a job-limit kill returns the job/kill status
  (e.g. `0xC0000044` for `--cpu-secs` exhaustion).
- `125`: option error, missing/non-directory workspace, parent already gone at
  startup, job object creation/configuration failure, std-handle setup
  failure, `AssignProcessToJobObject` failure, `ResumeThread` failure, or
  watchdog thread creation failure. Diagnostics go to stderr with a
  `hemesandbox: ...` prefix and, for Win32 errors, `(error N: message)`.
- `126`: `PROGRAM` was found but could not be executed (`ERROR_ACCESS_DENIED`,
  `ERROR_BAD_EXE_FORMAT`, `ERROR_EXE_MACHINE_TYPE_MISMATCH`,
  `ERROR_ELEVATION_REQUIRED`). Note that `.py`/`.cmd` scripts are not PE
  images: launch them through their interpreter (`python script.py`), exactly
  as the daemon does.
- `127`: `PROGRAM` was not found (`ERROR_FILE_NOT_FOUND`,
  `ERROR_PATH_NOT_FOUND`).

Diagnostics are written as UTF-8 to the inherited stderr handle (or via
`WriteConsoleW` when stderr is a real console); the helper never writes to
stdout except for `--help`.

### Program lookup

- A bare `PROGRAM` name with no path separator (`python`, `node`) is passed to
  `CreateProcessW` with `lpApplicationName = NULL`, so Windows searches: the
  helper's directory, the helper's current directory, `System32`, the Windows
  directory, then `PATH` (`.exe` is appended automatically). This is Windows'
  own search order, not `execvp`'s.
- A path-qualified `PROGRAM` (`C:\...\python.exe`, `.\tool.exe`,
  `sub\tool`) is resolved by the helper before launch: relative paths are
  resolved against `--workspace` when given (otherwise the helper's cwd), so
  `--workspace DIR` plus a relative program path behaves like the Linux
  chdir-then-exec. If the final component has no extension, `.exe` is
  appended. Such a program is launched with `lpApplicationName` set to the
  resolved path (no `PATH` search).
- The child's command line is built from `PROGRAM` and its arguments using the
  standard MSVC CRT quoting rules (arguments with spaces, tabs, quotes, empty
  arguments, and embedded/trailing backslashes round-trip exactly). Command
  lines longer than 32,767 characters fail with exit `125`.
- The helper is compiled with `wmain` and works in UTF-16 throughout, so
  Unicode workspace paths and arguments survive intact.

### Example: the daemon's exact invocation

`src/runtime.blood` builds the following for Linux; the identical command
line works unchanged on Windows (including `--seccomp basic`, which
`hemesandbox.exe` accepts and ignores):

```text
C:\Users\pator\Desktop\HEMERA\hemera\bin\hemesandbox.exe ^
    --workspace <actor-workspace-dir> ^
    --memory-mb 256 --pids-max 64 --seccomp basic ^
    -- python C:\Users\pator\Desktop\HEMERA\hemera\adapters\python_adapter.py
```

The daemon must spawn it with pipes for stdin/stdout (and stderr null or a
pipe) and speak NDJSON AAP v1 on them. Only `hemesandbox.exe` itself needs to
be found (e.g. `<exe dir>\bin\hemesandbox.exe` or `HEMERA_SANDBOX_BIN`); note
that the Linux lookup uses `read_link("/proc/self/exe")`, which has no
Windows equivalent — use `GetModuleFileNameW` or an explicit path there.

## How it works

1. **Parse options** and validate `--workspace` (`GetFileAttributesW`, must
   have `FILE_ATTRIBUTE_DIRECTORY`).
2. **Arm the parent watchdog.** The helper finds its parent PID with
   `NtQueryInformationProcess(ProcessBasicInformation)`
   (`InheritedFromUniqueProcessId`), falling back to
   `CreateToolhelp32Snapshot`. It opens the parent with `SYNCHRONIZE`. If the
   parent has already exited, the helper exits `125` (same startup-race guard
   as the Linux `PDEATHSIG` re-check). If the parent cannot be opened
   (e.g. access denied), the helper runs without a watchdog.
3. **Create the Job Object** (unless `--no-job`) with
   `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION`
   plus the requested memory / active-process / job-time limits, applied via
   `SetInformationJobObject(JobObjectExtendedLimitInformation)`.
4. **Prepare stdio.** The helper's stdin/stdout/stderr handles are duplicated
   as inheritable handles (`DuplicateHandle`), or replaced with `NUL` if the
   helper has no such handle. A deduplicated list of exactly those three
   handles is placed in a `STARTUPINFOEXW` attribute list via
   `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`.
5. **Create the child suspended** with
   `CREATE_SUSPENDED | CREATE_NEW_PROCESS_GROUP | EXTENDED_STARTUPINFO_PRESENT`,
   `bInheritHandles = TRUE`, `STARTF_USESTDHANDLES`, and
   `lpCurrentDirectory = --workspace`. Because of the handle list, the child
   inherits only those three handles — not the job handle, the parent
   watchdog handle, or any other inheritable handle the daemon may hold.
   Duplicating the handles also means the adapter receives the daemon's pipe
   even if the daemon created it non-inheritable.
6. **Assign to the Job while suspended** (`AssignProcessToJobObject`), then
   `ResumeThread`. The child cannot execute a single instruction outside the
   job. On any failure here the child is terminated and the helper exits `125`.
7. **Start the watchdog thread**, then wait (`WaitForSingleObject(INFINITE)`),
   read the exit code (`GetExitCodeProcess`), and return it.
8. **On helper exit**, the job handle closes. With `KILL_ON_JOB_CLOSE`,
   Windows terminates every process still in the job — including descendants
   the adapter left behind after the direct child exited.

### Cleanup guarantees

- **Adapter dies with the helper.** Killing `hemesandbox.exe` (for example
  `TerminateProcess` from the daemon's `abort_child`) closes the job handle
  and the whole job is terminated by the kernel. `--no-job` does not have
  this guarantee.
- **Adapter dies with the daemon.** The watchdog thread blocks on the parent
  process handle. When the daemon exits or is killed, the watchdog calls
  `TerminateJobObject(job, 1)` and exits the helper immediately (it also
  closes the job handle). Measured latency from killing the parent to both
  `hemesandbox.exe` and the sleeping adapter being gone: **~5 ms** (threshold
  in the test suite: 1.5 s).
- **No orphans after normal exit.** When the direct child exits, the helper
  returns and the job closes, killing any remaining descendants in the job.
- **Pipes are not leaked.** Only stdin/stdout/stderr are inherited by the
  child, so other inheritable handles in the daemon cannot keep pipes open
  and cause hangs.

## Known limits (read before relying on this for untrusted code)

- **No filesystem jail, no restricted token.** This first version is a
  process/resource containment launcher, not a security boundary. The adapter
  runs with the daemon's full user token, at normal integrity level, and can
  read/write anything the user can, open network sockets, load DLLs, etc.
  There is no AppContainer, low-integrity token, restricted token, ACL
  lockdown, or filesystem virtualization. `--workspace` is only a working
  directory. Do not run untrusted adapters with it as-is.
- **No seccomp/syscall filtering.** `--seccomp none|basic` is accepted for
  CLI compatibility and ignored. There is no Windows equivalent of the Linux
  seccomp allowlist, capability drop, or `no_new_privs` in this helper.
- **Job memory is commit charge, not working set.** `ProcessMemoryLimit` and
  `JobMemoryLimit` cap committed virtual memory (private bytes) per process
  and for the whole job. A process can still have a large resident working
  set backed by a file mapping, and the limit is not a total-RAM or
  page-file quota. When the limit is hit, allocations fail (typically a
  Python `MemoryError` or a commit-limit exception), it is not a preemptive
  kill.
- **`--pids-max` counts processes, not threads.** `ActiveProcessLimit`
  includes the adapter itself (`--pids-max 2` allows the adapter plus one
  concurrent child process). Creating a process beyond the limit fails with
  `ERROR_NOT_ENOUGH_QUOTA` (Win32 error 1816, surfaced in Python as
  `OSError`). There is no per-thread limit. The default is `4096` even when
  the flag is omitted.
- **`--cpu-secs` is user-mode job time.** `JOB_OBJECT_LIMIT_JOB_TIME` covers
  user-mode CPU across the job, not kernel time or wall-clock time, and it is
  enforced when the job account is charged (the process is terminated with
  `STATUS_QUOTA_EXCEEDED`, e.g. exit code `0xC0000044`). It is not a
  wall-clock timeout; the daemon's own per-request timeouts still apply.
- **Nested jobs.** If the daemon itself runs inside another Job Object
  (terminals, CI runners, some service hosts), Windows 8+ supports assigning
  a child job inside it; if policy forbids it, `AssignProcessToJobObject`
  fails, the helper prints a diagnostic and exits `125`. Some limits (notably
  job-wide memory/time accounting) may be combined differently when nested;
  `KILL_ON_JOB_CLOSE` and `ActiveProcessLimit` still apply to this job.
- **`--no-job` is debug-only.** No limits are enforced, descendants are not
  tracked or killed, and the watchdog can only terminate the direct child.
- **PATH search differs from `execvp`.** Bare program names use Windows'
  `CreateProcess` search order (helper directory and `System32` before
  `PATH`), and `.exe` is appended automatically. Forward-slash paths and
  spaces in paths are supported through CRT quoting. Scripts (`.py`, `.cmd`,
  `.bat`) are not directly launchable through `lpApplicationName`; invoke
  their interpreter (`python script.py`) as the daemon already does.
- **Watchdog depends on the creator process.** The watched parent is whoever
  called `CreateProcess` to start `hemesandbox.exe`. If the daemon spawns it
  from a process/thread that exits while the daemon keeps running (e.g. via
  an intermediary launcher), the watchdog will treat that creator's exit as
  daemon death and tear the adapter down — which is the desired behavior for
  the daemon's own direct spawn but should be kept in mind. If the parent
  handle cannot be opened, the helper runs without a watchdog (kill-on-close
  still protects against helper termination).
- **Environment is inherited** unchanged, including `PATH` and any secrets.
- **Path length / command line limits.** No long-path (`\\?\`) normalization
  is made for `--workspace` or program paths (standard ~260-character path
  limits apply). Command lines over 32,767 characters fail with exit `125`.
- **No console window suppression.** The helper does not pass
  `CREATE_NO_WINDOW`; a console-subsystem program launched from an
  interactive console shares that console. When launched by the daemon
  (a GUI-subsystem process or one using `CREATE_NO_WINDOW`), no window is
  created.
- **Single adapter architecture.** The helper itself is x64
  (`clang-cl` x64 target); adapters can be any executable `CreateProcessW`
  can start, subject to `.exe` resolution rules above.

## Tests

Run from PowerShell 7 (no admin rights required, ~15 s):

```powershell
pwsh -NoProfile -File C:\Users\pator\Desktop\HEMERA\hemera\c\test_sandbox_win.ps1
```

The script creates `%TEMP%\hemera-winsandbox-<guid>`, uses only `python` from
`PATH` plus the bundled `adapters\python_adapter.py`, prints `PASS`/`FAIL` per
check, cleans up all temporary files, and exits non-zero on any failure.

Coverage (28 checks):

1. `--help` exits 0 and prints usage.
2. Echo round-trip through piped stdin/stdout; stdout and stderr stay separate
   pipes.
3. Exit code propagation (`42`).
4. `--workspace` sets the child's cwd; missing workspace and file-as-workspace
   exit `125`; relative path-qualified program resolves inside the workspace;
   missing extension gets `.exe` appended.
5. Missing program exits `127`.
6. `--memory-mb 64` denies a 300 MB allocation (`MemoryError`, exit 1);
   `--memory-mb 512` succeeds; `--max-as-mb=512` alias and `--opt=value`
   syntax work.
7. `--pids-max 2` makes extra `subprocess.Popen` calls fail with `OSError`
   (WinError 1816); `--pids-max 32` allows 10 concurrent children.
8. Parent-death cleanup: a Python launcher starts `hemesandbox.exe` running a
   sleeping Python child that writes its PID to a file; the launcher is killed
   with `Stop-Process -Force`; within 1.5 s both `hemesandbox.exe` and the
   sleeping child are gone.
9. Killing `hemesandbox.exe` itself terminates the adapter within 1.5 s
   (`KILL_ON_JOB_CLOSE`).
10. Real AAP v1 adapter (`adapters\python_adapter.py`) through
    `hemesandbox.exe --workspace ... --memory-mb 256 --pids-max 64 --seccomp basic`:
    `ready` → `restore`/`restored` → deliver `inc` → `ack` with state
    `{"count":1,"kv":{}}` → `quiesce`/`checkpoint` → `shutdown` → exit 0.
11. `--no-job` runs without a Job Object (cwd + stdio still work).
12. Invalid flags exit `125` (unknown option, missing values, non-numeric and
    negative numbers, out-of-range `--pids-max`, missing `PROGRAM`, invalid
    `--seccomp` value).

Latest run: **28 passed, 0 failed** (exit 0).

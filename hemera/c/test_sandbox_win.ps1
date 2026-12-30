#requires -Version 7.0
<#
    End-to-end tests for bin\hemesandbox.exe (Windows Job Object launcher).

    Usage:
        pwsh -NoProfile -File c\test_sandbox_win.ps1

    All temporary files live under $env:TEMP\hemera-winsandbox-<guid> and are
    removed afterwards.  Prints PASS/FAIL per check and exits non-zero when any
    check fails.
#>
[CmdletBinding()]
param(
    [string]$Helper = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\hemesandbox.exe')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$Adapter  = Join-Path $RepoRoot 'adapters\python_adapter.py'
$Python   = (Get-Command python -ErrorAction Stop).Source

$script:passed = 0
$script:failed = 0
$script:failures = [System.Collections.Generic.List[string]]::new()

function Write-Result {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    if ($Ok) {
        $script:passed++
        Write-Host ("PASS  " + $Name)
    }
    else {
        $script:failed++
        $script:failures.Add($Name)
        if ($Detail) { Write-Host ("FAIL  " + $Name + " -- " + $Detail) }
        else { Write-Host ("FAIL  " + $Name) }
    }
}

# Run a process with optional stdin, capturing stdout/stderr and exit code.
function Invoke-Proc {
    param(
        [Parameter(Mandatory)][string]$File,
        [string[]]$Arguments = @(),
        [AllowNull()][string]$StdIn = $null,
        [int]$TimeoutMs = 30000
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new($File)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute         = $false
    $psi.RedirectStandardInput   = $true
    $psi.RedirectStandardOutput  = $true
    $psi.RedirectStandardError   = $true
    $psi.CreateNoWindow          = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if ($null -ne $StdIn) { $proc.StandardInput.Write($StdIn) }
    $proc.StandardInput.Close()

    $timedOut = -not $proc.WaitForExit($TimeoutMs)
    if ($timedOut) {
        try { $proc.Kill($true) } catch { }
    }
    $proc.WaitForExit()
    $exitCode = if ($timedOut) { -999 } else { $proc.ExitCode }
    [pscustomobject]@{
        ExitCode = $exitCode
        StdOut   = $outTask.GetAwaiter().GetResult()
        StdErr   = $errTask.GetAwaiter().GetResult()
        TimedOut = $timedOut
    }
}

function Invoke-Helper {
    param(
        [string[]]$Arguments = @(),
        [AllowNull()][string]$StdIn = $null,
        [int]$TimeoutMs = 30000
    )
    Invoke-Proc -File $Helper -Arguments $Arguments -StdIn $StdIn -TimeoutMs $TimeoutMs
}

function Start-Detached {
    param([Parameter(Mandatory)][string]$File, [string[]]$Arguments = @())
    $psi = [System.Diagnostics.ProcessStartInfo]::new($File)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow  = $true
    [System.Diagnostics.Process]::Start($psi)
}

function Test-ProcessAlive {
    param([int]$ProcessId)
    $null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Stop-PidQuiet {
    param([int]$ProcessId)
    if ($ProcessId -gt 0) {
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    }
}

# Wait until both pid files exist and parse as integers; returns @($helperPid, $childPid) or $null.
function Wait-PidFiles {
    param([string]$HelperFile, [string]$ChildFile, [int]$TimeoutMs = 15000)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ((Test-Path -LiteralPath $HelperFile) -and (Test-Path -LiteralPath $ChildFile)) {
            $h = 0
            $c = 0
            $hs = (Get-Content -Raw -LiteralPath $HelperFile).Trim()
            $cs = (Get-Content -Raw -LiteralPath $ChildFile).Trim()
            if ([int]::TryParse($hs, [ref]$h) -and [int]::TryParse($cs, [ref]$c) -and $h -gt 0 -and $c -gt 0) {
                return @($h, $c)
            }
        }
        Start-Sleep -Milliseconds 25
    }
    return $null
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("hemera-winsandbox-" + [guid]::NewGuid().ToString('N'))
$ws  = Join-Path $tmp 'ws'
New-Item -ItemType Directory -Path $ws -Force | Out-Null

if (-not (Test-Path -LiteralPath $Helper)) {
    Write-Host "FAIL  helper not found: $Helper"
    exit 1
}
if (-not (Test-Path -LiteralPath $Adapter)) {
    Write-Host "FAIL  adapter not found: $Adapter"
    exit 1
}
Write-Host "helper : $Helper"
Write-Host "python : $Python"
Write-Host "tmp    : $tmp"
Write-Host ""

try {
    # ------------------------------------------------------------------ 0. --help
    $r = Invoke-Helper -Arguments @('--help')
    Write-Result 'help exits 0 and prints usage' ($r.ExitCode -eq 0 -and $r.StdOut -match 'Usage: hemesandbox') "exit=$($r.ExitCode) err=[$($r.StdErr.Trim())]"

    # ------------------------------------------------------------------ 1. echo round-trip
    $r = Invoke-Helper -Arguments @('--workspace', $ws, '--', 'python', '-c', 'import sys; print(sys.stdin.readline().strip())') -StdIn "hola-hemera`n"
    Write-Result 'echo round-trip through piped stdin/stdout' ($r.ExitCode -eq 0 -and $r.StdOut.Trim() -eq 'hola-hemera') "exit=$($r.ExitCode) out=[$($r.StdOut.Trim())] err=[$($r.StdErr.Trim())]"

    # Also prove stderr passes through separately from stdout.
    $r = Invoke-Helper -Arguments @('--', 'python', '-c', 'import sys; sys.stdout.write("OUT"); sys.stdout.flush(); sys.stderr.write("ERR"); sys.stderr.flush()')
    Write-Result 'stdout and stderr stay separate pipes' ($r.ExitCode -eq 0 -and $r.StdOut -eq 'OUT' -and $r.StdErr -eq 'ERR') "exit=$($r.ExitCode) out=[$($r.StdOut)] err=[$($r.StdErr)]"

    # ------------------------------------------------------------------ 2. exit code propagation
    $r = Invoke-Helper -Arguments @('--', 'python', '-c', 'import sys; sys.exit(42)')
    Write-Result 'exit code 42 is propagated' ($r.ExitCode -eq 42) "exit=$($r.ExitCode)"

    # ------------------------------------------------------------------ 3. workspace cwd
    $expectedCwd = (Resolve-Path -LiteralPath $ws).Path
    $r = Invoke-Helper -Arguments @('--workspace', $ws, '--', 'python', '-c', 'import os; print(os.getcwd())')
    $gotCwd = $r.StdOut.Trim()
    Write-Result 'child cwd equals --workspace' ($r.ExitCode -eq 0 -and $gotCwd -ieq $expectedCwd) "exit=$($r.ExitCode) got=[$gotCwd] want=[$expectedCwd]"

    $r = Invoke-Helper -Arguments @('--workspace', (Join-Path $tmp 'no-such-workspace'), '--', 'python', '-c', 'pass')
    Write-Result 'missing workspace exits 125' ($r.ExitCode -eq 125) "exit=$($r.ExitCode) err=[$($r.StdErr.Trim())]"

    $fileWs = Join-Path $tmp 'not-a-directory.txt'
    Set-Content -LiteralPath $fileWs -Value 'x' -Encoding ascii
    $r = Invoke-Helper -Arguments @('--workspace', $fileWs, '--', 'python', '-c', 'pass')
    Write-Result 'workspace that is a file exits 125' ($r.ExitCode -eq 125) "exit=$($r.ExitCode) err=[$($r.StdErr.Trim())]"

    # ------------------------------------------------------------------ 4. missing program
    $r = Invoke-Helper -Arguments @('--', 'hemera_no_such_program_12345')
    Write-Result 'missing program exits 127' ($r.ExitCode -eq 127) "exit=$($r.ExitCode) err=[$($r.StdErr.Trim())]"

    # Relative path-qualified program is resolved against --workspace (Linux chdir+exec parity),
    # and ".exe" is appended when the final component has no extension.  A copy of the helper
    # itself is used as the standalone probe executable.
    $probeDir = Join-Path $ws 'sub'
    New-Item -ItemType Directory -Path $probeDir -Force | Out-Null
    Copy-Item -LiteralPath $Helper -Destination (Join-Path $probeDir 'probe_helper.exe')
    $r = Invoke-Helper -Arguments @('--workspace', $ws, '--', '.\sub\probe_helper.exe', '--help')
    Write-Result 'relative path-qualified PROGRAM resolves inside workspace' ($r.ExitCode -eq 0 -and $r.StdOut -match 'Usage: hemesandbox') "exit=$($r.ExitCode) err=[$($r.StdErr.Trim())]"
    $r = Invoke-Helper -Arguments @('--workspace', $ws, '--', '.\sub\probe_helper', '--help')
    Write-Result 'path-qualified PROGRAM without extension gets .exe appended' ($r.ExitCode -eq 0 -and $r.StdOut -match 'Usage: hemesandbox') "exit=$($r.ExitCode) err=[$($r.StdErr.Trim())]"

    # ------------------------------------------------------------------ 5. memory limit
    $alloc = 'x = bytearray(300 * 1024 * 1024); print("ALLOCATED", len(x))'
    $r = Invoke-Helper -Arguments @('--memory-mb', '64', '--', 'python', '-c', $alloc)
    Write-Result '--memory-mb 64 denies a 300 MB allocation' ($r.ExitCode -ne 0 -and $r.StdOut -notmatch 'ALLOCATED') "exit=$($r.ExitCode) out=[$($r.StdOut.Trim())] err=[$($r.StdErr.Trim())]"

    $r = Invoke-Helper -Arguments @('--memory-mb', '512', '--', 'python', '-c', $alloc)
    Write-Result '--memory-mb 512 allows a 300 MB allocation' ($r.ExitCode -eq 0 -and $r.StdOut -match 'ALLOCATED 314572800') "exit=$($r.ExitCode) out=[$($r.StdOut.Trim())] err=[$($r.StdErr.Trim())]"

    $r = Invoke-Helper -Arguments @('--max-as-mb=512', '--', 'python', '-c', 'print("alias-ok")')
    Write-Result '--max-as-mb alias and --opt=value syntax work' ($r.ExitCode -eq 0 -and $r.StdOut.Trim() -eq 'alias-ok') "exit=$($r.ExitCode) out=[$($r.StdOut.Trim())]"

    # ------------------------------------------------------------------ 6. active process limit
    $spawnScript = Join-Path $tmp 'spawn_many.py'
    @'
import subprocess, sys
n = int(sys.argv[1])
procs = []
rc = 0
try:
    for _ in range(n):
        procs.append(subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"],
                                      stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    print("SPAWNED", len(procs), flush=True)
except OSError as exc:
    print("OSERROR", getattr(exc, "winerror", None), flush=True)
    rc = 3
finally:
    for p in procs:
        try: p.kill()
        except Exception: pass
    for p in procs:
        try: p.wait(timeout=5)
        except Exception: pass
sys.exit(rc)
'@ | Set-Content -LiteralPath $spawnScript -Encoding utf8

    $r = Invoke-Helper -Arguments @('--workspace', $ws, '--pids-max', '2', '--', 'python', $spawnScript, '10')
    Write-Result '--pids-max 2 makes extra spawns fail with OSError' ($r.ExitCode -ne 0 -and $r.StdOut -match 'OSERROR') "exit=$($r.ExitCode) out=[$($r.StdOut.Trim())] err=[$($r.StdErr.Trim())]"

    $r = Invoke-Helper -Arguments @('--workspace', $ws, '--pids-max', '32', '--', 'python', $spawnScript, '10')
    Write-Result '--pids-max 32 allows 10 child processes' ($r.ExitCode -eq 0 -and $r.StdOut -match 'SPAWNED 10') "exit=$($r.ExitCode) out=[$($r.StdOut.Trim())] err=[$($r.StdErr.Trim())]"

    # ------------------------------------------------------------------ 7. cleanup when the parent dies
    $sleeper = Join-Path $tmp 'sleeper.py'
    @'
import os, sys, time
target = sys.argv[1]
tmp = target + ".tmp"
with open(tmp, "w", encoding="ascii") as f:
    f.write(str(os.getpid()))
os.replace(tmp, target)
time.sleep(120)
'@ | Set-Content -LiteralPath $sleeper -Encoding utf8

    $launcher = Join-Path $tmp 'launcher.py'
    @'
import os, subprocess, sys
helper, ws, sleeper, pidfile, helperfile, py = sys.argv[1:7]
proc = subprocess.Popen(
    [helper, "--workspace", ws, "--memory-mb", "256", "--pids-max", "16", "--", py, sleeper, pidfile],
    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
with open(helperfile + ".tmp", "w", encoding="ascii") as f:
    f.write(str(proc.pid))
os.replace(helperfile + ".tmp", helperfile)
sys.exit(proc.wait())
'@ | Set-Content -LiteralPath $launcher -Encoding utf8

    # 7a. Kill the parent (launcher) -> watchdog must take down hemesandbox + adapter.
    $childPidFile  = Join-Path $tmp 'sleeper-parentdeath.pid'
    $helperPidFile = Join-Path $tmp 'helper-parentdeath.pid'
    $parentProc = Start-Detached -File $Python -Arguments @($launcher, $Helper, $ws, $sleeper, $childPidFile, $helperPidFile, $Python)
    try {
        $pids = Wait-PidFiles -HelperFile $helperPidFile -ChildFile $childPidFile
        if ($null -eq $pids) {
            Write-Result 'parent death terminates hemesandbox and child within 1.5 s' $false 'pid files were not written in time'
        }
        else {
            $helperPid = $pids[0]
            $childPid  = $pids[1]
            Start-Sleep -Milliseconds 150
            $helperBefore = Test-ProcessAlive -ProcessId $helperPid
            $childBefore  = Test-ProcessAlive -ProcessId $childPid
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            Stop-Process -Id $parentProc.Id -Force
            $helperGone = $false
            $childGone  = $false
            while ($sw.ElapsedMilliseconds -lt 1500) {
                if (-not $helperGone) { $helperGone = -not (Test-ProcessAlive -ProcessId $helperPid) }
                if (-not $childGone)  { $childGone  = -not (Test-ProcessAlive -ProcessId $childPid) }
                if ($helperGone -and $childGone) { break }
                Start-Sleep -Milliseconds 20
            }
            $elapsed = $sw.ElapsedMilliseconds
            $ok = $helperBefore -and $childBefore -and $helperGone -and $childGone
            Write-Result 'parent death terminates hemesandbox and child within 1.5 s' $ok "helper(pid=$helperPid before=$helperBefore gone=$helperGone) child(pid=$childPid before=$childBefore gone=$childGone) elapsed=${elapsed}ms"
        }
    }
    finally {
        if (-not $parentProc.HasExited) { Stop-PidQuiet -ProcessId $parentProc.Id }
        foreach ($f in @($childPidFile, $helperPidFile)) {
            if (Test-Path -LiteralPath $f) {
                $pidValue = 0
                if ([int]::TryParse((Get-Content -Raw -LiteralPath $f).Trim(), [ref]$pidValue)) { Stop-PidQuiet -ProcessId $pidValue }
            }
        }
    }

    # 7b. Kill hemesandbox itself -> KILL_ON_JOB_CLOSE must take down the adapter.
    $childPidFile2  = Join-Path $tmp 'sleeper-helperkill.pid'
    $helperPidFile2 = Join-Path $tmp 'helper-helperkill.pid'
    $parentProc2 = Start-Detached -File $Python -Arguments @($launcher, $Helper, $ws, $sleeper, $childPidFile2, $helperPidFile2, $Python)
    try {
        $pids = Wait-PidFiles -HelperFile $helperPidFile2 -ChildFile $childPidFile2
        if ($null -eq $pids) {
            Write-Result 'killing hemesandbox terminates the adapter via KILL_ON_JOB_CLOSE' $false 'pid files were not written in time'
        }
        else {
            $helperPid = $pids[0]
            $childPid  = $pids[1]
            Start-Sleep -Milliseconds 150
            $childBefore = Test-ProcessAlive -ProcessId $childPid
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            Stop-Process -Id $helperPid -Force
            $childGone = $false
            while ($sw.ElapsedMilliseconds -lt 1500) {
                $childGone = -not (Test-ProcessAlive -ProcessId $childPid)
                if ($childGone) { break }
                Start-Sleep -Milliseconds 20
            }
            $elapsed = $sw.ElapsedMilliseconds
            Write-Result 'killing hemesandbox terminates the adapter via KILL_ON_JOB_CLOSE' ($childBefore -and $childGone) "child(pid=$childPid before=$childBefore gone=$childGone) elapsed=${elapsed}ms"
        }
    }
    finally {
        if (-not $parentProc2.HasExited) { Stop-PidQuiet -ProcessId $parentProc2.Id }
        foreach ($f in @($childPidFile2, $helperPidFile2)) {
            if (Test-Path -LiteralPath $f) {
                $pidValue = 0
                if ([int]::TryParse((Get-Content -Raw -LiteralPath $f).Trim(), [ref]$pidValue)) { Stop-PidQuiet -ProcessId $pidValue }
            }
        }
    }

    # ------------------------------------------------------------------ 8. real AAP adapter
    $aapDriver = Join-Path $tmp 'aap_driver.py'
    @'
import json, subprocess, sys

helper, ws, adapter, python = sys.argv[1:5]

proc = subprocess.Popen(
    [helper, "--workspace", ws, "--memory-mb", "256", "--pids-max", "64", "--seccomp", "basic", "--", python, adapter],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

def send(obj):
    proc.stdin.write((json.dumps(obj, separators=(",", ":")) + "\n").encode("utf-8"))
    proc.stdin.flush()

def recv(what):
    line = proc.stdout.readline()
    if not line:
        err = proc.stderr.read().decode("utf-8", "replace")
        raise SystemExit("unexpected EOF waiting for %s; rc=%r stderr=%r" % (what, proc.poll(), err))
    return json.loads(line.decode("utf-8"))

ready = recv("ready")
assert ready == {"t": "ready", "name": "python-kv", "state_version": 1}, ready

send({"t": "restore", "state": ""})
restored = recv("restored")
assert restored == {"t": "restored"}, restored

send({"t": "deliver", "event": {"event_id": 1, "seq": 1, "kind": "inc", "payload": ""}})
ack = recv("ack")
assert ack.get("t") == "ack" and ack.get("event_id") == 1, ack
assert json.loads(ack["state"]) == {"count": 1, "kv": {}}, ack
assert json.loads(ack["reply"]).get("count") == 1, ack

send({"t": "quiesce"})
cp = recv("checkpoint")
assert cp.get("t") == "checkpoint", cp
assert json.loads(cp["state"]) == {"count": 1, "kv": {}}, cp
assert cp.get("state_version") == 1, cp

send({"t": "shutdown"})
proc.stdin.close()
rc = proc.wait(timeout=15)
err = proc.stderr.read().decode("utf-8", "replace")
assert rc == 0, "exit code %r; stderr=%r" % (rc, err)
print("AAP_OK")
'@ | Set-Content -LiteralPath $aapDriver -Encoding utf8

    $r = Invoke-Proc -File $Python -Arguments @($aapDriver, $Helper, $ws, $Adapter, $Python) -TimeoutMs 30000
    Write-Result 'AAP v1 adapter handshake/deliver/quiesce/shutdown via hemesandbox.exe' ($r.ExitCode -eq 0 -and $r.StdOut -match 'AAP_OK') "exit=$($r.ExitCode) out=[$($r.StdOut.Trim())] err=[$($r.StdErr.Trim())]"

    # ------------------------------------------------------------------ 9. --no-job
    $r = Invoke-Helper -Arguments @('--no-job', '--workspace', $ws, '--memory-mb', '64', '--', 'python', '-c', 'import os, sys; print(os.getcwd()); print(sys.stdin.readline().strip())') -StdIn "nojob`n"
    $lines = @($r.StdOut -split "`r?`n" | Where-Object { $_ -ne '' })
    $noJobOk = ($r.ExitCode -eq 0) -and ($lines.Count -ge 2) -and ($lines[0] -ieq $expectedCwd) -and ($lines[1] -eq 'nojob')
    Write-Result '--no-job runs without a Job Object (cwd + stdio still work)' $noJobOk "exit=$($r.ExitCode) out=[$($r.StdOut.Trim())] err=[$($r.StdErr.Trim())]"

    # ------------------------------------------------------------------ 10. invalid flags -> 125
    $badFlags = @(
        @{ Name = 'unknown option';            Args = @('--bogus', '--', 'python', '-c', 'pass') },
        @{ Name = 'missing --workspace value'; Args = @('--workspace') },
        @{ Name = 'non-numeric --memory-mb';   Args = @('--memory-mb', 'abc', '--', 'python', '-c', 'pass') },
        @{ Name = 'negative --memory-mb';      Args = @('--memory-mb', '-5', '--', 'python', '-c', 'pass') },
        @{ Name = 'negative --pids-max';       Args = @('--pids-max', '-1', '--', 'python', '-c', 'pass') },
        @{ Name = 'out-of-range --pids-max';   Args = @('--pids-max', '99999999999', '--', 'python', '-c', 'pass') },
        @{ Name = 'missing --cpu-secs value';  Args = @('--cpu-secs') },
        @{ Name = 'invalid --seccomp value';   Args = @('--seccomp', 'strict', '--', 'python', '-c', 'pass') },
        @{ Name = 'missing PROGRAM';           Args = @('--workspace', $ws) }
    )
    foreach ($case in $badFlags) {
        $r = Invoke-Helper -Arguments $case.Args
        Write-Result ("invalid flags exit 125: " + $case.Name) ($r.ExitCode -eq 125) "exit=$($r.ExitCode) err=[$(($r.StdErr -split "`r?`n")[0])]"
    }
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host ("{0} passed, {1} failed" -f $script:passed, $script:failed)
if ($script:failed -gt 0) {
    Write-Host ("failed checks: " + ($script:failures -join '; '))
    exit 1
}
exit 0

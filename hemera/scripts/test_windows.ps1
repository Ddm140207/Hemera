# Hemera - native Windows compatibility + crash-recovery test suite.
# Usage: pwsh -File scripts/test_windows.ps1 [-Exe .\hemera.exe] [-Python python]
param(
    [string]$Exe = "",
    [string]$Python = "python"
)
$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $Exe) { $Exe = Join-Path $repo "hemera.exe" }
if (-not (Test-Path $Exe)) { throw "hemera.exe not found: $Exe" }
$adapter = Join-Path $repo "adapters\python_adapter.py"
$root = Join-Path ([System.IO.Path]::GetTempPath()) ("hemera-wintest-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
$script:pass = 0; $script:fail = 0
function Check([string]$name, [bool]$cond, [string]$detail = "") {
    if ($cond) { $script:pass++; Write-Output "PASS: $name" }
    else { $script:fail++; Write-Output "FAIL: $name $detail" }
}
function HH([string[]]$a) { $out = & $Exe --root $root @a 2>&1 | Out-String; return @{ code = $LASTEXITCODE; out = $out.Trim() } }
function Start-Daemon {
    # Direct-spawn mode: this suite asserts zero adapter processes alive after each
    # run; warm-pool idle workers are covered by bench_10k.py / dedicated checks.
    $env:HEMERA_DISABLE_ADAPTER_POOL = '1'
    $p = Start-Process -FilePath $Exe -ArgumentList @('--root', $root, 'daemon') -PassThru -WindowStyle Hidden `
        -RedirectStandardError (Join-Path $root 'daemon.err.log') -RedirectStandardOutput (Join-Path $root 'daemon.out.log')
    for ($i = 0; $i -lt 80; $i++) {
        $r = HH @('ping'); if ($r.code -eq 0 -and $r.out -eq 'pong') { break }
        Start-Sleep -Milliseconds 50
    }
    return $p
}
try {
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    $r = HH @('version'); Check "version exits 0" ($r.code -eq 0 -and $r.out -match 'hemera 0\.1\.0')
    $r = HH @('init'); Check "init exits 0" ($r.code -eq 0)
    $d = Start-Daemon
    Check "daemon started and ping works" ($d -and -not $d.HasExited)
    Check "hemerad.addr written" (Test-Path (Join-Path $root 'hemerad.addr'))
    $r = HH @('doctor'); Check "doctor reports windows platform + Job Object profile" ($r.code -eq 0 -and $r.out -match 'platform: windows' -and $r.out -match 'hemesandbox_present: true' -and $r.out -match 'Job Object')
    $r = HH @('actor','create','notes'); Check "create notes" ($r.code -eq 0 -and $r.out -match 'created actor notes')
    $r = HH @('actor','create','notes'); Check "duplicate create rejected" ($r.code -ne 0 -and $r.out -match 'E_EXISTS')
    $null = HH @('actor','send','notes','--kind','add','--payload','{"text":"hola windows"}')
    $null = HH @('actor','send','notes','--kind','add','--payload','{"text":"segundo"}')
    $r = HH @('actor','run','notes'); Check "notes run processes 2 events" ($r.code -eq 0 -and $r.out -match 'processed: 2' -and $r.out -match '"count":2')
    Check "workspace notes.json persisted" ((Get-Content (Join-Path $root 'actors\notes\workspace\notes.json') -Raw) -match 'hola windows')
    $r = HH @('actor','inspect','notes','--json')
    $j = $null; try { $j = $r.out | ConvertFrom-Json } catch {}
    Check "inspect --json parses" ($r.code -eq 0 -and $j -and $j.name -eq 'notes' -and $j.status -eq 'SUSPENDED' -and $j.events_processed -eq 2)
    $r = HH @('actor','send','notes','--kind','list'); $r2 = HH @('actor','run','notes')
    Check "notes list returns both notes" ($r2.code -eq 0 -and $r2.out -match 'hola windows' -and $r2.out -match 'segundo')
    # crash recovery: queue an event, kill -9 the daemon, restart, process exactly once
    $r = HH @('actor','send','notes','--kind','count'); Check "queued event before crash" ($r.code -eq 0)
    Stop-Process -Id $d.Id -Force; Start-Sleep -Milliseconds 300
    $d = Start-Daemon
    $r = HH @('actor','inspect','notes','--json'); $j = $r.out | ConvertFrom-Json
    Check "queued event survived daemon kill" ($j.pending_events -eq 1 -and $j.events_processed -eq 3)
    $r = HH @('actor','run','notes'); Check "surviving event processed once" ($r.code -eq 0 -and $r.out -match 'processed: 1' -and $r.out -match '"count":2')
    $r = HH @('actor','run','notes'); Check "second run processes nothing (dedupe)" ($r.code -eq 0 -and $r.out -match 'processed: 0')
    # python process adapter via compatibility mode (direct child, no kernel sandbox on Windows)
    $r = HH @('actor','create','pykv','--adapter','process','--command',"$Python $adapter",'--fidelity','logical')
    Check "create python adapter actor" ($r.code -eq 0)
    $null = HH @('actor','send','pykv','--kind','inc','--payload','{"by":7}')
    $null = HH @('actor','send','pykv','--kind','put','--payload','{"key":"k","value":"v"}')
    $r = HH @('actor','run','pykv'); Check "python adapter inc+put" ($r.code -eq 0 -and $r.out -match '"count":7' -and $r.out -match '"value":"v"')
    Stop-Process -Id $d.Id -Force; Start-Sleep -Milliseconds 300; $d = Start-Daemon
    $null = HH @('actor','send','pykv','--kind','get','--payload','{"key":"k"}')
    $r = HH @('actor','run','pykv'); Check "python adapter state restored after restart" ($r.code -eq 0 -and $r.out -match '"count":7' -and $r.out -match '"value":"v"')
    Start-Sleep -Milliseconds 300
    $left = Get-CimInstance Win32_Process -Filter "Name like 'python%'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'python_adapter\.py' }
    Check "no leftover python adapter processes" (-not $left)
    # fidelity gate
    $null = HH @('actor','create','strict','--fidelity','memory','--on-degrade','fail')
    $null = HH @('actor','send','strict','--kind','inc')
    $r = HH @('actor','run','strict'); Check "memory fidelity fail is refused" ($r.code -ne 0 -and $r.out -match 'E_ADAPTER' -and $r.out -match 'fidelity memory unavailable')
    $r = HH @('actor','inspect','strict','--json'); $j = $r.out | ConvertFrom-Json
    Check "refused event stays pending" ($j.pending_events -eq 1 -and $j.events_processed -eq 0)
    # delete + list
    $r = HH @('actor','delete','strict'); Check "delete actor" ($r.code -eq 0)
    $r = HH @('actor','list','--json'); $arr = $r.out | ConvertFrom-Json; Check "actor list --json has 2 actors" ($r.code -eq 0 -and @($arr).Count -eq 2)
    $r = HH @('--json','metrics'); $m = $r.out | ConvertFrom-Json; Check "metrics --json parses" ($r.code -eq 0 -and $m.actors -eq 2)
    $r = HH @('workers','list'); Check "workers list reports Windows Job Object cell class" ($r.code -eq 0 -and $r.out -match 'Job Object')
    # traversal + auth guard
    $r = HH @('actor','delete','../actors/notes'); Check "path traversal name rejected" ($r.code -ne 0 -and $r.out -match 'E_NAME')
    $addr = (Get-Content (Join-Path $root 'hemerad.addr') -Raw).Trim(); $port = [int]($addr.Split(':')[0])
    try {
        $client = [System.Net.Sockets.TcpClient]::new(); $client.Connect('127.0.0.1', $port)
        $stream = $client.GetStream(); $bytes = [Text.Encoding]::UTF8.GetBytes('{"id":1,"method":"ping","name":"","manifest":"","kind":"","payload":"","flag":"","token":"wrong"}' + "`n")
        $stream.Write($bytes, 0, $bytes.Length); $stream.Flush()
        $reader = [IO.StreamReader]::new($stream); $line = $reader.ReadLine()
        $resp = $line | ConvertFrom-Json
        Check "wrong token rejected (E_AUTH)" ($resp.ok -eq $false -and $resp.error -eq 'E_AUTH')
        $client.Close()
    } catch { Check "wrong token rejected (E_AUTH)" $false $_.Exception.Message }
    Stop-Process -Id $d.Id -Force -ErrorAction SilentlyContinue; $d = $null
} finally {
    if ($d -and -not $d.HasExited) { Stop-Process -Id $d.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
Write-Output ""
Write-Output "=== Windows suite summary: passed=$script:pass failed=$script:fail ==="
if ($script:fail -ne 0) { exit 1 }
exit 0

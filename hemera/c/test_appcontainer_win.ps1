# AppContainer filesystem-jail verification for hemesandbox.exe on Windows.
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$sb = Join-Path (Split-Path -Parent $here) "bin\hemesandbox.exe"
$tmp = Join-Path $env:TEMP ("hemera-ac-" + [guid]::NewGuid().ToString("N").Substring(0,8))
$ws = Join-Path $tmp "ws"
New-Item -ItemType Directory -Force -Path $ws | Out-Null
$outside = Join-Path $tmp "outside.txt"
$secret = Join-Path $tmp "secret.txt"
Set-Content -Path $secret -Value "topsecret" -Encoding ascii
$script:pass = 0; $script:fail = 0
function Check([string]$name, [bool]$cond) {
    if ($cond) { $script:pass++; Write-Output "PASS: $name" } else { $script:fail++; Write-Output "FAIL: $name" }
}
try {
    & $sb --appcontainer --workspace $ws -- cmd.exe /c "echo hello> inside.txt" 2>&1 | Out-Null
    $inside = Join-Path $ws "inside.txt"
    Check "AppContainer write inside workspace allowed" ($LASTEXITCODE -eq 0 -and (Test-Path $inside))
    Check "inside file content correct" ((Get-Content $inside -Raw -ErrorAction SilentlyContinue).Trim() -eq "hello")
    & $sb --appcontainer --workspace $ws -- cmd.exe /c "echo bad> $outside" 2>&1 | Out-Null
    Check "AppContainer write outside workspace denied" ($LASTEXITCODE -ne 0 -and -not (Test-Path $outside))
    $readOut = (& $sb --appcontainer --workspace $ws -- cmd.exe /c "type $secret" 2>&1 | Out-String)
    Check "AppContainer read outside workspace denied" ($LASTEXITCODE -ne 0 -and $readOut -notmatch "topsecret")
    $defOut = (& $sb --workspace $ws -- cmd.exe /c "type $secret" 2>&1 | Out-String)
    Check "default mode (no --appcontainer) still reads outside" ($LASTEXITCODE -eq 0 -and $defOut -match "topsecret")
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
Write-Output "APP-CONTAINER SUMMARY: passed=$($script:pass) failed=$($script:fail)"
if ($script:fail -ne 0) { exit 1 }

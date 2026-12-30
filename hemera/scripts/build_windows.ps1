# Hemera - native Windows (x86-64) build script
#
# Requirements (Blood's documented Windows prerequisites):
#   - Blood 0.0.27 Windows release (blood.exe)
#   - LLVM/Clang 16+ for Windows (clang.exe + lld-link.exe on PATH or in -LlvmBin)
#   - Visual Studio Build Tools 2022 (MSVC + Windows 10/11 SDK)
#   - PowerShell 7
#
# Usage:
#   pwsh -File scripts/build_windows.ps1 -BloodDir <dir containing blood.exe> -LlvmBin <dir with clang.exe> [-Out hemera.exe]
param(
    [string]$BloodDir = $env:BLOOD_WIN_DIR,
    [string]$LlvmBin = $env:LLVM_BIN,
    [string]$Out = "hemera.exe"
)
$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)

if (-not $BloodDir) {
    $cmd = Get-Command blood.exe -ErrorAction SilentlyContinue
    if ($cmd) { $BloodDir = Split-Path -Parent $cmd.Source }
}
if (-not $BloodDir -or -not (Test-Path (Join-Path $BloodDir "blood.exe"))) {
    throw "blood.exe not found. Pass -BloodDir or set BLOOD_WIN_DIR."
}
if (-not $LlvmBin) {
    $clang = Get-Command clang.exe -ErrorAction SilentlyContinue
    if ($clang) { $LlvmBin = Split-Path -Parent $clang.Source }
}
if (-not $LlvmBin -or -not (Test-Path (Join-Path $LlvmBin "clang.exe"))) {
    throw "clang.exe not found. Pass -LlvmBin or set LLVM_BIN."
}
$vcvars = @(
    "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files\Microsoft Visual Studio\2022\Professional\VC\Auxiliary\Build\vcvars64.bat",
    "C:\Program Files\Microsoft Visual Studio\2022\Enterprise\VC\Auxiliary\Build\vcvars64.bat"
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $vcvars) { throw "vcvars64.bat not found (Visual Studio Build Tools C++ workload required)." }

$outPath = Join-Path $repo $Out
$cmd = "call `"$vcvars`" >nul && set `"PATH=$LlvmBin;$BloodDir;%PATH%`" && cd /d `"$repo`" && blood.exe build -o `"$outPath`""
cmd /c $cmd
if ($LASTEXITCODE -ne 0) { throw "Blood Windows build failed (exit $LASTEXITCODE)" }
$f = Get-Item $outPath
Write-Output ("ok: {0} ({1} bytes)" -f $f.FullName, $f.Length)
& $outPath version

# Native Windows sandbox helper (Job Objects + optional AppContainer).
$clangCl = Join-Path $LlvmBin "clang-cl.exe"
$binDir = Join-Path $repo "bin"
if (-not (Test-Path $binDir)) { New-Item -ItemType Directory -Path $binDir | Out-Null }
$sbOut = Join-Path $binDir "hemesandbox.exe"
$sbSrc = Join-Path $repo "c\hemesandbox_win.c"
$cmdSb = "call `"$vcvars`" >nul && `"$clangCl`" /nologo /O2 /W4 /WX /std:c17 /Fe:`"$sbOut`" `"$sbSrc`" /link kernel32.lib userenv.lib advapi32.lib"
cmd /c $cmdSb
if ($LASTEXITCODE -ne 0) { throw "hemesandbox_win build failed (exit $LASTEXITCODE)" }
$sbf = Get-Item $sbOut
Write-Output ("ok: {0} ({1} bytes)" -f $sbf.FullName, $sbf.Length)

# Native warm-pool shim (TCP loopback to adapters/adapter_pool.py).
$poolOut = Join-Path $binDir "hemepool.exe"
$poolSrc = Join-Path $repo "c\hemepool_win.c"
$cmd2 = "call `"$vcvars`" >nul && `"$clangCl`" /nologo /O2 /W4 /WX /std:c17 /Fe:`"$poolOut`" `"$poolSrc`" /link ws2_32.lib"
cmd /c $cmd2
if ($LASTEXITCODE -ne 0) { throw "hemepool_win build failed (exit $LASTEXITCODE)" }
$pf = Get-Item $poolOut
Write-Output ("ok: {0} ({1} bytes)" -f $pf.FullName, $pf.Length)

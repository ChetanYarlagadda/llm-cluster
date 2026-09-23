# fix-cudart.ps1
#
# Repairs an install where the llama.cpp binaries and the CUDA runtime DLLs
# came from different CUDA branches -- the symptom is:
#
#     Available devices:
#       (none)
#
# Downloads the cudart package matching the binaries and drops it in place.
# Only ~370 MB; it does NOT re-download the llama.cpp binaries.
#
#   powershell -ExecutionPolicy Bypass -File .\fix-cudart.ps1

param(
    [string]$InstallDir = "$env:LOCALAPPDATA\llama.cpp"
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Say  ($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Warn ($m) { Write-Host "[!] $m"   -ForegroundColor Yellow }
function Die  ($m) { Write-Host "[x] $m"   -ForegroundColor Red; exit 1 }

$cfgPath = Join-Path $InstallDir "cluster.json"
if (-not (Test-Path $cfgPath)) { Die "No cluster.json -- run 03-setup-windows-head.ps1 first." }
$cfg    = Get-Content $cfgPath -Raw | ConvertFrom-Json
$Tag    = $cfg.tag
$binDir = $cfg.binDir

Say "Install: $binDir  (llama.cpp $Tag)"

# ---- which CUDA branch are the binaries built against? ----
$ggmlCuda = Join-Path $binDir "ggml-cuda.dll"
if (-not (Test-Path $ggmlCuda)) { Die "ggml-cuda.dll not found -- this is a CPU-only build." }

Say "CUDA runtime DLLs currently present"
$present = @(Get-ChildItem $binDir -Filter "cudart64_*.dll" -ErrorAction SilentlyContinue)
if ($present.Count -eq 0) {
    Write-Host "  (none -- that alone explains the failure)"
} else {
    $present | ForEach-Object { Write-Host "  $($_.Name)" }
}

# ---- find the matching cudart asset in the release ----
$rel = Invoke-RestMethod "https://api.github.com/repos/ggml-org/llama.cpp/releases/tags/$Tag" `
                         -Headers @{ "User-Agent" = "llm-cluster-fix" }

# figure out which llama zip this install came from, by CUDA version
$llamaAssets = @($rel.assets | Where-Object { $_.name -match '^llama-.*-bin-win-cuda-([0-9]+\.[0-9]+)-x64\.zip$' })
if ($llamaAssets.Count -eq 0) { Die "No CUDA builds in release $Tag." }

Write-Host "`nCUDA builds available in $Tag :" -ForegroundColor DarkGray
$llamaAssets | ForEach-Object { Write-Host "  $($_.name)" -ForegroundColor DarkGray }

# prefer the newest CUDA branch that also has a cudart package
$chosen = $null
foreach ($a in ($llamaAssets | Sort-Object { [version]([regex]::Match($_.name,'cuda-([0-9]+\.[0-9]+)').Groups[1].Value) } -Descending)) {
    $cv = [regex]::Match($a.name, 'cuda-([0-9]+\.[0-9]+)').Groups[1].Value
    $cr = $rel.assets | Where-Object { $_.name -eq "cudart-llama-bin-win-cuda-$cv-x64.zip" } | Select-Object -First 1
    if ($cr) { $chosen = @{ cuda = $cv; llama = $a; cudart = $cr }; break }
}
if (-not $chosen) { Die "No matching cudart package found in release $Tag." }

Say "Target CUDA branch: $($chosen.cuda)"

# ---- driver check ----
if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    $drv = (& nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>$null | Select-Object -First 1)
    Write-Host "  GPU driver: $drv"
}

# ---- remove stale cudart, install the matching one ----
if ($present.Count -gt 0) {
    Say "Removing mismatched CUDA runtime DLLs"
    $present | ForEach-Object { Write-Host "  del $($_.Name)"; Remove-Item $_.FullName -Force }
    foreach ($p in @("cublas64_*.dll","cublasLt64_*.dll")) {
        Get-ChildItem $binDir -Filter $p -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Host "  del $($_.Name)"; Remove-Item $_.FullName -Force
        }
    }
}

Say "Downloading $($chosen.cudart.name)  (~370 MB)"
$zip = Join-Path $env:TEMP $chosen.cudart.name
Invoke-WebRequest $chosen.cudart.browser_download_url -OutFile $zip -UseBasicParsing
Expand-Archive $zip -DestinationPath $binDir -Force
Remove-Item $zip -Force

# flatten if nested
$inner = @(Get-ChildItem $binDir -Directory | Where-Object { $_.Name -like "*cudart*" })
foreach ($d in $inner) {
    Get-ChildItem $d.FullName -Force | Move-Item -Destination $binDir -Force
    Remove-Item $d.FullName -Recurse -Force
}

Say "CUDA runtime DLLs now present"
Get-ChildItem $binDir -Filter "cudart64_*.dll" | ForEach-Object { Write-Host "  $($_.Name)" }
Get-ChildItem $binDir -Filter "cublas64_*.dll" | ForEach-Object { Write-Host "  $($_.Name)" }

# ---- verify ----
Say "Re-checking devices"
$devs = & (Join-Path $binDir "llama-server.exe") --list-devices 2>&1
$devs | Select-Object -First 20

if ($devs -match 'CUDA') {
    Write-Host "`nFIXED -- CUDA device detected.`n" -ForegroundColor Green
} else {
    Warn "Still no CUDA device."
    Write-Host @"
Next things to try:
  1. Install the VC++ redistributable:
       winget install --id Microsoft.VCRedist.2015+.x64 -e
  2. Your driver may predate CUDA $($chosen.cuda). Re-run 03-setup-windows-head.ps1
     after forcing an older branch, or update the NVIDIA driver.
  3. Check for a load error directly:
       & "$binDir\llama-server.exe" --list-devices
"@ -ForegroundColor Yellow
}

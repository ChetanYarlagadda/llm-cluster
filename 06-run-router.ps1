# 06-run-router.ps1
#
# Starts llama-server in ROUTER MODE, which puts a model dropdown in the web
# UI so you can switch models from the browser instead of restarting.
#
# How it differs from 04-run-cluster.ps1:
#   04 = pick one model in PowerShell, load it, done.
#   06 = load no model up front; the web UI lists everything in models\ and
#        loads whichever you select, on demand.
#
#   .\06-run-router.ps1                    # dropdown of models\
#   .\06-run-router.ps1 -ImportDownloads   # pull HF downloads into models\ first
#   .\06-run-router.ps1 -ModelsMax 2       # keep 2 models resident (needs VRAM)
#   .\06-run-router.ps1 -NoRpc             # single machine
#
# IMPORTANT: -ModelsMax defaults to 1 here. llama.cpp's own default is 4,
# which would try to hold four models in VRAM at once. With ~8.7 GB pooled
# you can hold exactly one. Raise it only if you know you have the headroom.

param(
    [string]$ModelsDir   = "",
    [string]$KaliIP      = "192.168.50.2",
    [int]   $RpcPort     = 50052,
    [int]   $CtxSize     = 4096,
    [int]   $ModelsMax   = 1,
    [int]   $Port        = 8080,
    [string]$TensorSplit = "",
    [switch]$ImportDownloads,
    [switch]$NoRpc
)

$ErrorActionPreference = "Stop"

function Say  ($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Warn ($m) { Write-Host "[!] $m"   -ForegroundColor Yellow }
function Die  ($m) { Write-Host "[x] $m"   -ForegroundColor Red; exit 1 }

# ------------------------------------------------------------- config
$cfgPath = "$env:LOCALAPPDATA\llama.cpp\cluster.json"
if (-not (Test-Path $cfgPath)) { Die "Run 03-setup-windows-head.ps1 first (no cluster.json)." }
$cfg    = Get-Content $cfgPath -Raw | ConvertFrom-Json
$server = Join-Path $cfg.binDir "llama-server.exe"
if (-not (Test-Path $server)) { Die "llama-server.exe missing at $server" }

if (-not $ModelsDir) { $ModelsDir = Join-Path $PSScriptRoot "models" }
New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null

# ------------------------------------------------------------- import
# Models fetched with -hf land in the llama.cpp cache, not in models\.
# Hardlink them in so one folder shows everything. Hardlinks cost no disk
# space, but only work within the same volume.
if ($ImportDownloads) {
    Say "Importing downloaded models into $ModelsDir"
    $cacheModels = @()
    if ($cfg.modelsDir -and (Test-Path $cfg.modelsDir)) {
        $cacheModels = @(Get-ChildItem $cfg.modelsDir -Recurse -Filter *.gguf -File -ErrorAction SilentlyContinue)
    }
    if ($cacheModels.Count -eq 0) {
        Write-Host "  Nothing to import."
    }
    foreach ($m in $cacheModels) {
        $dest = Join-Path $ModelsDir $m.Name
        if (Test-Path $dest) { Write-Host "  skip (exists): $($m.Name)"; continue }
        try {
            New-Item -ItemType HardLink -Path $dest -Target $m.FullName -ErrorAction Stop | Out-Null
            Write-Host "  linked: $($m.Name)" -ForegroundColor Green
        } catch {
            Warn "  hardlink failed for $($m.Name) (different volume?) -- copying instead"
            Copy-Item $m.FullName $dest
        }
    }
}

# ------------------------------------------------------------- inventory
$found = @(Get-ChildItem $ModelsDir -Recurse -Filter *.gguf -File -ErrorAction SilentlyContinue |
           Where-Object { $_.Name -notmatch '-(?!00001)\d{5}-of-\d{5}\.gguf$' } |
           Where-Object { $_.Name -notmatch '^mmproj' })

Say "Models directory: $ModelsDir"
if ($found.Count -eq 0) {
    Warn "No .gguf files found."
    Write-Host @"

The dropdown will be empty. Add models by either:
  - dropping .gguf files into $ModelsDir
  - or running:  .\06-run-router.ps1 -ImportDownloads
"@ -ForegroundColor Yellow
} else {
    $found | ForEach-Object {
        "{0,-52} {1,7:N2} GB" -f $_.Name, ($_.Length / 1GB)
    } | ForEach-Object { Write-Host "  $_" }
}

# ------------------------------------------------------------- port guard
# A leftover llama-server holding the port is the classic "my changes aren't
# showing up" trap: the new server runs, the browser talks to the old one.
$stale = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
if ($stale.Count -gt 0) {
    Warn "Port $Port is already in use by PID(s): $(($stale.OwningProcess | Sort-Object -Unique) -join ', ')"
    foreach ($procId in ($stale.OwningProcess | Sort-Object -Unique)) {
        $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if ($p) { Write-Host "    $($p.ProcessName) (PID $procId), started $($p.StartTime)" }
    }
    $ans = Read-Host "Kill it and continue? [Y/n]"
    if ([string]::IsNullOrWhiteSpace($ans) -or $ans -match '^[Yy]') {
        foreach ($procId in ($stale.OwningProcess | Sort-Object -Unique)) {
            Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        }
        Start-Sleep -Seconds 2
        Write-Host "  Cleared." -ForegroundColor Green
    } else {
        Die "Port $Port busy. Use -Port <other> or stop the existing server."
    }
}

# ------------------------------------------------------------- preflight
if (-not $NoRpc) {
    Say "Checking the Kali worker at ${KaliIP}:${RpcPort}"
    $t = Test-NetConnection -ComputerName $KaliIP -Port $RpcPort -WarningAction SilentlyContinue
    if (-not $t.TcpTestSucceeded) {
        Warn "Cannot reach ${KaliIP}:${RpcPort}.  On Kali:  sudo systemctl start ggml-rpc"
        Die  "Worker unreachable (or use -NoRpc)."
    }
    Write-Host "  Worker is up." -ForegroundColor Green
}

if ($ModelsMax -gt 1) {
    Warn "-ModelsMax $ModelsMax means up to $ModelsMax models resident at once."
    Warn "With ~8.7 GB pooled VRAM that will almost certainly OOM. Ctrl-C now if unintended."
    Start-Sleep -Seconds 3
}

# ------------------------------------------------------------- launch
# No -m / -hf flag: omitting the model is what puts llama-server into router
# mode. Everything below is inherited by each model process it spawns.
$serverArgs = @(
    "--models-dir", $ModelsDir,
    "--models-max", "$ModelsMax",
    "-ngl", "99",
    "-c",   "$CtxSize",
    "--host","0.0.0.0",
    "--port","$Port",
    "--jinja"
)
if (-not $NoRpc)  { $serverArgs += @("--rpc", "${KaliIP}:${RpcPort}") }
if ($TensorSplit) { $serverArgs += @("--tensor-split", $TensorSplit) }

Write-Host @"

==========================================================
 ROUTER MODE
==========================================================
 web UI  : http://localhost:$Port
 models  : $ModelsDir  ($($found.Count) found)
 worker  : $(if ($NoRpc) { "(disabled)" } else { "${KaliIP}:${RpcPort}" })
 resident: $ModelsMax model(s) max

 Pick a model from the dropdown in the web UI. The first
 request against a model loads it -- expect a pause of
 30-90s while weights move to both GPUs. Switching models
 unloads the old one first.

 Ctrl-C to stop.
==========================================================

"@ -ForegroundColor Green

Write-Host "$server $($serverArgs -join ' ')`n" -ForegroundColor DarkGray
& $server @serverArgs

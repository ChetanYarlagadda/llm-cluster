# 04-run-cluster.ps1
#
# Starts llama-server on the WINDOWS head node with the Kali laptop attached
# as an RPC worker, so a single model is split across both machines.
#
# MODELS
#   Drop any .gguf file into the models\ folder next to this script and it
#   shows up in the picker automatically. Models downloaded from Hugging Face
#   are found too.
#
#   .\04-run-cluster.ps1                      # pick from a menu
#   .\04-run-cluster.ps1 -List                # just list what's available
#   .\04-run-cluster.ps1 -Model qwen          # match by partial filename
#   .\04-run-cluster.ps1 -ModelPath D:\x.gguf # explicit path
#   .\04-run-cluster.ps1 -HfRepo "bartowski/Qwen2.5-Coder-14B-Instruct-GGUF:Q4_K_M"
#   .\04-run-cluster.ps1 -Model qwen -NoRpc   # single machine, no Kali
#   .\04-run-cluster.ps1 -Model qwen -TensorSplit "0.6,0.4"

param(
    [string]$Model       = "",
    [string]$ModelPath   = "",
    [string]$HfRepo      = "",
    [switch]$List,

    [string]$KaliIP      = "192.168.50.2",
    [int]   $RpcPort     = 50052,
    [int]   $CtxSize     = 4096,
    [string]$TensorSplit = "",
    [int]   $Port        = 8080,
    [double]$VramBudgetGB = 8.7,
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

# The drop-in folder lives next to this script; HF downloads land elsewhere.
$dropDir = Join-Path $PSScriptRoot "models"
New-Item -ItemType Directory -Force -Path $dropDir | Out-Null
$searchDirs = @($dropDir, $cfg.modelsDir) | Where-Object { $_ } | Select-Object -Unique

# ------------------------------------------------------------- discovery
function Get-ShardTotalBytes {
    param([System.IO.FileInfo]$File)
    # multi-part GGUFs look like  name-00001-of-00003.gguf
    if ($File.Name -match '^(.*)-\d{5}-of-(\d{5})\.gguf$') {
        $stem = $Matches[1]
        $sib  = @(Get-ChildItem $File.DirectoryName -Filter "$stem-*-of-*.gguf" -File -ErrorAction SilentlyContinue)
        return ($sib | Measure-Object -Property Length -Sum).Sum
    }
    return $File.Length
}

function Get-LocalModels {
    param([string[]]$Dirs)
    $found = @()
    foreach ($d in $Dirs) {
        if (-not (Test-Path $d)) { continue }
        $found += @(Get-ChildItem $d -Recurse -Filter *.gguf -File -ErrorAction SilentlyContinue)
    }
    # For sharded models keep only the first part -- llama.cpp loads the rest.
    $keep = @()
    foreach ($f in $found) {
        # mmproj-*.gguf is a vision projector, not a standalone model -- it
        # pairs with a multimodal model and cannot be loaded on its own.
        if ($f.Name -match '^mmproj') { continue }
        if ($f.Name -match '-(\d{5})-of-\d{5}\.gguf$' -and $Matches[1] -ne '00001') { continue }
        $keep += [pscustomobject]@{
            Name   = $f.Name
            Path   = $f.FullName
            Dir    = $f.DirectoryName
            SizeGB = [math]::Round((Get-ShardTotalBytes $f) / 1GB, 2)
            Source = if ($f.FullName.StartsWith($dropDir, 'OrdinalIgnoreCase')) { "models\" } else { "downloaded" }
        }
    }
    $keep | Sort-Object Name
}

function Show-ModelTable {
    param($Models)
    $i = 1
    $rows = foreach ($m in $Models) {
        [pscustomobject]@{
            '#'    = $i++
            Model  = $m.Name
            Size   = "$($m.SizeGB) GB"
            Fits   = if ($m.SizeGB -le ($VramBudgetGB - 1.0)) { "yes" }
                     elseif ($m.SizeGB -le $VramBudgetGB)     { "tight" }
                     else                                     { "NO" }
            Where  = $m.Source
        }
    }
    $rows | Format-Table -AutoSize
}

$local = @(Get-LocalModels -Dirs $searchDirs)

# ------------------------------------------------------------- -List
if ($List) {
    Say "Models found"
    Write-Host "  drop-in folder : $dropDir"
    Write-Host "  downloads      : $($cfg.modelsDir)"
    Write-Host "  VRAM budget    : $VramBudgetGB GB pooled`n"
    if ($local.Count -eq 0) {
        Warn "No .gguf files found. Drop one into: $dropDir"
    } else {
        Show-ModelTable $local
    }
    exit 0
}

# ------------------------------------------------------------- selection
$chosenPath = ""

if ($ModelPath) {
    if (-not (Test-Path $ModelPath)) { Die "Model file not found: $ModelPath" }
    $chosenPath = (Resolve-Path $ModelPath).Path
}
elseif ($Model) {
    $hits = @($local | Where-Object { $_.Name -like "*$Model*" })
    if ($hits.Count -eq 0) {
        Warn "No local model matching '*$Model*'."
        Show-ModelTable $local
        Die "Nothing selected."
    } elseif ($hits.Count -gt 1) {
        Warn "'$Model' matches $($hits.Count) files -- be more specific:"
        Show-ModelTable $hits
        Die "Ambiguous selection."
    }
    $chosenPath = $hits[0].Path
}
elseif (-not $HfRepo) {
    # interactive picker
    Say "Available models"
    Write-Host "  drop-in folder : $dropDir" -ForegroundColor DarkGray
    Write-Host "  VRAM budget    : $VramBudgetGB GB pooled`n" -ForegroundColor DarkGray

    if ($local.Count -eq 0) {
        Warn "No .gguf files found yet."
        Write-Host @"

To add a model:
  1. Download a .gguf file (huggingface.co -- search your model name + GGUF)
  2. Drop it into:  $dropDir
  3. Re-run this script

Keep it under $VramBudgetGB GB or it will not fit in the pooled VRAM.
Or fetch one automatically:
  .\04-run-cluster.ps1 -HfRepo "ggml-org/gemma-3-12b-it-GGUF"
"@ -ForegroundColor Yellow
        exit 1
    }

    Show-ModelTable $local
    $sel = Read-Host "Pick a number (or Enter to cancel)"
    if ([string]::IsNullOrWhiteSpace($sel)) { exit 0 }
    $idx = 0
    if (-not [int]::TryParse($sel, [ref]$idx) -or $idx -lt 1 -or $idx -gt $local.Count) {
        Die "Invalid selection: $sel"
    }
    $chosenPath = $local[$idx - 1].Path
}

# ------------------------------------------------------------- port guard
$stale = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
if ($stale.Count -gt 0) {
    Warn "Port $Port is already in use by PID(s): $(($stale.OwningProcess | Sort-Object -Unique) -join ', ')"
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
        Warn "Cannot reach ${KaliIP}:${RpcPort}."
        Warn "On Kali:  sudo systemctl start ggml-rpc"
        Warn "Or run single-machine with:  -NoRpc"
        Die  "Worker unreachable."
    }
    Write-Host "  Worker is up." -ForegroundColor Green
}

# ------------------------------------------------------------- model args
if ($chosenPath) {
    $sizeGB = [math]::Round((Get-ShardTotalBytes (Get-Item $chosenPath)) / 1GB, 2)
    Say "Model: $(Split-Path $chosenPath -Leaf)  ($sizeGB GB)"
    if ($sizeGB -gt $VramBudgetGB) {
        Warn "This is larger than your $VramBudgetGB GB pooled VRAM."
        Warn "It will spill into system RAM and run very slowly, or fail to load."
    }
    $modelArgs = @("-m", $chosenPath)
} else {
    Say "Model: $HfRepo  (downloading to $($cfg.modelsDir) if not cached)"
    $modelArgs = @("-hf", $HfRepo)
}

# ------------------------------------------------------------- launch
$serverArgs  = @()
$serverArgs += $modelArgs
$serverArgs += @(
    "-ngl", "99",
    "-c",   "$CtxSize",
    "--host","0.0.0.0",
    "--port","$Port",
    "--jinja"
)
if (-not $NoRpc)  { $serverArgs += @("--rpc", "${KaliIP}:${RpcPort}") }
if ($TensorSplit) { $serverArgs += @("--tensor-split", $TensorSplit) }

$env:LLAMA_CACHE = $cfg.modelsDir

Write-Host @"

==========================================================
 STARTING CLUSTER
==========================================================
 head    : this machine
 worker  : $(if ($NoRpc) { "(disabled -- single machine)" } else { "${KaliIP}:${RpcPort}" })
 context : $CtxSize tokens
 web UI  : http://localhost:$Port

 Ctrl-C to stop.
==========================================================

"@ -ForegroundColor Green

Write-Host "$server $($serverArgs -join ' ')`n" -ForegroundColor DarkGray
& $server @serverArgs

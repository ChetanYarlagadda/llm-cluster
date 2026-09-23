# 03-setup-windows-head.ps1
#
# Sets up the WINDOWS laptop as the head node of the two-laptop LLM cluster.
# It downloads the official llama.cpp CUDA build, verifies that the RPC
# backend is present, and (if it is not) falls back to building from source.
#
#   powershell -ExecutionPolicy Bypass -File .\03-setup-windows-head.ps1
#   powershell -ExecutionPolicy Bypass -File .\03-setup-windows-head.ps1 -Tag b9897
#
# IMPORTANT: -Tag must match the version reported by the Kali setup script
# (cat ~/llama.cpp/.cluster-version). The RPC wire format is version-locked.

param(
    [string]$Tag        = "",
    [string]$InstallDir = "$env:LOCALAPPDATA\llama.cpp",
    [switch]$FromSource
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Say  ($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Warn ($m) { Write-Host "[!] $m"   -ForegroundColor Yellow }
function Die  ($m) { Write-Host "[x] $m"   -ForegroundColor Red; exit 1 }

# ------------------------------------------------------------- 0. sanity
Say "Checking prerequisites"
if (-not (Get-Command nvidia-smi -ErrorAction SilentlyContinue)) {
    Warn "nvidia-smi not found. If this laptop has no NVIDIA GPU, that's fine --"
    Warn "it will run on CPU and still pool memory with Kali, just slower."
} else {
    & nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader 2>$null
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$modelsDir = Join-Path $InstallDir "models"
New-Item -ItemType Directory -Force -Path $modelsDir | Out-Null

# ------------------------------------------------------------- 1. version
if ([string]::IsNullOrWhiteSpace($Tag)) {
    Say "Resolving latest llama.cpp release"
    try {
        $rel = Invoke-RestMethod "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest" `
                                 -Headers @{ "User-Agent" = "llm-cluster-setup" }
        $Tag = $rel.tag_name
    } catch {
        Die "Could not reach the GitHub API. Pass -Tag <version> manually."
    }
} else {
    $rel = Invoke-RestMethod "https://api.github.com/repos/ggml-org/llama.cpp/releases/tags/$Tag" `
                             -Headers @{ "User-Agent" = "llm-cluster-setup" }
}
Say "Target version: $Tag"
Warn "The Kali node must run this exact same version."

# ------------------------------------------------------------- 2. prebuilt
$binDir = $null

if (-not $FromSource) {
    # Pair the llama build with the CUDA runtime of the SAME CUDA version.
    # Mixing them (e.g. cuda-13.3 binaries + cuda-12.4 cudart) silently produces
    # a build that loads but reports "Available devices: (none)".
    $asset  = $null
    $cudart = $null

    $candidates = @($rel.assets |
        Where-Object { $_.name -match '^llama-.*-bin-win-cuda-([0-9]+\.[0-9]+)-x64\.zip$' } |
        Sort-Object { [version]([regex]::Match($_.name, 'cuda-([0-9]+\.[0-9]+)').Groups[1].Value) } -Descending)

    foreach ($c in $candidates) {
        $cv    = [regex]::Match($c.name, 'cuda-([0-9]+\.[0-9]+)').Groups[1].Value
        $match = $rel.assets | Where-Object { $_.name -eq "cudart-llama-bin-win-cuda-$cv-x64.zip" } | Select-Object -First 1
        if ($match) {
            $asset  = $c
            $cudart = $match
            Say "Matched CUDA $cv : $($c.name) + $($match.name)"
            break
        }
    }

    if (-not $asset) {
        Warn "No CUDA build with a matching runtime in release $Tag. Falling back to CPU build."
        $asset = $rel.assets |
                 Where-Object { $_.name -match '^llama-.*-bin-win-.*x64\.zip$' } |
                 Select-Object -First 1
    }

    if ($asset) {
        Say "Downloading $($asset.name)"
        $zip = Join-Path $env:TEMP $asset.name
        Invoke-WebRequest $asset.browser_download_url -OutFile $zip -UseBasicParsing

        $binDir = Join-Path $InstallDir "bin-$Tag"
        if (Test-Path $binDir) { Remove-Item $binDir -Recurse -Force }
        Expand-Archive $zip -DestinationPath $binDir -Force
        Remove-Item $zip -Force

        # CUDA runtime DLLs ship separately (version already matched above)
        if ($cudart) {
            Say "Downloading CUDA runtime: $($cudart.name)"
            $czip = Join-Path $env:TEMP $cudart.name
            Invoke-WebRequest $cudart.browser_download_url -OutFile $czip -UseBasicParsing
            Expand-Archive $czip -DestinationPath $binDir -Force
            Remove-Item $czip -Force
        }

        # flatten if the zip nested everything one level deep
        $inner = @(Get-ChildItem $binDir -Directory)
        $exes  = @(Get-ChildItem $binDir -File -Filter *.exe)
        if ($exes.Count -eq 0 -and $inner.Count -ge 1) {
            $src = $inner[0].FullName
            Get-ChildItem $src -Force | Move-Item -Destination $binDir -Force
            Remove-Item $src -Recurse -Force
        }

        # ---- does this build actually have the RPC backend? ----
        $hasRpc = (Test-Path (Join-Path $binDir "ggml-rpc.dll")) -or
                  (Test-Path (Join-Path $binDir "ggml-rpc-server.exe")) -or
                  (Test-Path (Join-Path $binDir "rpc-server.exe"))

        if (-not $hasRpc) {
            Warn "This prebuilt package does NOT include the RPC backend (no ggml-rpc.dll)."
            Warn "Falling back to a source build."
            $FromSource = $true
            $binDir = $null
        } else {
            Say "RPC backend present in the prebuilt package."
        }
    } else {
        $FromSource = $true
    }
}

# ------------------------------------------------------------- 3. source build
if ($FromSource) {
    Say "Source build path"

    $missing = @()
    foreach ($t in @("git", "cmake")) {
        if (-not (Get-Command $t -ErrorAction SilentlyContinue)) { $missing += $t }
    }
    if (-not (Get-Command nvcc -ErrorAction SilentlyContinue)) { $missing += "nvcc (CUDA Toolkit)" }

    if ($missing.Count -gt 0) {
        Warn "Missing build tools: $($missing -join ', ')"
        Write-Host @"

Install these first, then re-run with -FromSource:

  winget install --id Git.Git -e
  winget install --id Kitware.CMake -e
  winget install --id Microsoft.VisualStudio.2022.BuildTools -e `
        --override "--quiet --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"
  # CUDA Toolkit 12.4+ (13.x for RTX 50-series):
  winget install --id Nvidia.CUDA -e

Then open a NEW "x64 Native Tools Command Prompt for VS 2022" and re-run.
"@ -ForegroundColor Yellow
        Die "Prerequisites missing."
    }

    $srcDir = Join-Path $InstallDir "src"
    if (Test-Path (Join-Path $srcDir ".git")) {
        git -C $srcDir fetch --tags origin
        git -C $srcDir checkout -f $Tag
    } else {
        git clone --depth 1 --branch $Tag https://github.com/ggml-org/llama.cpp $srcDir
    }

    Say "Configuring (GGML_RPC=ON, GGML_CUDA=ON)"
    cmake -S $srcDir -B "$srcDir\build" `
        -DCMAKE_BUILD_TYPE=Release `
        -DGGML_RPC=ON `
        -DGGML_CUDA=ON `
        -DLLAMA_CURL=ON
    if ($LASTEXITCODE -ne 0) { Die "cmake configure failed." }

    Say "Building (this takes 10-30 minutes)"
    cmake --build "$srcDir\build" --config Release -j
    if ($LASTEXITCODE -ne 0) { Die "Build failed." }

    $binDir = Join-Path $srcDir "build\bin\Release"
    if (-not (Test-Path $binDir)) { $binDir = Join-Path $srcDir "build\bin" }
}

if (-not $binDir -or -not (Test-Path (Join-Path $binDir "llama-server.exe"))) {
    Die "llama-server.exe not found in $binDir"
}

# ------------------------------------------------------------- 4. record config
$cfg = [ordered]@{
    tag       = $Tag
    binDir    = $binDir
    modelsDir = $modelsDir
    kaliRpc   = "192.168.50.2:50052"
}
$cfgPath = Join-Path $InstallDir "cluster.json"
$cfg | ConvertTo-Json | Set-Content -Path $cfgPath -Encoding UTF8

# ------------------------------------------------------------- 5. firewall
Say "Allowing inbound TCP/8080 on private networks (so Kali can use the chat UI)"
try {
    if (-not (Get-NetFirewallRule -DisplayName "llama-server 8080" -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName "llama-server 8080" -Direction Inbound `
            -Action Allow -Protocol TCP -LocalPort 8080 -Profile Private | Out-Null
        Write-Host "  Rule created."
    } else {
        Write-Host "  Rule already exists."
    }
} catch {
    Warn "Could not create the firewall rule (run PowerShell as Administrator to do this)."
}

# ------------------------------------------------------------- 6. devices
Say "Devices visible to llama.cpp on this node"
$devs = & (Join-Path $binDir "llama-server.exe") --list-devices 2>&1
$devs | Select-Object -First 30

if ($devs -match '\(none\)' -or -not ($devs -match 'CUDA')) {
    Warn "No CUDA device detected. The GPU backend failed to load."
    Write-Host @"
Most common causes, in order:
  1. CUDA runtime version mismatch (cudart DLLs from a different CUDA branch
     than the binaries). Check that ggml-cuda.dll and cudart64_*.dll in
     $binDir belong to the same CUDA major version.
  2. GPU driver too old for this CUDA branch. Check 'nvidia-smi'.
  3. Missing Visual C++ 2015-2022 Redistributable:
       winget install --id Microsoft.VCRedist.2015+.x64 -e
"@ -ForegroundColor Yellow
}

Write-Host @"

==========================================================
 WINDOWS HEAD NODE READY
==========================================================
 version   : $Tag        <-- Kali must match
 binaries  : $binDir
 models    : $modelsDir
 config    : $cfgPath

 Next:
   1. On Kali:    bash 02-setup-kali-worker.sh
   2. Back here:  .\04-run-cluster.ps1
==========================================================
"@ -ForegroundColor Green

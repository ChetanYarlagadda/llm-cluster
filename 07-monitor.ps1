# 07-monitor.ps1
#
# Live RAM / VRAM monitor for both nodes of the cluster. Run it in a second
# PowerShell window while the server is going.
#
#   .\07-monitor.ps1              # refresh every 2s until Ctrl-C
#   .\07-monitor.ps1 -Once        # print one snapshot and exit
#   .\07-monitor.ps1 -Interval 5  # slower refresh
#   .\07-monitor.ps1 -NoRemote    # skip Kali, show this machine only
#
# Reading Kali's stats needs passwordless SSH. If you get prompted for a
# password the script will tell you how to set up a key (takes 30 seconds).

param(
    [string]$KaliIP   = "192.168.50.2",
    [string]$KaliUser = "kali",
    [int]   $Interval = 2,
    [switch]$Once,
    [switch]$NoRemote
)

$ErrorActionPreference = "SilentlyContinue"

# ------------------------------------------------------------- rendering
function Bar {
    param([double]$Used, [double]$Total, [int]$Width = 30)
    if ($Total -le 0) { Write-Host "  n/a" -ForegroundColor DarkGray; return }
    $pct    = [math]::Min(100, ($Used / $Total) * 100)
    $filled = [int][math]::Round(($pct / 100) * $Width)
    $color  = if ($pct -ge 90) { "Red" } elseif ($pct -ge 70) { "Yellow" } else { "Green" }
    Write-Host "  [" -NoNewline
    Write-Host ("#" * $filled) -NoNewline -ForegroundColor $color
    Write-Host ("." * ($Width - $filled)) -NoNewline -ForegroundColor DarkGray
    Write-Host "] " -NoNewline
    Write-Host ("{0,6:N2} / {1,6:N2} GB" -f $Used, $Total) -NoNewline
    Write-Host ("  {0,5:N1}%" -f $pct) -ForegroundColor $color
}

function Section ($t) { Write-Host "`n$t" -ForegroundColor Cyan }

# ------------------------------------------------------------- local stats
function Get-LocalStats {
    $os      = Get-CimInstance Win32_OperatingSystem
    $ramTot  = $os.TotalVisibleMemorySize / 1MB
    $ramFree = $os.FreePhysicalMemory / 1MB

    $vramUsed = 0.0; $vramTot = 0.0; $gpuName = "none"; $gpuUtil = ""
    $q = & nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu `
                      --format=csv,noheader,nounits 2>$null
    if ($q) {
        $parts    = ($q | Select-Object -First 1) -split '\s*,\s*'
        $gpuName  = $parts[0]
        $vramUsed = [double]$parts[1] / 1024
        $vramTot  = [double]$parts[2] / 1024
        $gpuUtil  = "$($parts[3])%"
    }

    $proc = Get-Process llama-server -ErrorAction SilentlyContinue
    $procRam = 0.0
    if ($proc) { $procRam = (($proc | Measure-Object WorkingSet64 -Sum).Sum) / 1GB }

    [pscustomobject]@{
        RamUsed = $ramTot - $ramFree; RamTotal = $ramTot
        VramUsed = $vramUsed; VramTotal = $vramTot
        Gpu = $gpuName; GpuUtil = $gpuUtil
        ProcRam = $procRam; ProcCount = @($proc).Count
    }
}

# ------------------------------------------------------------- remote stats
$script:SshHint = $false

function Get-RemoteStats {
    $cmd = "nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits 2>/dev/null; free -m | awk '/^Mem:/{print `$3\",\"`$2}'"
    $out = & ssh -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new `
                 "$KaliUser@$KaliIP" $cmd 2>$null
    if (-not $out) { return $null }

    $lines = @($out | Where-Object { $_ -match '\S' })
    $res = [pscustomobject]@{
        RamUsed = 0.0; RamTotal = 0.0
        VramUsed = 0.0; VramTotal = 0.0
        Gpu = "none"; GpuUtil = ""
    }
    foreach ($l in $lines) {
        if ($l -match '^\s*[^,]+,\s*\d+\s*,\s*\d+\s*,\s*\d+\s*$') {
            $p = $l -split '\s*,\s*'
            $res.Gpu = $p[0]; $res.VramUsed = [double]$p[1]/1024
            $res.VramTotal = [double]$p[2]/1024; $res.GpuUtil = "$($p[3])%"
        } elseif ($l -match '^\s*(\d+),(\d+)\s*$') {
            $res.RamUsed = [double]$Matches[1]/1024; $res.RamTotal = [double]$Matches[2]/1024
        }
    }
    return $res
}

# ------------------------------------------------------------- main loop
while ($true) {
    $local  = Get-LocalStats
    $remote = if ($NoRemote) { $null } else { Get-RemoteStats }

    Clear-Host
    Write-Host "==========================================================" -ForegroundColor DarkGray
    Write-Host " CLUSTER MEMORY   $(Get-Date -Format 'HH:mm:ss')" -ForegroundColor White
    Write-Host "==========================================================" -ForegroundColor DarkGray

    Section "WINDOWS  (head node)"
    Write-Host "  GPU: $($local.Gpu)  util $($local.GpuUtil)" -ForegroundColor DarkGray
    Write-Host "  VRAM" -NoNewline; Bar $local.VramUsed $local.VramTotal
    Write-Host "  RAM " -NoNewline; Bar $local.RamUsed  $local.RamTotal
    if ($local.ProcCount -gt 0) {
        Write-Host ("  llama-server: {0} process(es), {1:N2} GB working set" -f $local.ProcCount, $local.ProcRam) -ForegroundColor DarkGray
    } else {
        Write-Host "  llama-server: not running" -ForegroundColor DarkGray
    }

    if ($NoRemote) {
        Section "KALI  (worker)"
        Write-Host "  skipped (-NoRemote)" -ForegroundColor DarkGray
    } elseif ($remote) {
        Section "KALI  (worker $KaliIP)"
        Write-Host "  GPU: $($remote.Gpu)  util $($remote.GpuUtil)" -ForegroundColor DarkGray
        Write-Host "  VRAM" -NoNewline; Bar $remote.VramUsed $remote.VramTotal
        Write-Host "  RAM " -NoNewline; Bar $remote.RamUsed  $remote.RamTotal

        Section "POOLED VRAM  (what limits your model size)"
        Bar ($local.VramUsed + $remote.VramUsed) ($local.VramTotal + $remote.VramTotal) 44
    } else {
        Section "KALI  (worker $KaliIP)"
        Write-Host "  unreachable over SSH" -ForegroundColor Yellow
        if (-not $script:SshHint) {
            Write-Host @"

  Set up passwordless SSH once (run in PowerShell):

    ssh-keygen -t ed25519 -f `$env:USERPROFILE\.ssh\id_ed25519 -N '""'
    type `$env:USERPROFILE\.ssh\id_ed25519.pub | ssh $KaliUser@$KaliIP `
        "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"

  Enter your Kali password once for that second command. After that this
  monitor reads Kali's stats with no prompt. Or use -NoRemote to skip it.
"@ -ForegroundColor DarkGray
            $script:SshHint = $true
        }
    }

    if ($Once) { Write-Host ""; break }
    Write-Host "`n  refreshing every ${Interval}s -- Ctrl-C to stop" -ForegroundColor DarkGray
    Start-Sleep -Seconds $Interval
}

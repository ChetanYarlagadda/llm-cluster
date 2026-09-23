# 08-dashboard.ps1
#
# Serves a page that puts live RAM / VRAM bars for BOTH machines directly
# above the llama.cpp chat UI, so you watch memory while you chat.
#
#   .\08-dashboard.ps1            # http://localhost:8081
#   .\08-dashboard.ps1 -Open      # ...and open the browser
#   .\08-dashboard.ps1 -NoRemote  # this machine only
#
# The chat UI is embedded in an iframe pointing at llama-server, so chat
# traffic never passes through this script -- streaming is unaffected.
# Start the model server (04 or 06) first.

param(
    [int]   $Port     = 8081,   # this dashboard
    [int]   $UiPort   = 8080,   # llama-server
    [string]$KaliIP   = "192.168.50.2",
    [string]$KaliUser = "kali",
    [switch]$NoRemote,
    [switch]$Open
)

$ErrorActionPreference = "Stop"
function Warn ($m) { Write-Host "[!] $m" -ForegroundColor Yellow }
function Die  ($m) { Write-Host "[x] $m" -ForegroundColor Red; exit 1 }

# ------------------------------------------------------------- stats
$script:cache     = $null
$script:cacheTime = [datetime]::MinValue

function Get-Stats {
    # throttle: nvidia-smi + ssh are not free, and the page polls often
    if ($script:cache -and ((Get-Date) - $script:cacheTime).TotalMilliseconds -lt 1500) {
        return $script:cache
    }

    $os      = Get-CimInstance Win32_OperatingSystem
    $ramTot  = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
    $ramUsed = [math]::Round($ramTot - ($os.FreePhysicalMemory / 1MB), 2)

    $lGpu = "none"; $lvU = 0.0; $lvT = 0.0; $lUtil = 0
    $q = & nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu `
                      --format=csv,noheader,nounits 2>$null
    if ($q) {
        $p = ($q | Select-Object -First 1) -split '\s*,\s*'
        $lGpu = $p[0]
        $lvU = [math]::Round([double]$p[1] / 1024, 2)
        $lvT = [math]::Round([double]$p[2] / 1024, 2)
        $lUtil = [int]$p[3]
    }

    $proc    = @(Get-Process llama-server -ErrorAction SilentlyContinue)
    $procRam = if ($proc.Count) { [math]::Round((($proc | Measure-Object WorkingSet64 -Sum).Sum) / 1GB, 2) } else { 0 }

    $remote = $null
    if (-not $NoRemote) {
        $cmd = "nvidia-smi --query-gpu=name,memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits 2>/dev/null; free -m | awk '/^Mem:/{print `$3\",\"`$2}'"
        $out = & ssh -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new `
                     "$KaliUser@$KaliIP" $cmd 2>$null
        if ($out) {
            $rGpu = "none"; $rvU = 0.0; $rvT = 0.0; $rUtil = 0; $rrU = 0.0; $rrT = 0.0
            foreach ($l in @($out | Where-Object { $_ -match '\S' })) {
                if ($l -match '^\s*[^,]+,\s*\d+\s*,\s*\d+\s*,\s*\d+\s*$') {
                    $p = $l -split '\s*,\s*'
                    $rGpu = $p[0]
                    $rvU = [math]::Round([double]$p[1] / 1024, 2)
                    $rvT = [math]::Round([double]$p[2] / 1024, 2)
                    $rUtil = [int]$p[3]
                } elseif ($l -match '^\s*(\d+),(\d+)\s*$') {
                    $rrU = [math]::Round([double]$Matches[1] / 1024, 2)
                    $rrT = [math]::Round([double]$Matches[2] / 1024, 2)
                }
            }
            $remote = @{ gpu=$rGpu; vramUsed=$rvU; vramTotal=$rvT; util=$rUtil; ramUsed=$rrU; ramTotal=$rrT }
        }
    }

    $script:cache = @{
        time   = (Get-Date -Format "HH:mm:ss")
        local  = @{ gpu=$lGpu; vramUsed=$lvU; vramTotal=$lvT; util=$lUtil
                    ramUsed=$ramUsed; ramTotal=$ramTot
                    procs=$proc.Count; procRam=$procRam }
        remote = $remote
        remoteEnabled = (-not $NoRemote)
    }
    $script:cacheTime = Get-Date
    return $script:cache
}

# ------------------------------------------------------------- page
$html = @'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>LLM cluster</title>
<style>
  :root { color-scheme: dark light; }
  * { box-sizing: border-box; }
  html,body { margin:0; height:100%; font-family: ui-sans-serif,system-ui,"Segoe UI",sans-serif; }
  body { display:flex; flex-direction:column; background:#111; color:#e8e8e8; }
  header { flex:0 0 auto; padding:10px 14px; background:#181818; border-bottom:1px solid #2c2c2c; }
  .row { display:flex; gap:18px; flex-wrap:wrap; align-items:flex-start; }
  .node { flex:1 1 300px; min-width:280px; }
  .node h2 { margin:0 0 6px; font-size:12px; font-weight:600; letter-spacing:.06em;
             text-transform:uppercase; color:#9a9a9a; }
  .gpu { font-size:11px; color:#7d7d7d; margin-bottom:6px; height:14px; }
  .metric { display:flex; align-items:center; gap:8px; margin:3px 0; font-size:12px; }
  .lbl { width:38px; color:#9a9a9a; flex:0 0 auto; }
  .track { flex:1 1 auto; height:14px; background:#252525; border-radius:3px; overflow:hidden; }
  .fill { height:100%; width:0; transition:width .35s ease, background .35s ease; }
  .val { flex:0 0 auto; width:132px; text-align:right; font-variant-numeric:tabular-nums; color:#c9c9c9; }
  .pooled { margin-top:8px; padding-top:8px; border-top:1px solid #2c2c2c; }
  .pooled .lbl { width:auto; color:#e8e8e8; font-weight:600; }
  .foot { margin-top:6px; font-size:11px; color:#6a6a6a; display:flex; justify-content:space-between; }
  .warn { color:#d8a13a; }
  iframe { flex:1 1 auto; width:100%; border:0; background:#fff; }
  .err { padding:8px 14px; background:#3a2416; color:#e8c08a; font-size:12px; display:none; }
</style></head>
<body>
<header>
  <div class="row">
    <div class="node">
      <h2>Windows &mdash; head</h2>
      <div class="gpu" id="lgpu">&nbsp;</div>
      <div class="metric"><span class="lbl">VRAM</span><span class="track"><span class="fill" id="lvf"></span></span><span class="val" id="lvv"></span></div>
      <div class="metric"><span class="lbl">RAM</span><span class="track"><span class="fill" id="lrf"></span></span><span class="val" id="lrv"></span></div>
    </div>
    <div class="node">
      <h2>Kali &mdash; worker</h2>
      <div class="gpu" id="rgpu">&nbsp;</div>
      <div class="metric"><span class="lbl">VRAM</span><span class="track"><span class="fill" id="rvf"></span></span><span class="val" id="rvv"></span></div>
      <div class="metric"><span class="lbl">RAM</span><span class="track"><span class="fill" id="rrf"></span></span><span class="val" id="rrv"></span></div>
    </div>
  </div>
  <div class="metric pooled"><span class="lbl">Pooled VRAM</span><span class="track"><span class="fill" id="pf"></span></span><span class="val" id="pv"></span></div>
  <div class="foot"><span id="proc"></span><span id="tick"></span></div>
</header>
<div class="err" id="err"></div>
<iframe id="ui" src="http://localhost:__UIPORT__"></iframe>
<script>
function color(p){ return p>=90 ? '#d1453b' : p>=70 ? '#d8a13a' : '#3f9e5a'; }
function bar(fillId, valId, used, total){
  var f=document.getElementById(fillId), v=document.getElementById(valId);
  if(!total){ f.style.width='0%'; v.textContent='n/a'; return; }
  var p=Math.min(100, used/total*100);
  f.style.width=p.toFixed(1)+'%'; f.style.background=color(p);
  v.textContent=used.toFixed(2)+' / '+total.toFixed(2)+' GB  '+p.toFixed(0)+'%';
}
function tick(){
  fetch('/stats').then(function(r){return r.json();}).then(function(s){
    document.getElementById('err').style.display='none';
    var L=s.local;
    document.getElementById('lgpu').textContent = L.gpu + '  ·  ' + L.util + '% util';
    bar('lvf','lvv', L.vramUsed, L.vramTotal);
    bar('lrf','lrv', L.ramUsed,  L.ramTotal);
    var pu=L.vramUsed, pt=L.vramTotal;
    var R=s.remote;
    if(R){
      document.getElementById('rgpu').textContent = R.gpu + '  ·  ' + R.util + '% util';
      bar('rvf','rvv', R.vramUsed, R.vramTotal);
      bar('rrf','rrv', R.ramUsed,  R.ramTotal);
      pu+=R.vramUsed; pt+=R.vramTotal;
    } else {
      document.getElementById('rgpu').innerHTML = s.remoteEnabled
        ? '<span class="warn">unreachable over SSH &mdash; see README for key setup</span>'
        : 'disabled (-NoRemote)';
      bar('rvf','rvv',0,0); bar('rrf','rrv',0,0);
    }
    bar('pf','pv', pu, pt);
    document.getElementById('proc').textContent =
      L.procs ? (L.procs+' llama-server process(es), '+L.procRam.toFixed(2)+' GB working set')
              : 'llama-server not running';
    document.getElementById('tick').textContent = 'updated '+s.time;
  }).catch(function(e){
    var el=document.getElementById('err');
    el.style.display='block';
    el.textContent='Dashboard lost contact with the stats service. Is 08-dashboard.ps1 still running?';
  });
}
tick(); setInterval(tick, 2000);
</script>
</body></html>
'@ -replace '__UIPORT__', "$UiPort"

# ------------------------------------------------------------- server
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
try { $listener.Start() }
catch { Die "Could not bind port $Port. Is the dashboard already running? ($($_.Exception.Message))" }

# nudge if the model server is not up -- the iframe would just show an error
$uiUp = $null -ne (Get-NetTCPConnection -LocalPort $UiPort -State Listen -ErrorAction SilentlyContinue)
if (-not $uiUp) { Warn "Nothing listening on $UiPort -- start 04-run-cluster.ps1 or 06-run-router.ps1 for the chat pane." }

Write-Host @"

==========================================================
 CLUSTER DASHBOARD
==========================================================
 open    : http://localhost:$Port
 chat UI : embedded from http://localhost:$UiPort
 worker  : $(if ($NoRemote) { "(disabled)" } else { "$KaliUser@$KaliIP over SSH" })

 Ctrl-C to stop.
==========================================================

"@ -ForegroundColor Green

if ($Open) { Start-Process "http://localhost:$Port" }

try {
    while ($listener.IsListening) {
        $ctx = $listener.GetContext()
        $res = $ctx.Response
        try {
            if ($ctx.Request.Url.AbsolutePath -eq "/stats") {
                $json  = Get-Stats | ConvertTo-Json -Depth 5 -Compress
                $bytes = [Text.Encoding]::UTF8.GetBytes($json)
                $res.ContentType = "application/json"
                $res.Headers.Add("Cache-Control", "no-store")
            } else {
                $bytes = [Text.Encoding]::UTF8.GetBytes($html)
                $res.ContentType = "text/html; charset=utf-8"
            }
            $res.ContentLength64 = $bytes.Length
            $res.OutputStream.Write($bytes, 0, $bytes.Length)
        } catch {
            # a browser that navigated away mid-response is not worth reporting
        } finally {
            $res.OutputStream.Close()
        }
    }
} finally {
    $listener.Stop(); $listener.Close()
    Write-Host "`nDashboard stopped." -ForegroundColor DarkGray
}
